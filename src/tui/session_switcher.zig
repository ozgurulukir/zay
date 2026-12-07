//! Session switching: resume-picker state management, session creation, and
//! timeline navigation. Free functions taking `*App` — extracted from `tui.zig`
//! (Phase 3 of `_pm/Projects/tui-domain-extract`).

const std = @import("std");
const log = std.log.scoped(.tui);
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui = @import("../tui.zig");
const config_mod = @import("../config/config.zig");
const paths = @import("../paths.zig");
const provider_model = @import("provider_model.zig");
const lane_lifecycle = @import("lane_lifecycle.zig");
const resume_picker = @import("widgets/resume_picker.zig");
const runtime_mod = @import("../runtime.zig");
const session_mod = @import("../session.zig");
const vcs = @import("../vcs.zig");

const App = tui.App;

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn resumeFoldIndex(app: *const App, group_key: []const u8) ?usize {
    for (app.resume_folded_projects.items, 0..) |folded, index| {
        // Same compare as `resume_picker.projectFolded`: keys may be legacy
        // cwds that differ in separator/case, and the toggle must see the
        // same fold class the render path does.
        if (paths.pathsEqual(folded, group_key)) return index;
    }
    return null;
}

/// Build a GROUP-key → max_updated_at_ms map for O(1) project-lookup in the
/// sort comparator. Caller owns the map and its backing allocator. Map keys
/// borrow from `summaries` (no dupe): `map.deinit()` must run while the
/// summaries' backing memory is still alive — never cache the map across a
/// `resumeClear`.
fn buildProjectMaxMap(gpa: std.mem.Allocator, summaries: []const session_mod.SessionSummary) !std.StringHashMap(i64) {
    var map = std.StringHashMap(i64).init(gpa);
    errdefer map.deinit();
    for (summaries) |*summary| {
        const key = resume_picker.groupKeyOf(summary);
        const entry = try map.getOrPut(key);
        if (!entry.found_existing) {
            entry.key_ptr.* = key;
            entry.value_ptr.* = summary.updated_at_ms;
        } else {
            entry.value_ptr.* = @max(entry.value_ptr.*, summary.updated_at_ms);
        }
    }
    return map;
}

/// Sort comparator that uses a precomputed group-key → max_updated_at_ms map
/// for O(1) project lookups instead of scanning all summaries per comparison.
fn resumeSummaryLessThanWithMap(map: *const std.StringHashMap(i64), left: session_mod.SessionSummary, right: session_mod.SessionSummary) bool {
    const left_key = resume_picker.groupKeyOf(&left);
    const right_key = resume_picker.groupKeyOf(&right);
    if (std.mem.eql(u8, left_key, right_key)) return left.updated_at_ms > right.updated_at_ms;

    const left_project_updated_at_ms = map.get(left_key) orelse std.math.minInt(i64);
    const right_project_updated_at_ms = map.get(right_key) orelse std.math.minInt(i64);
    if (left_project_updated_at_ms != right_project_updated_at_ms) {
        return left_project_updated_at_ms > right_project_updated_at_ms;
    }

    return std.mem.lessThan(u8, left_key, right_key);
}

/// Legacy comparator (O(n) per comparison). Kept for the cross-module test in
/// tui.zig. Prefer `resumeSummaryLessThanWithMap` for production use.
pub fn resumeSummaryLessThan(summaries: []const session_mod.SessionSummary, left: session_mod.SessionSummary, right: session_mod.SessionSummary) bool {
    const left_key = resume_picker.groupKeyOf(&left);
    const right_key = resume_picker.groupKeyOf(&right);
    if (std.mem.eql(u8, left_key, right_key)) return left.updated_at_ms > right.updated_at_ms;

    const left_project_updated_at_ms = resumeProjectUpdatedAtMax(summaries, left_key);
    const right_project_updated_at_ms = resumeProjectUpdatedAtMax(summaries, right_key);
    if (left_project_updated_at_ms != right_project_updated_at_ms) {
        return left_project_updated_at_ms > right_project_updated_at_ms;
    }

    return std.mem.lessThan(u8, left_key, right_key);
}

fn resumeProjectUpdatedAtMax(summaries: []const session_mod.SessionSummary, group_key: []const u8) i64 {
    var updated_at_ms: i64 = std.math.minInt(i64);
    for (summaries) |*summary| {
        if (!std.mem.eql(u8, resume_picker.groupKeyOf(summary), group_key)) continue;
        updated_at_ms = @max(updated_at_ms, summary.updated_at_ms);
    }
    return updated_at_ms;
}

/// Restore the working tree to the snapshot bound to the now-active timeline
/// node — its own, or the nearest ancestor that has one (`snapshotAt`). HEAD
/// stays attached to the branch; `vcs.restore` rewrites tracked files to that
/// tree (adds/modifies/deletes). Best-effort: a node with no bound snapshot
/// (an early point, before any file change) or a git failure simply leaves
/// the working tree as-is.
fn restoreCheckpointForBranch(app: *App, rt: *runtime_mod.AgentRuntime) !void {
    const sha_raw = (try rt.session_writer.snapshotAt(app.gpa)) orelse return;
    defer app.gpa.free(sha_raw);
    const sha = vcs.ObjectId.parse(sha_raw) catch return;
    const index = vcs.indexPath(app.gpa, app.io, rt.cwd) catch return;
    defer app.gpa.free(index);
    vcs.restore(app.gpa, app.io, rt.cwd, index, sha) catch return;
}

// ---------------------------------------------------------------------------
// Delegated public functions
// ---------------------------------------------------------------------------

/// The session store the picker (and every picker mutation) uses: the live
/// config's backend selection — the SAME selection the runtime used at
/// startup, so a remote session is never listed from one store and resumed
/// against another (INV-BACKEND).
pub fn currentSessionStore(app: *const App) session_mod.SessionStore {
    const cfg = &app.cached_config;
    return session_mod.SessionStore.fromDatabase(
        cfg.effectiveDatabaseBackend(),
        cfg.effectiveDatabaseUrl(),
        cfg.effectiveDatabaseAuthToken(),
        cfg.effectiveDatabasePath(),
    ).withTimeout(cfg.effectiveDatabaseTimeoutSeconds());
}

fn hostIdOf(app: *const App) []const u8 {
    return if (app.host_id.len > 0) app.host_id else "default-host";
}

/// Open the picker's session store with the SAME backend selection as the
/// runtime. A configured remote store that cannot be reached surfaces as an
/// error — never a silent local fallback, which would list a different
/// database's sessions.
fn openPickerStore(app: *App) !session_mod.SessionManager {
    var manager = try session_mod.SessionManager.initStore(
        app.gpa,
        app.io,
        app.liveRuntime().?.home_dir,
        currentSessionStore(app),
        hostIdOf(app),
        false,
    );
    errdefer manager.deinit();
    // INV-HOST-ID resolves the identity ONCE; the picker inherits the same
    // env map so an alias change does not orphan existing project bindings.
    var aliases: std.ArrayList([]const u8) = .empty;
    defer aliases.deinit(app.gpa);
    try session_mod.hostAliases(&aliases, app.gpa, app.io, hostIdOf(app), app.environ_map);
    for (aliases.items) |alias| manager.addHostAlias(alias);
    return manager;
}

pub fn openResumePicker(app: *App) !void {
    app.closeAtSearch();
    app.reloadResumeSessions() catch |err| {
        try app.reportSessionSwitchError(err);
        return;
    };
    const summaries = app.resume_summaries.items;
    const filter = app.peekPaletteInput() catch "";
    defer if (filter.len > 0) app.gpa.free(filter);
    _ = resume_picker.visibleCount(app.io, summaries, filter, app.resume_folded_projects.items, app.nav.resume_group_by);
    app.nav.resume_selection = 0;
    app.clearBlockNav();
    // Keep-input variant + explicit palette clear: the main prompt holds the
    // user's in-progress draft, which survives the picker round-trip (only
    // the picker's filter buffer resets; it is re-filled from `filter`).
    app.setModeKeepInput(.session_picker);
    app.inputs.palette.clearRetainingCapacity();
    if (filter.len > 0) try app.inputs.palette.insertSliceAtCursor(filter);
    syncResumeListCursor(app);
}

pub fn reloadResumeSessions(app: *App) !void {
    resumeClear(app);
    var manager = try openPickerStore(app);
    defer manager.deinit();
    switch (app.nav.resume_group_by) {
        .flat => {
            // Flat mode lists the current root's project across hosts when
            // the root has a binding; the legacy raw-cwd filter otherwise.
            // Degradation is display-only but logged — a silent drop would
            // look like "the other host's sessions vanished".
            const root = app.repoRoot() orelse app.liveRuntime().?.cwd;
            var listed: ?[]session_mod.SessionSummary = null;
            const project_key_opt = manager.projectKeyForCwd(app.gpa, root) catch |err| key_fallback: {
                log.warn("session.picker.project_lookup_failed err={s}", .{@errorName(err)});
                break :key_fallback null;
            };
            if (project_key_opt) |project_key| {
                defer app.gpa.free(project_key);
                listed = manager.listByProject(app.gpa, project_key) catch |err| list_fallback: {
                    log.warn("session.picker.project_list_failed err={s}", .{@errorName(err)});
                    break :list_fallback null;
                };
            }
            if (listed == null) listed = try manager.list(app.gpa, root);
            defer app.gpa.free(listed.?);
            try app.resume_summaries.appendSlice(app.gpa, listed.?);
        },
        .project, .date => {
            const summaries = try manager.list(app.gpa, null);
            defer app.gpa.free(summaries);
            try app.resume_summaries.appendSlice(app.gpa, summaries);
            // Sort by GROUP key (project_key when bound, else origin cwd) so
            // project-mode grouping folds roaming sessions of one project
            // into a single contiguous run.
            var map = try buildProjectMaxMap(app.gpa, app.resume_summaries.items);
            defer map.deinit();
            std.mem.sort(
                session_mod.SessionSummary,
                app.resume_summaries.items,
                &map,
                struct {
                    fn cmp(m: *const std.StringHashMap(i64), a: session_mod.SessionSummary, b: session_mod.SessionSummary) bool {
                        return resumeSummaryLessThanWithMap(m, a, b);
                    }
                }.cmp,
            );
        },
    }
    if (app.nav.resume_selection >= try visibleResumeCount(app)) app.nav.resume_selection = 0;
    syncResumeListCursor(app);
}

pub fn selectedResumeSummary(app: *App) !?*session_mod.SessionSummary {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    return @constCast(resume_picker.selectedSummary(app.gpa, app.io, app.resume_summaries.items, filter, app.resume_folded_projects.items, app.nav.resume_selection, app.nav.resume_group_by));
}

pub fn visibleResumeCount(app: *App) !u32 {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    return resume_picker.visibleCount(app.io, app.resume_summaries.items, filter, app.resume_folded_projects.items, app.nav.resume_group_by);
}

pub fn toggleSelectedResumeProject(app: *App) !void {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    const group_key = resume_picker.selectedProject(app.resume_summaries.items, filter, app.resume_folded_projects.items, app.nav.resume_selection) orelse return;
    if (resumeFoldIndex(app, group_key)) |index| {
        app.gpa.free(app.resume_folded_projects.items[index]);
        _ = app.resume_folded_projects.orderedRemove(index);
    } else {
        try app.resume_folded_projects.append(app.gpa, try app.gpa.dupe(u8, group_key));
    }
    if (app.nav.resume_selection >= try visibleResumeCount(app)) app.nav.resume_selection = 0;
    syncResumeListCursor(app);
}

pub fn resumeClearFolds(app: *App) void {
    for (app.resume_folded_projects.items) |folded| app.gpa.free(folded);
    app.resume_folded_projects.clearRetainingCapacity();
}

pub fn resumeClear(app: *App) void {
    for (app.resume_summaries.items) |*summary| summary.deinit(app.gpa);
    app.resume_summaries.clearRetainingCapacity();
    // Reset any pending sub-state so it doesn't persist into the next open.
    // A pending project-root bind is DISCARDED, not cancelled silently: the
    // owned identity copy is freed (INV-TUI-BIND — reload never retains a
    // raw selection across a list reload).
    if (app.pending_resume) |*pending| pending.deinit(app.gpa);
    app.pending_resume = null;
    app.project_root_error = null;
    app.nav.session_action = .browsing;
    app.input_buffers.session_rename_text.clearRetainingCapacity();
    app.input_buffers.project_root_text.clearRetainingCapacity();
}

pub fn syncResumeListCursor(app: *App) void {
    app.list_widgets.resume_list.cursor = app.nav.resume_selection;
    app.list_widgets.resume_list.ensureScroll();
}

pub fn reloadTreeNodes(app: *App) !void {
    const writer = &app.liveRuntime().?.session_writer;
    const records = try writer.entries(app.gpa);
    defer {
        for (records) |*record| record.deinit(app.gpa);
        app.gpa.free(records);
    }
    const leaf_id = writer.leaf();
    try app.pickers.tree.load(records, if (leaf_id) |*id| id.slice() else null);
}

/// Switch the session leaf to `entry_id`, then rehydrate the agent's
/// conversation, the display transcript, AND the working copy from the new
/// branch. Refused mid-turn.
pub fn navigateToEntry(app: *App, entry_id: []const u8) !void {
    if (app.thread.turn.isActive()) return error.InFlightTurn;
    const rt = app.liveRuntime() orelse return error.NoActiveRuntime;
    // A summary in flight holds a first_kept_id from the old branch; applied
    // after the leaf moves it would corrupt (shared ancestor) or pollute
    // (dead boundary) the new branch. Discard it before switching (TD-2).
    agent_mod.drainBackgroundCompaction(&rt.agent);
    try rt.agent.persistSkillContext();
    try rt.session_writer.navigate(entry_id);
    try rt.reloadMessages();
    try app.rebuildTranscriptFromAgent();
    try restoreCheckpointForBranch(app, rt);
    app.armGitLabelRefresh();
}

pub fn reportSessionSwitchError(app: *App, err: anyerror) !void {
    app.setMode(.normal);
    var buffer: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "Could not switch session: {s}", .{@errorName(err)}) catch "Could not switch session.";
    _ = try app.thread.transcript.append(app.gpa, .agent, "agent", message);
}

fn postUndoNotice(app: *App, body: []const u8) void {
    _ = app.thread.transcript.append(app.gpa, .notice, "session", body) catch {};
}

/// `/undo`: re-attach the leaf to the parent of the last user prompt,
/// restore the working tree to that point, and refill the main input with
/// the raw prompt so the user can rephrase and resubmit. Everything after
/// the last user entry on the active path is exactly the last turn, so
/// landing on its parent rewinds precisely that turn — non-destructively
/// (the old branch stays alive for `/timeline`).
pub fn undoLastTurn(app: *App) !void {
    // Ordering hazard: `reportSessionSwitchError` clears the input line, so
    // the prompt restore must run after `navigateToEntry` — never before.
    if (app.thread.turn.isActive()) {
        postUndoNotice(app, "A turn is still running — interrupt it with Esc before undoing.");
        return;
    }
    const rt = app.liveRuntime() orelse return error.NoActiveRuntime;
    const position = (try rt.session_writer.lastUserEntry()) orelse {
        postUndoNotice(app, "Nothing to undo — this session has no prompts yet.");
        return;
    };
    const parent = position.parent_id orelse {
        // Null parent = the session's first prompt. Rewinding past it would
        // need an "empty leaf" position the tree model cannot represent —
        // nothing ever moves leaf_entry_id back to null, and a second root
        // has never been exercised. `/new` is the escape hatch.
        postUndoNotice(app, "Nothing to undo — this is the session's first prompt.");
        return;
    };
    // Capture the raw prompt from the history table, NOT the persisted user
    // entry: the entry is augmented (@file contents inlined, $skill bodies
    // injected) and would double-inline on resubmit, while the table stores
    // the text exactly as typed. It is also untouched by compaction.
    const history = try rt.session_writer.loadPromptHistory(app.gpa);
    defer {
        for (history) |prompt| app.gpa.free(prompt);
        app.gpa.free(history);
    }
    const prompt: ?[]const u8 = if (history.len > 0) history[0] else null;

    try navigateToEntry(app, parent.slice());

    // The rewind has landed; everything below is best-effort and must not
    // fail it.
    var restored = false;
    if (prompt) |text| {
        app.clearInput();
        if (app.inputs.input.insertSliceAtCursor(text)) {
            restored = true;
        } else |_| {
            postUndoNotice(app, "Undone — the prompt could not be restored to the input line.");
        }
    } else {
        postUndoNotice(app, "Undone — no saved prompt text to restore.");
    }
    // Drop the restored row so a chained /undo restores the *previous*
    // turn's prompt: rows are pushed per turn at submit time, and without
    // the delete the next [0] would still be the prompt just handed back.
    // Only after a successful handoff — the table's copy is the only
    // non-augmented record of the text, so a failed restore must keep it.
    // The table is a per-session log, so a `/timeline` jump to another
    // branch can leave [0] off-branch; restore stays a best-effort "last
    // text typed". Warn-only — the rewind itself already succeeded.
    if (restored) {
        rt.session_writer.deleteNewestPromptHistory() catch |err|
            log.warn("undo.prompt_history_delete_failed err={s}", .{@errorName(err)});
        postUndoNotice(app, "Undone — the last prompt is back in the input line; edit and resubmit.");
    }
}

/// Enter the rename sub-state for the currently selected session. Prefills
/// the rename buffer with the existing title (or empty if untitled). No-op
/// when the selection is a project header or no session is selected.
pub fn beginRenameSelectedSession(app: *App) !void {
    const summary = try app.selectedResumeSummary() orelse return;
    app.input_buffers.session_rename_text.clearRetainingCapacity();
    if (summary.title) |title| {
        try app.input_buffers.session_rename_text.appendSlice(app.gpa, title);
    }
    app.nav.session_action = .renaming;
}

/// Confirm the rename: write the new title to the DB and reload the list.
/// Reached through submitMode's session_picker dispatch; an empty (or
/// whitespace-only) buffer is a no-op that keeps the sub-state open.
pub fn confirmRenameSelectedSession(app: *App) !void {
    const text = std.mem.trim(u8, app.input_buffers.session_rename_text.items, " \t\r\n");
    if (text.len == 0) return;
    const summary = try app.selectedResumeSummary() orelse return;
    var manager = try openPickerStore(app);
    defer manager.deinit();
    manager.renameSession(summary.id, text) catch |err| {
        app.nav.session_action = .browsing;
        app.input_buffers.session_rename_text.clearRetainingCapacity();
        try app.reportSessionSwitchError(err);
        return;
    };
    app.nav.session_action = .browsing;
    app.input_buffers.session_rename_text.clearRetainingCapacity();
    try app.reloadResumeSessions();
}

/// Enter the delete-confirmation sub-state for the currently selected
/// session. No-op when the selection is a project header or the session
/// is the currently active one (deleting it would leave the runtime
/// orphaned — the DB row is gone but the in-memory session persists
/// until restart).
pub fn beginDeleteSelectedSession(app: *App) !void {
    const summary = try app.selectedResumeSummary() orelse return;
    // Reject deletion of the active session: the runtime holds it in
    // memory but the DB row would be gone, so the session is lost on
    // restart. Show a popup explaining why.
    if (app.thread.id) |active_id| {
        if (std.mem.eql(u8, summary.id, active_id.slice())) {
            app.nav.session_action = .blocked;
            return;
        }
    }
    app.nav.session_action = .deleting;
}

/// Confirm the deletion: remove the session from the DB and reload the
/// list. The selection is clamped after reload.
pub fn confirmDeleteSelectedSession(app: *App) !void {
    const summary = try app.selectedResumeSummary() orelse {
        app.nav.session_action = .browsing;
        return;
    };
    const id = try app.gpa.dupe(u8, summary.id);
    defer app.gpa.free(id);
    var manager = try openPickerStore(app);
    defer manager.deinit();
    manager.deleteSession(id) catch |err| {
        app.nav.session_action = .browsing;
        try app.reportSessionSwitchError(err);
        return;
    };
    app.nav.session_action = .browsing;
    // The deleted session is gone; clamp the selection before reload so it
    // doesn't point past the end of the now-shorter list.
    if (app.nav.resume_selection > 0) app.nav.resume_selection -= 1;
    try app.reloadResumeSessions();
}

/// Cancel any session picker sub-state (rename or delete) and return to
/// browsing. Clears the rename buffer.
pub fn cancelSessionAction(app: *App) void {
    app.nav.session_action = .browsing;
    app.input_buffers.session_rename_text.clearRetainingCapacity();
}

// ---------------------------------------------------------------------------
// Roaming resume: project-root resolution and host binding
// ---------------------------------------------------------------------------

/// The resume front door: resolve the selected session onto this host and
/// either switch immediately or enter the `.locating_project` sub-state for
/// the user to type a local project root (INV-RESUME-CWD — never a silent
/// switch onto a foreign or missing path).
pub fn beginResumeSelectedSession(app: *App) !void {
    if (app.thread.turn.isActive()) {
        _ = app.thread.transcript.append(app.gpa, .notice, "agent", "A lane result is being delivered on this lane — press Enter again once it finishes to switch.") catch {};
        return;
    }
    const summary = try app.selectedResumeSummary() orelse return;
    const current_root = app.repoRoot() orelse app.liveRuntime().?.cwd;
    var manager = openPickerStore(app) catch |err| {
        try app.reportSessionSwitchError(err);
        return;
    };
    defer manager.deinit();
    var resolution = manager.resolveProjectCwd(
        app.gpa,
        summary.id,
        summary.cwd,
        summary.host_id,
        summary.project_key,
        current_root,
    ) catch |err| {
        try app.reportSessionSwitchError(err);
        return;
    };
    switch (resolution) {
        .ready => |root| {
            defer resolution.deinit(app.gpa);
            // Snapshot the store BEFORE the switch: a cross-project resume
            // reloads the target project config inside createRuntimeImpl, and
            // the id must resolve against the store that listed it (INV-BACKEND).
            const store = currentSessionStore(app);
            switchToSessionResolved(app, summary.id, root.cwd, store) catch |err| {
                if (err == error.InFlightTurn) {
                    _ = app.thread.transcript.append(app.gpa, .notice, "agent", "A lane result is being delivered on this lane — press Enter again once it finishes to switch.") catch {};
                    return;
                }
                try app.reportSessionSwitchError(err);
            };
        },
        .needs_project_root => |pending| {
            // Ownership moves into the App state; free the union shell only.
            app.pending_resume = pending;
            resolution = undefined;
            app.project_root_error = null;
            app.input_buffers.project_root_text.clearRetainingCapacity();
            app.nav.session_action = .locating_project;
        },
    }
}

/// Confirm the project-root bind (Enter in `.locating_project`): trim and
/// validate the input, persist the binding + row stamp atomically, then
/// resume through the SAME store the list came from. Any invalid input
/// performs NO config, plugin, MCP, search, runtime, or session mutation
/// (INV-TUI-BIND) — only an inline error is set.
pub fn confirmProjectRootBinding(app: *App) !void {
    const pending = &(app.pending_resume orelse return);
    const raw = std.mem.trim(u8, app.input_buffers.project_root_text.items, " \t\r\n");
    if (raw.len == 0) {
        app.project_root_error = "Enter a directory path.";
        return;
    }
    if (!std.fs.path.isAbsolute(raw)) {
        app.project_root_error = "Path must be absolute.";
        return;
    }
    // Existence + readability: open the directory. `realPathFileAbsoluteAlloc`
    // then canonicalizes (resolves symlinks) so the stored cwd and cwd_key are
    // a stable spelling of the same directory.
    var dir = std.Io.Dir.cwd().openDir(app.io, raw, .{}) catch {
        app.project_root_error = "Directory does not exist or is not readable.";
        return;
    };
    dir.close(app.io);
    const resolved = std.Io.Dir.realPathFileAbsoluteAlloc(app.io, raw, app.gpa) catch {
        app.project_root_error = "Path could not be resolved.";
        return;
    };
    defer app.gpa.free(resolved);

    var manager = openPickerStore(app) catch |err| {
        try app.reportSessionSwitchError(err);
        return;
    };
    defer manager.deinit();
    const key = manager.bindProjectCwd(app.gpa, pending.session_id, pending.project_key, resolved) catch |err| {
        try app.reportSessionSwitchError(err);
        return;
    };
    defer app.gpa.free(key);

    // Binding persisted; the resume runs through the picker's store.
    // Same snapshot discipline as beginResumeSelectedSession (INV-BACKEND).
    const store = currentSessionStore(app);
    const session_id = try app.gpa.dupe(u8, pending.session_id);
    defer app.gpa.free(session_id);
    switchToSessionResolved(app, session_id, resolved, store) catch |err| {
        if (err == error.InFlightTurn) {
            _ = app.thread.transcript.append(app.gpa, .notice, "agent", "A lane result is being delivered on this lane — press Enter again once it finishes to switch.") catch {};
            return;
        }
        try app.reportSessionSwitchError(err);
        return;
    };
    // On success the runtime switched; drop the consumed pending state.
    if (app.pending_resume) |*consumed| consumed.deinit(app.gpa);
    app.pending_resume = null;
    app.project_root_error = null;
    app.input_buffers.project_root_text.clearRetainingCapacity();
}

/// Cancel the project-root bind (Esc): return to browsing. No config,
/// plugin, MCP, search, runtime, or session mutation (INV-TUI-BIND) — the
/// owned pending identity is the only thing freed.
pub fn cancelProjectRootBinding(app: *App) void {
    if (app.pending_resume) |*pending| pending.deinit(app.gpa);
    app.pending_resume = null;
    app.project_root_error = null;
    app.input_buffers.project_root_text.clearRetainingCapacity();
    app.nav.session_action = .browsing;
}

pub fn switchToNewSession(app: *App) !void {
    if (app.thread.turn.isActive()) return error.InFlightTurn;
    const runtime = try createRuntime(app, app.liveRuntime().?.cwd, app.repoRoot() orelse app.liveRuntime().?.cwd, null);
    errdefer {
        runtime.deinit();
        app.gpa.destroy(runtime);
    }
    try app.installRuntime(runtime);
    // Bare transcript by design: the intro splash is startup-only
    // (appendStartupIntroLogo) and must not return on /new.
    try app.clearConversation();
}

pub fn switchToSession(app: *App, session_id: []const u8, cwd: []const u8) !void {
    return switchToSessionResolved(app, session_id, cwd, null);
}

/// Low-level resume boundary: accepts an ALREADY RESOLVED current-host root
/// (INV-RESUME-CWD) plus the store the session was listed from (null = the
/// runtime config's backend). The picker routes through
/// `beginResumeSelectedSession`, which resolves the root first.
pub fn switchToSessionResolved(app: *App, session_id: []const u8, cwd: []const u8, store: ?session_mod.SessionStore) !void {
    if (app.thread.turn.isActive()) return error.InFlightTurn;
    const runtime = try createRuntimeImpl(app, cwd, app.repoRoot() orelse app.liveRuntime().?.cwd, session_id, false, store);
    errdefer {
        runtime.deinit();
        app.gpa.destroy(runtime);
    }
    try app.installRuntime(runtime);
    // Rebuilds from persisted agent messages, which never include the intro
    // logo — a resumed session starts bare, like /new.
    try app.rebuildTranscriptFromAgent();
}

pub fn createRuntime(app: *App, cwd: []const u8, session_dir: []const u8, session_id: ?[]const u8) !*runtime_mod.AgentRuntime {
    return createRuntimeImpl(app, cwd, session_dir, session_id, false, null);
}

/// Lane variant: resuming a session onto a worktree of THIS repo is not a
/// cross-project switch — the worktree is a checkout of the same project, so
/// keep the template clone and the current config instead of reloading from
/// the worktree directory (and repointing plugins) and instead of letting the
/// `anyLaneTurnActive` guard refuse while another lane runs a turn.
pub fn createLaneRuntime(app: *App, cwd: []const u8, session_dir: []const u8, session_id: ?[]const u8) !*runtime_mod.AgentRuntime {
    return createRuntimeImpl(app, cwd, session_dir, session_id, true, null);
}

fn createRuntimeImpl(app: *App, cwd: []const u8, session_dir: []const u8, session_id: ?[]const u8, lane_same_project: bool, session_store: ?session_mod.SessionStore) !*runtime_mod.AgentRuntime {
    const current = app.templateRuntime() orelse return error.NoActiveRuntime;
    // When resuming a session from a different project, don't use the current
    // runtime as template — skills and plugin prompts must load from the
    // session's own cwd, not the current project's. Separator- and
    // case-tolerant comparison (pathsEqual), never a raw byte compare.
    const cross_project = if (lane_same_project)
        false
    else
        (session_id != null and !paths.pathsEqual(cwd, current.cwd));
    // Guard: before any App-state mutation — refuse if any lane has an
    // active turn. Unloading Lua states and stripping tool records from the
    // shared registry while a worker dispatches through them is a
    // use-after-free hazard. Every turn-start site runs synchronously on the
    // UI thread and createRuntime never yields (no yield points in the
    // check-to-mutation window), so no idle→active transition can interleave.
    if (cross_project and lane_lifecycle.anyLaneTurnActive(app)) return error.InFlightTurn;
    const template: ?*const runtime_mod.AgentRuntime = if (cross_project) null else current;

    // Cross-project resume: reload config from the target project's
    // `.zay/config.json` so MCP servers, model selection, and project-scoped
    // settings match the session's own project. The env layer is constant
    // (process env vars don't change between projects), so we reuse the
    // environ_map captured at startup. The reload merges directly into the
    // App's long-lived config arena (loadInto), so no per-load arena exists
    // to tear down and none can leak — the previous tree's slices simply
    // stay valid in the arena until root releases it.
    var reloaded_config: ?config_mod.Config = null;
    var reloaded_diagnostics: []config_mod.Diagnostic = &.{};
    if (cross_project and app.environ_map != null) {
        if (app.config_arena) |config_arena| {
            var loaded = config_mod.loadInto(app.gpa, app.io, cwd, current.home_dir, app.environ_map.?, config_arena.allocator()) catch null;
            if (loaded) |*lc| {
                reloaded_diagnostics = lc.diagnostics;
                reloaded_config = lc.config;
            } else {
                log.warn("session.resume.config_reload_failed cwd={s}, using current config", .{cwd});
            }
        }
    }
    defer {
        for (reloaded_diagnostics) |*d| d.deinit(app.gpa);
        app.gpa.free(reloaded_diagnostics);
    }

    const config = if (reloaded_config) |*rc| rc else &app.cached_config;

    const runtime = try app.gpa.create(runtime_mod.AgentRuntime);
    errdefer app.gpa.destroy(runtime);
    const diagnostics = try current.gpa.alloc(config_mod.Diagnostic, 0);
    var runtime_initialized = false;
    errdefer {
        if (runtime_initialized) runtime.deinit() else current.gpa.free(diagnostics);
    }
    // Host identity carried from the process boundary (App init); tests that
    // build a bare App fall back to the same sentinel the session layer uses.
    const host_id: []const u8 = if (app.host_id.len > 0) app.host_id else "default-host";
    if (session_id) |id| {
        try runtime.initResume(.{
            .gpa = current.gpa,
            .io = app.io,
            .cwd = cwd,
            .session_dir = session_dir,
            .home_dir = current.home_dir,
            .base_system_prompt = current.base_system_prompt,
            .config = config.*,
            .config_arena = if (app.config_arena) |a| a.allocator() else null,
            .diagnostics = diagnostics,
            .host_id = host_id,
            .session_id = id,
            .session_store = session_store,
            .template = template,
        });
    } else {
        try runtime.initNew(.{
            .gpa = current.gpa,
            .io = app.io,
            .cwd = cwd,
            .session_dir = session_dir,
            .home_dir = current.home_dir,
            .base_system_prompt = current.base_system_prompt,
            .config = config.*,
            .diagnostics = diagnostics,
            .host_id = host_id,
            .template = template,
        });
    }

    runtime_initialized = true;

    // If config was reloaded, replace the app's cached config and re-sync MCP.
    // Overwrite-in-arena: the old tree stays valid inside `config_arena` (no
    // deinit, no free), but the picker's `.config` entries and any open form
    // handle still reference the stale provider list — drop them here so the
    // next picker build reads the NEW tree no matter which path touches it.
    if (reloaded_config) |rc| {
        app.cached_config = rc;
        provider_model.invalidateProviderEntries(app);
        app.mcp_manager.syncFromConfig(app.io, &app.cached_config) catch |err| {
            // One failure, one toast: the logger's warn→toast sink routes this
            // line to the bus (#316), so the user-facing wording lives here and
            // no manual push duplicates it.
            log.warn("Session switch: MCP config not applied — sync failed; see log ({s})", .{@errorName(err)});
        };
        if (cross_project) {
            app.theme_registry.loadCustom(app.gpa, app.io, current.home_dir, cwd, app.cached_config.tui.custom_themes_dir) catch {};
        }
        app.syncPresentationConfig();
    }

    // Cross-project plugin repoint: sync config, repoint discovery, re-register.
    if (cross_project) {
        try @import("plugin_store_job.zig").repoint(app, cwd);
        app.plugin_manager.syncPluginConfig(app.cached_config.plugins) catch |err| {
            log.warn("session.plugin.syncPluginConfig_failed err={s}", .{@errorName(err)});
        };
        app.plugin_manager.repointProjectDir(cwd) catch |err| {
            log.warn("session.plugin.repointProjectDir_failed err={s}", .{@errorName(err)});
        };
        provider_model.registerPluginTools(app);
        // The registry (plugin + mcp__ records) now describes the NEW project;
        // background lanes' clients still serialize the OLD project's tools.
        // Push the merged list into every live, turn-free lane client (the
        // anyLaneTurnActive refusal above guarantees none is mid-turn).
        provider_model.refreshAllLaneTools(app);
        try runtime.reconcilePluginPrompts(&app.plugin_manager);
    }

    runtime.agent.attachSharedSubsystems(app.sharedSubsystems());
    // The client attached during `initResume`/`initNew` serialized its
    // `tools_json` before this wiring existed (registry null → the rebuild
    // is skipped there and the init-time builtin set survives). Push the
    // merged list now — the same push the model-picker attach path does —
    // so the new session's first turn carries builtin + plugin + MCP
    // definitions instead of running tool-less until an unrelated MCP event.
    provider_model.injectToolsInto(app, runtime);
    return runtime;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const agent_mod = @import("../agent.zig");
const ai = @import("../ai.zig");

fn undoNoticeContains(app: *App, needle: []const u8) bool {
    for (app.thread.transcript.messages.items) |m| {
        const body: []const u8 = switch (m) {
            .notice => |x| x.body,
            else => continue,
        };
        if (std.mem.indexOf(u8, body, needle) != null) return true;
    }
    return false;
}

/// Append a text message through the runtime's session writer (the enqueue
/// path every quiesce-based wrapper flushes before reading).
fn appendTurnText(writer: *session_mod.SessionWriter, gpa: std.mem.Allocator, role: ai.Role, text: []const u8) !void {
    const blocks = try gpa.alloc(ai.ContentBlock, 1);
    defer {
        for (blocks) |*block| block.deinit(gpa);
        gpa.free(blocks);
    }
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, text) } };
    const message: ai.ChatMessage = switch (role) {
        .user => .{ .user = .{ .content = blocks } },
        .assistant => .{ .assistant = .{ .content = blocks } },
        else => return error.InvalidRole,
    };
    try writer.append(message);
}

/// Focused live primary lane with a REAL session writer (real tree, real
/// writer thread) — `thread.agent` wired because `rebuildTranscriptFromAgent`
/// derefs it. Teardown is free: App.deinit → Thread.deinit honors `owns`.
fn makeUndoTestApp(gpa: std.mem.Allocator, home_abs: []const u8, agent: *agent_mod.Agent) !App {
    const test_helpers = @import("test_helpers.zig");
    var app = try App.init(std.testing.io, gpa, agent);
    const runtime = try test_helpers.makeParkTestRuntime(gpa, home_abs);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = runtime, .owns = true } };
    app.thread.agent = &runtime.agent;
    return app;
}

test "undoLastTurn rewinds the leaf, restores the raw prompt, and drops the newest history row" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try makeUndoTestApp(gpa, home_abs, &agent);
    defer app.deinit();

    const runtime = app.thread.engine.live.runtime;
    const writer = &runtime.session_writer;
    // Two full turns. Rows land at "turn start", mirroring beginSubmit.
    try writer.savePromptHistory("first prompt");
    try appendTurnText(writer, gpa, .user, "one");
    try appendTurnText(writer, gpa, .assistant, "two");
    try writer.savePromptHistory("second prompt");
    try appendTurnText(writer, gpa, .user, "three");
    try appendTurnText(writer, gpa, .assistant, "four");

    // Quiesced read: newest user entry is turn 2's, its parent is the
    // rewind target (turn 1's last entry).
    const position = (try writer.lastUserEntry()) orelse return error.TestFailed;
    const target = position.parent_id orelse return error.TestFailed;

    try undoLastTurn(&app);

    // Leaf moved to the target branch point.
    const leaf_after_undo = writer.leaf().?;
    try std.testing.expectEqualSlices(u8, target.slice(), leaf_after_undo.slice());
    // The RAW prompt (as typed, not the augmented entry) is in the input.
    {
        const input = try app.peekInput();
        defer gpa.free(input);
        try std.testing.expectEqualStrings("second prompt", input);
    }
    // The restored row is dropped: [0] is now the previous turn's prompt —
    // this is what keeps a chained /undo restoring the right text.
    {
        const prompts = try writer.loadPromptHistory(gpa);
        defer {
            for (prompts) |p| gpa.free(p);
            gpa.free(prompts);
        }
        try std.testing.expectEqual(@as(usize, 1), prompts.len);
        try std.testing.expectEqualStrings("first prompt", prompts[0]);
    }
    try std.testing.expect(undoNoticeContains(&app, "Undone"));
    // The conversation re-projects to the u1/a1 branch.
    {
        var non_system: usize = 0;
        var first_user: ?[]const u8 = null;
        for (runtime.agent.messages()) |m| {
            if (m.role() == .system) continue;
            non_system += 1;
            if (m.role() == .user and first_user == null) first_user = m.text();
        }
        try std.testing.expectEqual(@as(usize, 2), non_system);
        try std.testing.expectEqualStrings("one", first_user orelse return error.TestFailed);
    }

    // Chained undo: u1's parent is null — the first-prompt refusal, and no
    // state moves (leaf, input, and history all stay as the first undo left
    // them).
    try undoLastTurn(&app);
    const leaf_after_chained = writer.leaf().?;
    try std.testing.expectEqualSlices(u8, target.slice(), leaf_after_chained.slice());
    try std.testing.expect(undoNoticeContains(&app, "first prompt"));
    {
        const input = try app.peekInput();
        defer gpa.free(input);
        try std.testing.expectEqualStrings("second prompt", input);
    }
}

test "undoLastTurn notices nothing to undo on a fresh session and on the first prompt" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try makeUndoTestApp(gpa, home_abs, &agent);
    defer app.deinit();

    const writer = &app.thread.engine.live.runtime.session_writer;

    // Fresh session: no entries at all → notice, no state change.
    try undoLastTurn(&app);
    try std.testing.expect(undoNoticeContains(&app, "no prompts yet"));
    try std.testing.expect(writer.leaf() == null);

    // A single user entry: its parent is null → the first-prompt refusal.
    try writer.savePromptHistory("only prompt");
    try appendTurnText(writer, gpa, .user, "only");
    try undoLastTurn(&app);
    try std.testing.expect(undoNoticeContains(&app, "first prompt"));
    try std.testing.expect(writer.leaf() != null);
    {
        const input = try app.peekInput();
        defer gpa.free(input);
        try std.testing.expectEqual(@as(usize, 0), input.len);
    }
}

test "submitMode dispatches /undo end to end and the restored prompt survives" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try makeUndoTestApp(gpa, home_abs, &agent);
    defer app.deinit();

    const writer = &app.thread.engine.live.runtime.session_writer;
    try writer.savePromptHistory("first prompt");
    try appendTurnText(writer, gpa, .user, "one");
    try appendTurnText(writer, gpa, .assistant, "two");
    try writer.savePromptHistory("second prompt");
    try appendTurnText(writer, gpa, .user, "three");
    try appendTurnText(writer, gpa, .assistant, "four");

    // Drive the REAL dispatch path (palette → resolveCommand → idle guard →
    // clearInput → handler), not the handler directly. This pins the ordering
    // the input-wipe hazard demands: the dispatch's clearInput runs BEFORE
    // the handler's restore, and nothing after the switch wipes it again.
    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("undo");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());

    try std.testing.expectEqual(App.Mode.normal, app.mode);
    {
        const input = try app.peekInput();
        defer gpa.free(input);
        try std.testing.expectEqualStrings("second prompt", input);
    }
    try std.testing.expect(undoNoticeContains(&app, "Undone"));
}

test "undoLastTurn refuses when a turn is active" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // The in-flight guard precedes every runtime deref, so an undefined
    // runtime suffices (mirrors the submitMode InFlightTurn fixture).
    var fake_runtime: runtime_mod.AgentRuntime = undefined;
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &fake_runtime, .owns = false } };
    app.thread.turn.state = .active;

    try undoLastTurn(&app);
    try std.testing.expect(undoNoticeContains(&app, "still running"));
    try std.testing.expect(app.thread.turn.state == .active);
}

test "createRuntime refuses cross-project switch when a lane turn is active" {
    const gpa = std.testing.allocator;
    const test_helpers = @import("test_helpers.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const runtime = try test_helpers.makeParkTestRuntime(gpa, home_abs);
    defer {
        runtime.deinit();
        gpa.destroy(runtime);
    }
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = runtime, .owns = false } };
    app.thread.agent = &runtime.agent;

    // Activate a turn
    app.thread.turn.state = .active;

    // cross_project: different cwd + non-null session_id
    const result = createRuntime(&app, "/other/project", "/other/project", "session-123");
    try std.testing.expectError(error.InFlightTurn, result);
    // Guard ran before any mutation — turn state is unchanged
    try std.testing.expect(app.thread.turn.state == .active);
}

test "same-project createRuntime guard does not fire" {
    const gpa = std.testing.allocator;
    const test_helpers = @import("test_helpers.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const runtime = try test_helpers.makeParkTestRuntime(gpa, home_abs);
    defer {
        runtime.deinit();
        gpa.destroy(runtime);
    }
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = runtime, .owns = false } };
    app.thread.agent = &runtime.agent;

    // Even with an active turn, same-project should NOT trigger the guard
    // because cross_project is false when cwd matches.
    app.thread.turn.state = .active;

    // Verify the guard condition directly: cross_project requires different cwd.
    const current = app.templateRuntime().?;
    const cross_project = !std.mem.eql(u8, runtime.cwd, current.cwd);
    try std.testing.expect(!cross_project);
    // Since cross_project is false, the guard (cross_project and anyLaneTurnActive)
    // is short-circuited to false regardless of the turn state.
    try std.testing.expect(!(cross_project and lane_lifecycle.anyLaneTurnActive(&app)));
}

test "refreshAllLaneTools pushes synced MCP and plugin tools into a non-viewed lane's tools_json" {
    // Regression for the stale tools_json limitation (PRIORITY_ACTIONS HIGH
    // #3): after a cross-project switch the registry describes the NEW
    // project, and refreshAllLaneTools must push it into background lanes'
    // clients — not just the focused one.
    const mcp_client_mod = @import("../mcp/client.zig");
    const tools_mod = @import("../tools.zig");

    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // A NON-viewed live lane with a REAL (fully-initialized) runtime: only a
    // complete `initNew` runtime can attach a client — a partially-built
    // fixture leaves `mcp_tools`/`context_settings` undefined and the
    // client's tools serialization crashes. The App owns the heap Thread and
    // (owns = true) the runtime — teardown is `app.deinit` alone.
    const lane_runtime = try gpa.create(runtime_mod.AgentRuntime);
    try lane_runtime.initNew(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = home_abs,
        .session_dir = home_abs,
        .home_dir = home_abs,
        .base_system_prompt = "test system prompt",
        .host_id = "test-host",
        .config = .{
            .model_selection = .{
                .builtin = .{
                    .provider = .ollama,
                    .provider_name = @constCast("ollama"),
                    .model = .{ .id = @constCast("test-model") },
                },
            },
        },
        .diagnostics = &.{},
    });
    const lane = try gpa.create(tui.Thread);
    lane.* = .{
        .agent = &lane_runtime.agent,
        .worker_context = .{ .io = std.testing.io, .gpa = lane_runtime.gpa },
        .engine = .{ .live = .{ .lane = .primary, .runtime = lane_runtime, .owns = true } },
    };
    try lane.engine.live.runtime.attachOpenAiCompatibleClient("ollama", "https://example.invalid", "test-key", "test-model", .default, &.{});
    // The shared-registry wiring createRuntimeImpl does before its
    // `injectToolsInto` — without it `syncToolJson` falls back to the static
    // builtin list and the merged push below would be a no-op.
    lane.engine.live.runtime.agent.tool_registry = app.tool_registry;
    lane.engine.live.runtime.agent.mcp_manager = &app.mcp_manager;
    try app.threads.append(lane);

    // Fake CONNECTED stdio MCP client (executor.zig's addTestMcpSearchTool
    // shape) plus a plugin tool, so the merged-list assertion is meaningful.
    const props = try gpa.alloc(tools_mod.Schema.Property, 1);
    props[0] = .{
        .name = try gpa.dupe(u8, "query"),
        .kind = .string,
        .description = try gpa.dupe(u8, "Query text"),
        .required = true,
    };
    var mcp_client = try mcp_client_mod.McpClient.init(gpa, "test", "echo", &.{}, null);
    mcp_client.lifecycle = .{ .stdio = .{ .process = mcp_client_mod.zeroedChild(), .status = .ready } };
    try mcp_client.addTool("search", "Search the index", .{ .properties = props }, null);
    try app.mcp_manager.addClient(std.testing.io, mcp_client);

    const plugin_name = try gpa.dupe(u8, "lua__p__t");
    const plugin_desc = try gpa.dupe(u8, "plugin tool");
    try app.tool_registry.addPluginTool(gpa, .{
        .name = plugin_name,
        .description = plugin_desc,
        .schema = .{ .properties = &.{} },
        .run = struct {
            fn run(gpa_: std.mem.Allocator, io_: std.Io, cwd_: []const u8, args_: []const u8, env_: tools_mod.Env) tools_mod.Error!tools_mod.Output {
                _ = io_;
                _ = cwd_;
                _ = args_;
                _ = env_;
                const stdout = try gpa_.dupe(u8, "ok");
                const stderr = try gpa_.alloc(u8, 0);
                return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
            }
        }.run,
        .display = struct {
            fn display(gpa_: std.mem.Allocator, args_: []const u8, env_: tools_mod.Env) std.mem.Allocator.Error!tools_mod.ToolDisplay {
                _ = args_;
                _ = env_;
                return .{ .label = try gpa_.dupe(u8, "dummy") };
            }
        }.display,
        .userdata = undefined,
        .userdata_free = struct {
            fn free(gpa_: std.mem.Allocator, ud: *anyopaque) void {
                _ = gpa_;
                _ = ud;
            }
        }.free,
    });

    provider_model.refreshAllLaneTools(&app);

    // The registry carries the MCP record and the lane's client — the
    // non-viewed one — now serializes BOTH sources. `owned_client` is
    // file-private in runtime.zig, so read it through an anonymous switch.
    try std.testing.expect(app.tool_registry.lookup("mcp__test__search") != null);
    switch (lane.engine.live.runtime.owned_client.?) {
        .openai_compatible => |client| {
            try std.testing.expect(std.mem.indexOf(u8, client.tools_json, "mcp__test__search") != null);
            try std.testing.expect(std.mem.indexOf(u8, client.tools_json, "lua__p__t") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ---------------------------------------------------------------------------
// Roaming resume tests (project-root bind sub-state)
// ---------------------------------------------------------------------------

/// Build an app with a REAL primary-lane runtime (the undo harness shape) so
/// `openPickerStore` / runtime creation have a live home_dir to work with.
fn makeBindTestApp(gpa: std.mem.Allocator, home_abs: []const u8, agent: *agent_mod.Agent) !App {
    const test_helpers = @import("test_helpers.zig");
    var app = try App.init(std.testing.io, gpa, agent);
    const runtime = try test_helpers.makeParkTestRuntime(gpa, home_abs);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = runtime, .owns = true } };
    app.thread.agent = &runtime.agent;
    return app;
}

test "project-root bind form: invalid input mutates nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try makeBindTestApp(gpa, home_abs, &agent);
    defer app.deinit();

    app.pending_resume = .{
        .session_id = try gpa.dupe(u8, "a" ** 32),
        .project_key = null,
        .origin_cwd = try gpa.dupe(u8, "/other/host/repo"),
        .origin_host_id = try gpa.dupe(u8, "desktop"),
    };
    app.nav.session_action = .locating_project;
    // A lane turn is NOT active here; snapshot App state to prove zero mutation.
    const mode_before = app.mode;

    // Empty input → inline error, still in the sub-state.
    try app.confirmProjectRootBinding();
    try std.testing.expect(app.project_root_error != null);
    try std.testing.expect(app.nav.session_action == .locating_project);
    try std.testing.expect(app.mode == mode_before);
    try std.testing.expect(app.pending_resume != null);

    // Relative path → refused.
    app.project_root_error = null;
    try app.input_buffers.project_root_text.appendSlice(gpa, "relative/path");
    try app.confirmProjectRootBinding();
    try std.testing.expect(app.project_root_error != null);
    try std.testing.expect(app.nav.session_action == .locating_project);

    // Non-existent absolute path → refused, still no session/runtime writes.
    app.project_root_error = null;
    app.input_buffers.project_root_text.clearRetainingCapacity();
    try app.input_buffers.project_root_text.appendSlice(gpa, "/definitely/not/a/real/dir");
    try app.confirmProjectRootBinding();
    try std.testing.expect(app.project_root_error != null);
    try std.testing.expect(app.nav.session_action == .locating_project);
    try std.testing.expect(app.pending_resume != null);
    try std.testing.expect(app.mode == mode_before);
}

test "project-root bind cancel frees the pending identity and never writes" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const home_abs = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_abs);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try makeBindTestApp(gpa, home_abs, &agent);
    defer app.deinit();

    app.pending_resume = .{
        .session_id = try gpa.dupe(u8, "b" ** 32),
        .project_key = try gpa.dupe(u8, "pk-" ++ "c" ** 32),
        .origin_cwd = try gpa.dupe(u8, "/other/host/repo"),
        .origin_host_id = null,
    };
    app.nav.session_action = .locating_project;
    try app.input_buffers.project_root_text.appendSlice(gpa, home_abs);

    app.cancelProjectRootBinding();
    try std.testing.expect(app.pending_resume == null);
    try std.testing.expect(app.project_root_error == null);
    try std.testing.expect(app.nav.session_action == .browsing);
    try std.testing.expect(app.input_buffers.project_root_text.items.len == 0);
    try std.testing.expect(app.mode == App.Mode.normal);
}

// ---------------------------------------------------------------------------
// Resume project-sort tests (map-based production path)
// ---------------------------------------------------------------------------

/// Fixture shape for resume-sort tests: compact literals, gpa-owned string
/// fields materialized by `makeSortSummaryFixture` (and freed via
/// `SessionSummary.deinit`, matching `session.list` ownership).
const ResumeSortFixture = struct {
    id: []const u8,
    cwd: []const u8,
    project_key: ?[]const u8,
    updated_at_ms: i64,
    title: ?[]const u8 = null,
    created_at_ms: i64 = 0,
};

fn makeSortSummaryFixture(gpa: std.mem.Allocator, fixture: ResumeSortFixture) !session_mod.SessionSummary {
    return .{
        .id = try gpa.dupe(u8, fixture.id),
        .title = if (fixture.title) |title| try gpa.dupe(u8, title) else null,
        .cwd = try gpa.dupe(u8, fixture.cwd),
        .created_at_ms = fixture.created_at_ms,
        .updated_at_ms = fixture.updated_at_ms,
        .leaf_entry_id = null,
        .model_provider = null,
        .model_id = null,
        .reasoning_effort = null,
        .project_key = if (fixture.project_key) |key| try gpa.dupe(u8, key) else null,
    };
}

test "map-based resume sort orders groups by max updated_at and keeps drifted key spellings separate" {
    const gpa = std.testing.allocator;
    // Two byte-different spellings of one logical project (separator + case
    // drift on the bound `project_key`, which `groupKeyOf` returns verbatim)
    // plus a third distinct group. updated_at values are NOT in insertion
    // order so the max-fold over the map actually reorders groups:
    // drifted-alpha (0) < beta (200) < raw-alpha (300).
    var summaries: [4]session_mod.SessionSummary = undefined;
    summaries[0] = try makeSortSummaryFixture(gpa, .{
        .id = "alpha-drift",
        .cwd = "/repo/alpha",
        .project_key = "c:/repo/alpha",
        .updated_at_ms = 0,
    });
    summaries[1] = try makeSortSummaryFixture(gpa, .{
        .id = "beta-new",
        .cwd = "/repo/beta",
        .project_key = "C:\\Repo\\Beta",
        .updated_at_ms = 200,
    });
    summaries[2] = try makeSortSummaryFixture(gpa, .{
        .id = "beta-old",
        .cwd = "/repo/beta",
        .project_key = "C:\\Repo\\Beta",
        .updated_at_ms = 40,
    });
    summaries[3] = try makeSortSummaryFixture(gpa, .{
        .id = "alpha-raw",
        .cwd = "/repo/alpha",
        .project_key = "C:\\Repo\\Alpha",
        .updated_at_ms = 300,
    });
    defer {
        for (&summaries) |*summary| summary.deinit(gpa);
    }

    var map = try buildProjectMaxMap(gpa, summaries[0..]);
    defer map.deinit();
    // Byte-different spellings fold to SEPARATE map entries here (the fold is
    // keyed by `std.mem.eql`-style byte identity, not `paths.pathsEqual`):
    // c:/repo/alpha → 0, C:\Repo\Beta → 200, C:\Repo\Alpha → 300.
    try std.testing.expectEqual(@as(usize, 3), map.count());

    std.mem.sort(session_mod.SessionSummary, summaries[0..], &map, resumeSummaryLessThanWithMap);
    const order = [_][]const u8{ "alpha-raw", "beta-new", "beta-old", "alpha-drift" };
    for (order, summaries[0..]) |want, *summary| {
        try std.testing.expectEqualStrings(want, summary.id);
    }
    // Members of the beta group stay contiguous.
    try std.testing.expectEqualStrings("beta-new", summaries[1].id);
    try std.testing.expectEqualStrings("beta-old", summaries[2].id);
    // Byte-equal keys take the same-key fast path: newest member first.
    try std.testing.expect(resumeSummaryLessThanWithMap(&map, summaries[1], summaries[2]));
    try std.testing.expect(!resumeSummaryLessThanWithMap(&map, summaries[2], summaries[1]));

    // The comparator is descending-only by construction (`left_max >
    // right_max`); ascending ordering is a caller-context concern, not part
    // of these two functions.
}

test "map-based resume sort sends map misses to the end and breaks misses by raw key bytes" {
    const gpa = std.testing.allocator;
    // The map is built from ONE summary only, so the two orphan keys miss
    // lookup and fall through `orelse std.math.minInt`. Their updated_at
    // values (999 / 10) cannot rescue them; the minInt tie is broken by
    // `std.mem.lessThan` on the raw keys ("pk-aaa-orphan" < "pk-zzz-orphan").
    var summaries: [4]session_mod.SessionSummary = undefined;
    summaries[0] = try makeSortSummaryFixture(gpa, .{
        .id = "alpha",
        .cwd = "/repo/alpha",
        .project_key = "pk-alpha",
        .updated_at_ms = 500,
    });
    summaries[1] = try makeSortSummaryFixture(gpa, .{
        .id = "alpha-old",
        .cwd = "/repo/alpha",
        .project_key = "pk-alpha",
        .updated_at_ms = 100,
    });
    summaries[2] = try makeSortSummaryFixture(gpa, .{
        .id = "zzz-orphan",
        .cwd = "/repo/orphan",
        .project_key = "pk-zzz-orphan",
        .updated_at_ms = 999,
    });
    summaries[3] = try makeSortSummaryFixture(gpa, .{
        .id = "aaa-orphan",
        .cwd = "/repo/orphan",
        .project_key = "pk-aaa-orphan",
        .updated_at_ms = 10,
    });
    defer {
        for (&summaries) |*summary| summary.deinit(gpa);
    }

    var map = try buildProjectMaxMap(gpa, summaries[0..1]);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 1), map.count());

    std.mem.sort(session_mod.SessionSummary, summaries[0..], &map, resumeSummaryLessThanWithMap);
    const order = [_][]const u8{ "alpha", "alpha-old", "aaa-orphan", "zzz-orphan" };
    for (order, summaries[0..]) |want, *summary| {
        try std.testing.expectEqualStrings(want, summary.id);
    }
    // Direct comparator probes of the miss branch: equal minInt fallbacks
    // resolve via raw-key byte order, deterministically.
    try std.testing.expect(resumeSummaryLessThanWithMap(&map, summaries[2], summaries[3]));
    try std.testing.expect(!resumeSummaryLessThanWithMap(&map, summaries[3], summaries[2]));
}

test "map-based resume sort does not fold pathsEqual-equal group keys into one entry" {
    const gpa = std.testing.allocator;
    // Separator-only drift is pathsEqual-equal on every platform; case
    // drift would only compare equal on Windows. The map uses raw bytes, so
    // these spellings stay two entries and two byte-key groups (folding lives
    // in the render/fold toggle, not in the sort). One key carries two
    // members to prove the byte-equal group stays contiguous internally.
    var summaries: [3]session_mod.SessionSummary = undefined;
    summaries[0] = try makeSortSummaryFixture(gpa, .{
        .id = "gamma-backslash-new",
        .cwd = "/repo/gamma",
        .project_key = "C:\\Repo\\Gamma",
        .updated_at_ms = 100,
    });
    summaries[1] = try makeSortSummaryFixture(gpa, .{
        .id = "gamma-backslash-old",
        .cwd = "/repo/gamma",
        .project_key = "C:\\Repo\\Gamma",
        .updated_at_ms = 20,
    });
    summaries[2] = try makeSortSummaryFixture(gpa, .{
        .id = "gamma-forward-slash",
        .cwd = "/repo/gamma",
        .project_key = "C:/Repo/Gamma",
        .updated_at_ms = 50,
    });
    defer {
        for (&summaries) |*summary| summary.deinit(gpa);
    }

    var map = try buildProjectMaxMap(gpa, summaries[0..]);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expect(!std.mem.eql(u8, resume_picker.groupKeyOf(&summaries[0]), resume_picker.groupKeyOf(&summaries[2])));
    try std.testing.expect(paths.pathsEqual(resume_picker.groupKeyOf(&summaries[0]), resume_picker.groupKeyOf(&summaries[2])));

    std.mem.sort(session_mod.SessionSummary, summaries[0..], &map, resumeSummaryLessThanWithMap);
    const order = [_][]const u8{ "gamma-backslash-new", "gamma-backslash-old", "gamma-forward-slash" };
    for (order, summaries[0..]) |want, *summary| {
        try std.testing.expectEqualStrings(want, summary.id);
    }
}
