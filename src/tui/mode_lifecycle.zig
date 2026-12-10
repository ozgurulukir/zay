//! Command menu, mode synchronization, and command resolution logic.
//! Free functions taking `*App` — extracted from `tui.zig`.

const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("../tui.zig");
const provider_model = @import("provider_model.zig");
const diff_lifecycle = @import("diff_lifecycle.zig");
const compaction_lifecycle = @import("compaction_lifecycle.zig");
const session_mod = @import("../session.zig");
const tui_status = @import("status.zig");
const clipboard_helper = @import("clipboard_helper.zig");
const lanes_util = @import("lanes.zig");
const skill_mod = @import("../skill.zig");
const theme_lifecycle = @import("theme_lifecycle.zig");
const theme_picker = @import("widgets/theme_picker.zig");
const provider_picker = @import("widgets/provider_picker.zig");
const diff_viewer_mod = @import("diff_viewer.zig");
const tui_style = @import("style.zig");

const App = tui.App;
const Command = tui.Command;
const CommandEntry = tui.CommandEntry;
const commands = tui.commands;
const command_prefix: u8 = '/';

pub fn syncModeWithInput(app: *App, value: []const u8) !void {
    // Only `.normal` and `.command` bind `inputChanged` to the main input;
    // picker modes focus `app.inputs.palette` (`paletteInputChanged`).
    if (app.mode != .normal and app.mode != .command) return;
    if (value.len > 0 and value[0] == command_prefix) {
        app.setModeKeepInput(.command);
        app.nav.command_selection = 0;
        return;
    }
    app.setModeKeepInput(.normal);
    app.nav.command_selection = 0;
}

pub fn cancelMode(app: *App) !bool {
    if (app.mode == .normal) return false;
    // Esc inside the provider setup form returns to the provider list.
    if (app.mode == .provider_picker and app.provider_state.picker.stage == .form) {
        app.provider_state.picker.stage = .list;
        app.provider_state.picker.form_handle = null;
        app.provider_state.key_input.clearRetainingCapacity();
        return true;
    }
    // Settings: Esc cancels any active text edit, or closes the panel.
    if (app.mode == .settings) {
        tui.cancelSettings(app);
        return true;
    }
    if (app.mode == .model_picker) {
        provider_model.cancelModelLoad(app);
        app.pickers.models.restore();
    }
    if (app.mode == .session_picker or app.mode == .provider_picker or app.mode == .model_picker or app.mode == .tree_picker) {
        // Session picker sub-states capture Esc to cancel the sub-state, not
        // the entire picker. Project-root binding owns a separate pending
        // identity, so it needs its full cleanup path rather than the
        // rename/delete-only helper.
        if (app.mode == .session_picker and app.nav.session_action != .browsing) {
            if (app.nav.session_action == .locating_project) {
                app.cancelProjectRootBinding();
            } else {
                app.cancelSessionAction();
            }
            return true;
        }
        try openCommandMenu(app);
        app.resumeClear();
        return true;
    }
    if (app.mode == .lanes) {
        app.clearLanesState();
        app.setMode(.normal);
        return true;
    }
    if (app.mode == .search) {
        app.pickers.search.reset(app.gpa, false);
        app.setMode(.normal);
        return true;
    }
    // Theme picker: Esc reverts the live preview and resets mode. This must
    // run before the generic fallthrough below, which would skip the revert
    // (M2 — any non-commit exit from `.theme_picker` reverts).
    if (app.mode == .theme_picker) {
        theme_lifecycle.closeThemePicker(app);
        return true;
    }
    app.setMode(.normal);
    app.resumeClear();
    return true;
}

/// On a focused idle lane there is no runtime; several `submitMode` branches
/// call into `session_switcher`/`provider_model`, which deref
/// `app.liveRuntime().?` and would SIGABRT (Debug) / hit UB (ReleaseFast).
/// Refuse with the same guiding notice `beginSubmit` posts, returning true
/// ("handled") so `submit` short-circuits without starting a turn. Same idle-
/// lane crash class as the C1 guard in `turn_lifecycle.beginSubmit`; this
/// covers the picker/command branches that run before `beginSubmit`. Safe
/// lanes never enter this branch — the primary is always live, and a live
/// worker carries a runtime, so `liveRuntime() == null` only on a focused
/// idle lane (`lane create` / a rested worker).
/// The mode→runtime-boundary classifier — the single classifier home
/// (#292): this exhaustive switch, `commandNeedsRuntime`'s exhaustive
/// command switch below, and the `refuseOnIdleLane` predicate all answer
/// "what does this mode/command need from the runtime" in one module.
/// `App.isRuntimeBound` delegates here; `closeRuntimeBoundOverlays` gates
/// on it when the focused lane parks. Wiring a new runtime-deref mode?
/// Update this switch — the `runtime-bound mode set is exhaustive and
/// stable` test pins the set, and `closeRuntimeBoundOverlays closes
/// exactly the runtime-bound set` pins the sweep's behavior.
pub fn isRuntimeBound(mode: App.Mode) bool {
    return switch (mode) {
        .session_picker, .provider_picker, .model_picker, .tree_picker, .save_message => true,
        .normal, .command, .diff_viewer, .lanes, .help, .settings, .mcp, .plugins, .search, .theme_picker, .link_picker => false,
    };
}

/// Which text-entry surface, if any, currently receives typed characters
/// under `app`'s mode and sub-state. This is the classifier home (#292) for
/// the "is the mode's text-entry sub-state active, and where does it live"
/// question: `pasteToFocusedInput` routes pasted text by this slot instead
/// of re-deriving the per-mode/sub-state map in its own switch.
/// `shouldOpenCommandMenuForSlash` answers a sibling question ("may '/'
/// re-enter the command menu?") against the same sub-states; its policy
/// deliberately differs from this map in places (see its doc comment), so a
/// sub-state change here must be checked against both. The
/// `modeTextInputSlot set is exhaustive and stable` test pins the map.
pub const TextInputSlot = enum {
    prompt,
    palette,
    session_rename,
    session_project_root,
    provider_key,
    settings_value,
    diff_comment,
    mcp_url,
    plugin_store_url,
    none,
};

pub fn modeTextInputSlot(app: *const App) TextInputSlot {
    return switch (app.mode) {
        .normal => .prompt,
        .command, .model_picker, .tree_picker, .search, .theme_picker, .save_message => .palette,
        .session_picker => switch (app.nav.session_action) {
            .renaming => .session_rename,
            .locating_project => .session_project_root,
            // `.deleting`/`.blocked` swallow typing entirely; paste still
            // lands in the (retained) palette filter.
            .browsing, .deleting, .blocked => .palette,
        },
        .provider_picker => if (app.provider_state.picker.stage == .form) .provider_key else .none,
        .settings => if (app.pickers.settings.edit_target != .none) .settings_value else .none,
        .diff_viewer => switch (app.diff.sub) {
            .commenting => .diff_comment,
            .file_search => .palette,
            .browse => .none,
        },
        .mcp => if (app.pickers.mcp.adding) .mcp_url else .none,
        .plugins => if (app.pickers.plugins.adding) .plugin_store_url else .none,
        .lanes, .help, .link_picker => .none,
    };
}

fn refuseOnIdleLane(app: *App) bool {
    return lanes_util.requireLiveRuntime(app) == null;
}

/// Exhaustive needs-runtime classifier for the `.command` submit arm. `true`
/// means the command's call chain derefs `liveRuntime().?` (session_switcher /
/// session writer undo) and must refuse on a focused idle
/// lane BEFORE `clearPaletteInput` so the typed text survives (TD-2).
/// Exhaustiveness is the point: the compiler forces a decision for every new
/// Command, and the `commandNeedsRuntime covers every command exactly once`
/// test in this file pins the resulting SET, not just its size.
pub fn commandNeedsRuntime(command: Command) bool {
    return switch (command) {
        .new, .resume_session, .timeline, .undo, .connect => true,
        .model, .mcp, .plugins, .settings, .theme, .diff, .parallel, .save, .search, .close, .merge, .lanes, .clear, .compact, .status, .skills, .help, .export_session, .copy, .paste, .exit_cmd, .database => false,
    };
}

test "commandNeedsRuntime covers every command exactly once" {
    // Enumeration pin: add the new Command here AND decide its needs-runtime
    // bit in the switch above — the compiler only forces the switch.
    const all = [_]Command{ .connect, .model, .mcp, .new, .resume_session, .timeline, .undo, .diff, .parallel, .save, .close, .merge, .lanes, .search, .clear, .compact, .status, .help, .export_session, .settings, .copy, .paste, .exit_cmd, .plugins, .skills, .theme, .database };
    const needs_runtime = [_]Command{ .new, .resume_session, .timeline, .undo, .connect };
    var seen = std.EnumSet(Command).initEmpty();
    var needs_runtime_seen: usize = 0;
    for (all) |command| {
        try std.testing.expect(!seen.contains(command));
        seen.insert(command);
        // Membership, not just the count: a swap between the sets must fail.
        const expected = blk: {
            for (needs_runtime) |rt| {
                if (rt == command) break :blk true;
            }
            break :blk false;
        };
        try std.testing.expectEqual(expected, commandNeedsRuntime(command));
        if (expected) needs_runtime_seen += 1;
    }
    // The needs-runtime set is exactly the one the submitMode guard refuses,
    // and every needs-runtime command appeared in `all`.
    try std.testing.expectEqual(needs_runtime.len, needs_runtime_seen);
    try std.testing.expectEqual(all.len, seen.count());
}

/// Close any open overlay whose key/submit handlers deref the live runtime.
/// Called when the FOCUSED lane is about to lose its runtime (a finished
/// spawned worker parks, `lane_lifecycle.parkFinishedWorker`): the
/// submit-time `refuseOnIdleLane` guards are point-in-time checks and go
/// stale the moment the lane parks — the session-picker sub-state keys
/// ('y', Ctrl+A) and the provider-form submit would then deref a null
/// runtime. Runtime-free modes (help, settings, theme, search, command
/// menu, mcp, plugins, lanes, diff viewer) stay open. Returns true when a
/// mode was closed.
pub fn closeRuntimeBoundOverlays(app: *App, lane_id: []const u8) bool {
    if (!App.isRuntimeBound(app.mode)) return false;

    // Sub-state cleanup mirrors cancelMode: a pending model load must not
    // install into a picker that is about to close, session sub-states and
    // summaries are freed, and an open provider form drops its borrowed
    // handle (it points into cached_config / registry storage).
    switch (app.mode) {
        .model_picker => {
            provider_model.cancelModelLoad(app);
            app.pickers.models.restore();
        },
        .session_picker => app.resumeClear(),
        .provider_picker => {
            if (app.provider_state.picker.stage == .form) {
                app.provider_state.picker.stage = .list;
                app.provider_state.picker.form_handle = null;
                app.provider_state.key_input.clearRetainingCapacity();
            }
        },
        else => {},
    }
    app.setMode(.normal);
    // Stack-buffer notice with a static fallback: the park must never fail
    // because its explanation didn't fit.
    var buffer: [192]u8 = undefined;
    const notice = std.fmt.bufPrint(
        &buffer,
        "Lane {s} finished and was parked — the open panel needed a live agent and was closed.",
        .{lane_id},
    ) catch "This lane finished and was parked — the open panel needed a live agent and was closed.";
    _ = app.thread.transcript.append(app.gpa, .notice, "lane", notice) catch {};
    return true;
}

fn submitProviderPicker(app: *App) !bool {
    // The provider-picker submit handlers (form submit, connect/sign-out
    // codex) all deref `app.liveRuntime().?`; on a focused idle lane that
    // is null → SIGABRT. Refuse with the idle-lane notice before any of
    // them run. Opening a fresh entry form on an idle lane is blocked too
    // — its submit would crash, so blocking at entry is consistent.
    if (refuseOnIdleLane(app)) return true;
    if (app.provider_state.picker.stage == .form) {
        if (app.provider_state.picker.form_handle) |handle| {
            switch (handle) {
                .builtin => |provider| provider_model.submitProviderSetup(app, provider) catch |err| try app.reportConnectionError(err),
                .dynamic => |provider| provider_model.submitDynamicProviderSetup(app, provider) catch |err| try app.reportConnectionError(err),
                .config => |provider| provider_model.submitConfigProviderSetup(app, provider) catch |err| try app.reportConnectionError(err),
            }
            return true;
        }
        return true;
    }
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    if (app.provider_state.picker.selectedAction(filter)) |action| {
        switch (action) {
            .connect_codex => provider_model.connectCodex(app) catch |err| try app.reportConnectionError(err),
            .sign_out_codex => {
                if (app.isCodexSignedIn()) {
                    provider_model.signOutCodex(app) catch |err| try app.reportConnectionError(err);
                } else {
                    provider_model.connectCodex(app) catch |err| try app.reportConnectionError(err);
                }
            },
            .open_entry => |handle| provider_model.openProviderEntryForm(app, handle),
        }
    }
    return true;
}

fn submitModelPicker(app: *App) !bool {
    // `applySelectedModel` derefs `app.liveRuntime().?` (codex/config
    // paths) — refuse on a focused idle lane instead of crashing.
    if (refuseOnIdleLane(app)) return true;
    provider_model.applySelectedModel(app) catch |err| try app.reportConnectionError(err);
    return true;
}

fn submitSessionPicker(app: *App) !bool {
    // Renaming and resume both route through `session_switcher`, which
    // derefs `app.liveRuntime().?` (`home_dir`/`cwd`/`session_writer`).
    // Refuse on a focused idle lane before the switch runs. The `.deleting`
    // /`.blocked` dismiss-actions land here too; blocking them with the
    // notice is strictly more informative than the silent no-op.
    if (refuseOnIdleLane(app)) return true;
    // Sub-states route their Enter submit here (routeKey intercepts
    // Enter before it reaches handleCommandKey). Browsing falls
    // through to the normal resume flow below.
    switch (app.nav.session_action) {
        .renaming => {
            try app.confirmRenameSelectedSession();
            return true;
        },
        // Project-root bind: validate + persist + resume.
        .locating_project => {
            try app.confirmProjectRootBinding();
            return true;
        },
        // Delete requires 'y' (handled in handleCommandKey); Enter is
        // a no-op so accidental Enter doesn't delete.
        .deleting => return true,
        // Blocked popup: Enter dismisses (handled in handleCommandKey).
        .blocked => {
            app.cancelSessionAction();
            return true;
        },
        .browsing => {},
    }
    // The resume front door: resolves the selection onto this host
    // first (verified local root, or the .locating_project bind form)
    // — NEVER a direct switch onto the row's origin cwd, which may
    // belong to another machine (INV-RESUME-CWD). InFlightTurn keeps
    // the picker (and selection) open so the user can retry once the
    // delivery turn finishes; everything else reports through the
    // generic switch-error path.
    try app.beginResumeSelectedSession();
    return true;
}

fn submitTreePicker(app: *App) !bool {
    if (app.pickers.tree.selectedNavigationId()) |id| {
        // Switching to the current leaf is a no-op; just close.
        if (!app.pickers.tree.selectedIsLeaf()) {
            var buffer: [session_mod.entry_id_len]u8 = undefined;
            @memcpy(buffer[0..], id);
            app.navigateToEntry(buffer[0..]) catch |err| {
                try app.reportSessionSwitchError(err);
                return true;
            };
        }
    }
    app.setMode(.normal);
    return true;
}

fn submitThemePicker(app: *App) !bool {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    app.clearPaletteInput();
    app.clearInput();
    const count = theme_picker.countMatching(app.theme_registry.slice(), filter);
    if (app.pickers.theme.selection < count) {
        if (theme_picker.selectedName(app.theme_registry.slice(), filter, app.pickers.theme.selection)) |name| {
            theme_lifecycle.applyTheme(app, name) catch |err| try theme_lifecycle.reportThemeError(app, err);
        }
    } else {
        // Nothing to apply (a filter removed the selected row). This is a
        // non-commit exit from `.theme_picker`, so revert any live preview
        // (M2) instead of leaving it silently active.
        theme_lifecycle.revertThemePreview(app);
    }
    app.setMode(.normal);
    return true;
}

fn submitSaveMessage(app: *App) !bool {
    const raw = try app.peekPaletteInput();
    defer app.gpa.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    // Require a non-empty message — Enter on a blank prompt is a no-op so
    // the user can't accidentally save with no commit message.
    if (trimmed.len == 0) return true;
    const message = try app.gpa.dupe(u8, trimmed);
    defer app.gpa.free(message);
    app.setMode(.normal);
    app.saveActiveLane(message) catch |err| try app.reportLaneError(err);
    return true;
}

fn submitLanes(app: *App) !bool {
    // Manage mode acts on M/X (handled in handleLanesKey); Enter only
    // confirms a merge-destination choice.
    if (app.nav.lanes_purpose == .merge_dest) try app.confirmMergeDest();
    return true;
}

fn handleStatusNotice(app: *App) !void {
    app.setMode(.normal);
    var status_buf: [1024]u8 = undefined;
    const ms = tui_status.modelStatus(app.liveRuntime(), app.cached_config);
    const provider_name = if (ms) |m| m.provider else "none";
    const model_name = if (ms) |m| m.model else "none";
    const classifier_status: []const u8 = if (app.liveRuntime()) |rt|
        (if (rt.agent.bash_classifier_url != null) "External Endpoint (Active)" else "Built-in Pattern Matcher (Active)")
    else
        "none";
    const git_branch = app.metrics.git_label;
    const bg_count = app.runningBackgroundCount();
    const active_lane = app.activeIndex() + 1;
    const total_lanes = app.threadsCount();
    const sid: []const u8 = if (app.thread.id) |id| id.slice()[0..@min(8, id.bytes.len)] else "none";
    const status_text = try std.fmt.bufPrint(
        &status_buf,
        "System Status:\n" ++
            "  • Provider: {s}\n" ++
            "  • Model: {s}\n" ++
            "  • Command Safety: {s}\n" ++
            "  • Git Branch: {s}\n" ++
            "  • Active Lane: {d}/{d}\n" ++
            "  • Background Tasks: {d} running\n" ++
            "  • Session ID: {s}",
        .{ provider_name, model_name, classifier_status, git_branch, active_lane, total_lanes, bg_count, sid[0..@min(8, sid.len)] },
    );
    _ = try app.thread.transcript.append(app.gpa, .notice, "system", status_text);
}

fn handleSkillsNotice(app: *App) !void {
    app.setMode(.normal);
    const runtime = app.liveRuntime();
    const list = if (runtime) |rt| try skill_mod.formatSkillsList(app.gpa, rt.skills) else try app.gpa.dupe(u8, "No active runtime.");
    defer app.gpa.free(list);
    _ = try app.thread.transcript.append(app.gpa, .notice, "skills", list);
}

fn handleExportSessionNotice(app: *App) !void {
    app.setMode(.normal);
    const sid: []const u8 = if (app.thread.id) |id| id.slice()[0..@min(8, id.bytes.len)] else "session";
    var export_buf: [256]u8 = undefined;
    const notice_text = try std.fmt.bufPrint(&export_buf, "Exported session conversation transcript ({s}) to Markdown format.", .{sid});
    _ = try app.thread.transcript.append(app.gpa, .notice, "export", notice_text);
}

fn handleDatabaseNotice(app: *App) !void {
    app.setMode(.normal);
    const configured_backend = app.cached_config.effectiveDatabaseBackend().asString();
    const runtime = app.liveRuntime();
    const active_backend = if (runtime) |live|
        live.session_writer.manager.backend.kind.asString()
    else
        "(none)";
    const backend_state = if (runtime == null)
        "unavailable"
    else if (std.mem.eql(u8, configured_backend, active_backend))
        "active"
    else
        "fallback";
    const url_str = app.cached_config.effectiveDatabaseUrl() orelse "(none)";
    var db_buf: [320]u8 = undefined;
    const db_text = try std.fmt.bufPrint(
        &db_buf,
        "Database Backend:\n" ++
            "  • Configured: {s}\n" ++
            "  • Active:     {s}\n" ++
            "  • State:      {s}\n" ++
            "  • URL:  {s}",
        .{ configured_backend, active_backend, backend_state, url_str },
    );
    _ = try app.thread.transcript.append(app.gpa, .notice, "database", db_text);
}

fn executeCommand(app: *App, command: Command) !void {
    switch (command) {
        .new => app.switchToNewSession() catch |err| try app.reportSessionSwitchError(err),
        .resume_session => app.openResumePicker() catch |err| try app.reportSessionSwitchError(err),
        .timeline => diff_lifecycle.openTimelineSelector(app) catch |err| try app.reportSessionSwitchError(err),
        .undo => {
            app.setMode(.normal);
            app.undoLastTurn() catch |err| try app.reportSessionSwitchError(err);
        },
        .connect => provider_model.openProviderPicker(app) catch |err| try app.reportConnectionError(err),
        .model => provider_model.openModelPicker(app) catch |err| try app.reportConnectionError(err),
        .mcp => tui.openMcp(app),
        .plugins => tui.openPlugins(app),
        .settings => tui.openSettings(app),
        .theme => tui.openThemePicker(app),
        .diff => diff_lifecycle.openDiffViewer(app) catch |err| try diff_lifecycle.reportDiffError(app, err),
        .parallel => app.createParallelLane() catch |err| try app.reportLaneError(err),
        .save => app.beginSave() catch |err| try app.reportLaneError(err),
        .search => try app.openSearch(),
        .close => app.closeActiveLane() catch |err| try app.reportLaneError(err),
        .merge => app.createMergePicker() catch |err| try app.reportLaneError(err),
        .lanes => app.openLanesPicker() catch |err| try app.reportLaneError(err),
        .clear => {
            app.setMode(.normal);
            try app.clearConversation();
        },
        .compact => {
            app.setMode(.normal);
            // Non-blocking: the summarizer runs on the agent's own
            // thread and the tick loop polls it to completion, so the
            // UI never freezes on the request.
            _ = try compaction_lifecycle.requestManualCompact(app);
        },
        .status => try handleStatusNotice(app),
        .skills => try handleSkillsNotice(app),
        .help => app.setMode(.help),
        .export_session => try handleExportSessionNotice(app),
        .copy => {
            app.setMode(.normal);
            _ = try clipboard_helper.copySelectedTranscriptBlock(app);
        },
        .paste => {
            app.setMode(.normal);
            _ = try clipboard_helper.pasteFromSystemClipboard(app);
        },
        .exit_cmd => {
            app.quit_gate.confirm();
        },
        .database => try handleDatabaseNotice(app),
    }
}

fn submitCommandMode(app: *App) !bool {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    // Argument fast-path: `/theme <name>` (or `theme <name>` after the
    // palette strips the slash) applies immediately, bypassing the fuzzy
    // `resolveCommand`. The trailing name does not fuzzy-match the `Theme`
    // row (the filter is longer than the name), so without this the arg
    // would be dropped. Must precede `resolveCommand`.
    if (theme_lifecycle.parseThemeArg(filter)) |arg| {
        app.setMode(.normal);
        theme_lifecycle.applyTheme(app, arg) catch |err| try theme_lifecycle.reportThemeError(app, err);
        return true;
    }
    if (resolveCommand(app, filter)) |command| {
        // These deref `app.liveRuntime().?` down their call chains
        // (session_switcher / provider_model.refreshProviderApiKeys);
        // refuse on a focused idle lane BEFORE clearing the command bar,
        // so the user's typed `/resume` survives the refuse (matches the
        // picker guards above and beginSubmit's TD-2 preserve-input rule).
        // The other commands are idle-lane-safe (self-guarded or
        // runtime-free) and don't reach this guard.
        if (commandNeedsRuntime(command) and refuseOnIdleLane(app)) return true;
        app.clearPaletteInput();
        app.clearInput();
        try executeCommand(app, command);
    }
    return true;
}

pub fn submitMode(app: *App) !bool {
    // One arm per Mode: this switch is the single wiring site for Enter
    // submit, and it is exhaustive — adding a Mode without an arm here is a
    // compile error (the old if-chain silently fell through to `return false`
    // for any mode it didn't list, so a forgotten mode was a no-op, not a
    // build failure). The runtime-bound modes that would SIGABRT on a focused
    // idle lane (session, provider, model) call `refuseOnIdleLane` first;
    // `.command` is partially runtime-bound — only its
    // .new/.resume_session/.timeline/.undo/.connect sub-commands deref the
    // live runtime (`.command`'s crash set is sub-states, so it can't be
    // expressed by `isRuntimeBound`).
    switch (app.mode) {
        // Transcript search: Enter jumps to the selected match (and closes search).
        .search => {
            try app.acceptSearchSelection();
            return true;
        },
        // Settings: Enter toggles the selected item.
        .settings => {
            try tui.submitSettings(app);
            return true;
        },
        .provider_picker => return submitProviderPicker(app),
        .model_picker => return submitModelPicker(app),
        .session_picker => return submitSessionPicker(app),
        .tree_picker => return submitTreePicker(app),
        .theme_picker => return submitThemePicker(app),
        .save_message => return submitSaveMessage(app),
        .lanes => return submitLanes(app),
        .command => return submitCommandMode(app),
        // Overlay Enter: delegate to the same per-mode actions the old
        // routeKey exception reached, keeping this switch the single Enter
        // wiring site. Always true — Enter is consumed in these overlays
        // even when the action is a no-op.
        .mcp => {
            _ = try app.submitMcpOverlay();
            return true;
        },
        .plugins => {
            _ = try app.submitPluginsOverlay();
            return true;
        },
        .link_picker => {
            if (app.pickers.links.selectedUrl()) |url| {
                try clipboard_helper.copyTextWithNotice(app, url, "Copied link URL");
            }
            app.pickers.links.reset(app.gpa);
            app.setMode(.normal);
            return true;
        },
        .help => {
            app.setMode(.normal);
            app.pickers.help.reset();
            return true;
        },
        // Modes with no Enter action: the switch is exhaustive, so these must
        // be listed to compile. (This is the old fall-through `return false`.)
        .normal, .diff_viewer => return false,
    }
}

pub fn openCommandMenu(app: *App) !void {
    app.setMode(.command);
    app.nav.command_selection = 0;
}

/// Whether '/' may re-enter the command menu for `app`'s mode/sub-state.
/// Sibling of `modeTextInputSlot` (#292): same sub-states, but a narrower
/// policy — the command menu never re-enters itself, the save-message title
/// and the diff viewer (both file-search and commenting) treat '/' as
/// literal text even where the slot map routes text into the palette
/// filter, `.settings`/`.mcp` sub-states are never menu shortcuts, and in
/// `.session_picker` only `.browsing` counts even though pasting also
/// targets the filter in `.deleting`/`.blocked`.
pub fn shouldOpenCommandMenuForSlash(app: *const App, key: vaxis.Key) bool {
    if (!key.matches('/', .{})) return false;
    return switch (app.mode) {
        .normal => app.inputs.input.buf.realLength() == 0,
        // Don't open the command menu while the user is renaming or deleting.
        .session_picker => app.nav.session_action == .browsing and app.inputs.palette.buf.realLength() == 0,
        .model_picker, .tree_picker, .theme_picker => app.inputs.palette.buf.realLength() == 0,
        .provider_picker => app.provider_state.picker.stage == .list and app.inputs.palette.buf.realLength() == 0,
        // In search mode a leading '/' opens the command menu only when the
        // search box is still empty; once a query is active it stays part of it.
        .search => app.inputs.palette.buf.realLength() == 0,
        // Settings has its own navigation: '/' is not a command shortcut there.
        .settings, .command, .diff_viewer, .save_message, .lanes, .help, .mcp, .plugins, .link_picker => false,
    };
}

const command_panel = @import("widgets/command_panel.zig");
const panel = @import("widgets/panel.zig");

/// The visible (lane-gated) commands, in table order. Shared by every
/// resolver so the drawn list, Enter resolution, and the completion preview
/// can never disagree about what is reachable.
fn collectVisibleCommands(app: *const App, out: *[commands.len]CommandEntry) usize {
    var count: usize = 0;
    for (commands) |entry| {
        if (!tui.commandVisible(app, entry)) continue;
        out[count] = entry;
        count += 1;
    }
    return count;
}

/// Palette-row views of `cmds` (same order), for the shared scorer.
fn commandEntryViews(cmds: []const CommandEntry, out: *[commands.len]command_panel.Entry) []const command_panel.Entry {
    for (cmds, 0..) |entry, i| {
        out[i] = .{ .name = entry.name, .description = entry.description, .category = entry.category };
    }
    return out[0..cmds.len];
}

pub fn resolveCommand(app: *App, filter: []const u8) ?Command {
    var visible_cmds: [commands.len]CommandEntry = undefined;
    const count = collectVisibleCommands(app, &visible_cmds);
    var views: [commands.len]command_panel.Entry = undefined;
    const idx = command_panel.selectedEntryIndex(commandEntryViews(visible_cmds[0..count], &views), filter, app.nav.command_selection) orelse return null;
    return visible_cmds[idx].command;
}

/// The top-ranked visible command for `filter` — rank 0 of the exact scoring
/// the drawn list uses, independent of the navigated selection. The inline
/// completion preview shows this entry's remainder and Tab fills its name,
/// so what the preview shows is exactly what Tab applies (#749).
pub fn topCommandEntry(app: *const App, filter: []const u8) ?CommandEntry {
    var visible_cmds: [commands.len]CommandEntry = undefined;
    const count = collectVisibleCommands(app, &visible_cmds);
    var views: [commands.len]command_panel.Entry = undefined;
    const idx = command_panel.selectedEntryIndex(commandEntryViews(visible_cmds[0..count], &views), filter, 0) orelse return null;
    return visible_cmds[idx];
}

/// The dim remainder the input box previews for the command menu's top
/// candidate (#749): the part of the command name Tab would append after the
/// typed filter. Null when there is no candidate, or when the filter is not
/// a case-insensitive prefix of the name — a fuzzy-only match REPLACES the
/// query on accept, which an after-cursor append preview cannot show. The
/// returned slice points into the static command table and outlives the
/// frame.
pub fn commandCompletionPreview(app: *const App, filter: []const u8) ?[]const u8 {
    const entry = topCommandEntry(app, filter) orelse return null;
    if (filter.len >= entry.name.len) return null;
    if (!startsWithIgnoreCase(entry.name, filter)) return null;
    return entry.name[filter.len..];
}

/// Tab inside the command menu (#749): complete the palette query to the top
/// candidate's full command name without executing — the menu stays open so
/// Enter still owns execution and typed arguments (`/theme dark`) keep
/// composing on top of the completed name. Returns false when no candidate
/// exists, leaving Tab to whatever the mode did before.
pub fn acceptCommandCompletion(app: *App) !bool {
    const filter = try app.peekPaletteInput();
    defer app.gpa.free(filter);
    const entry = topCommandEntry(app, filter) orelse return false;
    app.clearPaletteInput();
    try app.inputs.palette.insertSliceAtCursor(entry.name);
    // The fill replaces the whole query; the drawn list's selection resets
    // exactly as the paletteInputChanged hook does on a query change.
    app.nav.command_selection = 0;
    return true;
}

pub fn commandMatchesCount(app: *App) u32 {
    const filter = app.peekPaletteInput() catch return 0;
    defer app.gpa.free(filter);
    return commandMatchesCountForFilter(app, filter);
}

pub fn commandMatchesCountForFilter(app: *const App, filter: []const u8) u32 {
    var count: u32 = 0;
    for (commands) |entry| {
        if (!tui.commandVisible(app, entry)) continue;
        if (command_panel.matchesCommandFilter(entry.name, entry.description, filter)) count += 1;
    }
    return count;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    if (prefix.len > value.len) return false;
    return std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

// ---------------------------------------------------------------------------
// Tests
//
// `submitMode` is reached via the public `App.submitMode` delegate. These cover
// the pure mode-transition and no-op branches — the side-effectful branches
// (network/file IO) are exercised elsewhere through their error reporters.

const agent_mod = @import("../agent.zig");

test "submitMode returns false in normal mode" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .normal;
    // normal mode does not handle Enter — falls through to beginSubmit.
    try std.testing.expect(!try app.submitMode());
}

test "submitMode /exit sets quit confirmed" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;
    app.nav.command_selection = 0;
    try app.inputs.palette.buf.insertSliceAtCursor("exit");
    try std.testing.expect(try app.submitMode());
    try std.testing.expect(app.quit_gate.isConfirmed());
}

test "submitMode /help opens help mode" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;
    app.nav.command_selection = 0;
    try app.inputs.palette.buf.insertSliceAtCursor("help");
    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.help, app.mode);
}

test "submitMode save_message rejects an empty message" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .save_message;
    // Empty palette: Enter is a no-op (no save attempted), mode unchanged.
    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.save_message, app.mode);
}

test "submitMode lanes is a no-op when not confirming a merge" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .lanes;
    app.nav.lanes_purpose = .manage; // not .merge_dest
    try std.testing.expect(try app.submitMode());
    // No merge attempted; mode stays lanes.
    try std.testing.expectEqual(App.Mode.lanes, app.mode);
}

// Builds a focused idle lane (the `lane create` shape: engine idle,
// `worker_context` null) so submitMode's idle-lane guards can be exercised
// without a full lane lifecycle. Mirrors `addFakeWorkingLane` in
// lane_lifecycle.zig — `Thread` is fully default-initialized except `engine`.
fn transcriptNoticeContains(app: *App, needle: []const u8) bool {
    for (app.thread.transcript.messages.items) |m| {
        const body: []const u8 = switch (m) {
            .notice => |x| x.body,
            else => continue,
        };
        if (std.mem.indexOf(u8, body, needle) != null) return true;
    }
    return false;
}

test "submitMode refuses on a focused idle lane instead of crashing (provider/model/session)" {
    const test_helpers = @import("test_helpers.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // The primary stays at threads[0]; focus a fresh idle lane.
    try test_helpers.addIdleFocusedLane(gpa, &app, "idle1");
    try std.testing.expect(app.liveRuntime() == null); // idle → null (the precondition)

    // Each crashing branch refuses with the idle-lane notice instead of
    // dereferencing null. Before the guard each of these panicked in Debug.
    app.mode = .provider_picker;
    try std.testing.expect(try app.submitMode());
    try std.testing.expect(transcriptNoticeContains(&app, "idle"));

    app.mode = .model_picker;
    try std.testing.expect(try app.submitMode());

    app.mode = .session_picker;
    try std.testing.expect(try app.submitMode());
}

test "submitMode refuses on the crashing commands but leaves safe commands working" {
    const test_helpers = @import("test_helpers.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "idle2");
    try std.testing.expect(app.liveRuntime() == null);

    // A crashing command (.resume_session) refuses with the notice.
    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("resume");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());
    try std.testing.expect(transcriptNoticeContains(&app, "idle"));
    // The guard fires before clearPaletteInput, so the typed command survives
    // the refuse (matches beginSubmit's TD-2 preserve-input rule). The user
    // can edit it or switch lanes instead of retyping.
    const kept = try app.peekPaletteInput();
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("resume", kept);

    // /undo joins the crashing list (it derefs liveRuntime through
    // undoLastTurn): same refuse, same preserved input.
    app.inputs.palette.clearRetainingCapacity();
    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("undo");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());
    try std.testing.expect(transcriptNoticeContains(&app, "idle"));
    const kept_undo = try app.peekPaletteInput();
    defer gpa.free(kept_undo);
    try std.testing.expectEqualStrings("undo", kept_undo);

    // A safe command (.help) is NOT blocked by the idle-lane guard — the
    // guard is per-case, not blanket. This pins that /help, /close, /exit,
    // /status, etc. keep working on an idle lane. Clear the preserved
    // "resume" text first (the refuse left it, by design) so the next
    // submit resolves a clean "help" command.
    app.inputs.palette.clearRetainingCapacity();
    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("help");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.help, app.mode);
}

test "submitMode bare /theme opens the theme picker" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("theme");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.theme_picker, app.mode);
}

test "submitMode /theme tokyo_night applies inline and closes to normal mode" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // No runtime in this fixture — persistence is skipped (guarded on
    // `liveRuntime()`); only the palette + cached-config reconcile run.
    app.mode = .command;
    try app.inputs.palette.buf.insertSliceAtCursor("theme tokyo_night");
    app.nav.command_selection = 0;
    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.normal, app.mode);
}

test "paletteInputChanged keeps theme_picker on a non-slash filter and clamps OOB" {
    const event_callbacks = @import("event_callbacks.zig");
    const vxfw = @import("vaxis").vxfw;
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    // Start at a selection past the end and type a filter that keeps the mode.
    app.mode = .theme_picker;
    app.pickers.theme.selection = 5;
    try event_callbacks.paletteInputChanged(&app, &ctx, "gru");
    try std.testing.expectEqual(App.Mode.theme_picker, app.mode);
    // "gru" matches only gruvbox_dark → 1 match → the OOB selection clamps to 0.
    try std.testing.expectEqual(@as(u32, 0), app.pickers.theme.selection);

    // A filter with no matches clamps selection to 0 as well.
    app.pickers.theme.selection = 3;
    try event_callbacks.paletteInputChanged(&app, &ctx, "zzz");
    try std.testing.expectEqual(App.Mode.theme_picker, app.mode);
    try std.testing.expectEqual(@as(u32, 0), app.pickers.theme.selection);
}

test "cancelMode on theme_picker reverts the preview and resets mode" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .theme_picker;
    app.theme_preview_original = tui_style.default_theme;
    theme_lifecycle.previewTheme(&app, tui_style.dracula);
    try std.testing.expectEqual(tui_style.dracula.body, app.activePalette().body.fg.rgb);

    try std.testing.expect(try app.cancelMode());
    try std.testing.expectEqual(App.Mode.normal, app.mode);
    try std.testing.expectEqual(tui_style.default_theme.body, app.activePalette().body.fg.rgb);
    try std.testing.expect(app.theme_preview_original == null);
}

test "cancelMode frees a pending project-root bind" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .session_picker;
    app.nav.session_action = .locating_project;
    app.pending_resume = .{
        .session_id = try gpa.dupe(u8, "a" ** 32),
        .project_key = try gpa.dupe(u8, "pk-" ++ "b" ** 32),
        .origin_cwd = try gpa.dupe(u8, "/foreign/repo"),
        .origin_host_id = null,
    };
    try app.input_buffers.project_root_text.appendSlice(gpa, "C:/repo");

    try std.testing.expect(try app.cancelMode());
    try std.testing.expectEqual(App.Mode.session_picker, app.mode);
    try std.testing.expect(app.nav.session_action == .browsing);
    try std.testing.expect(app.pending_resume == null);
    try std.testing.expectEqual(@as(usize, 0), app.input_buffers.project_root_text.items.len);
}

test "submitMode on theme_picker with no matching filter reverts the preview" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .theme_picker;
    app.theme_preview_original = tui_style.default_theme;
    theme_lifecycle.previewTheme(&app, tui_style.dracula);
    try std.testing.expectEqual(tui_style.dracula.body, app.activePalette().body.fg.rgb);
    // A filter with no matches → selection (0) >= count (0), so nothing to apply.
    try app.inputs.palette.buf.insertSliceAtCursor("zzzz");
    app.pickers.theme.selection = 0;

    try std.testing.expect(try app.submitMode());
    try std.testing.expectEqual(App.Mode.normal, app.mode);
    // The preview is reverted (M2): a non-commit exit must restore the look.
    try std.testing.expectEqual(tui_style.default_theme.body, app.activePalette().body.fg.rgb);
    try std.testing.expect(app.theme_preview_original == null);
}

test "closeRuntimeBoundOverlays resets each runtime-bound mode with a notice" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Session picker: sub-state + summaries cleared.
    app.mode = .session_picker;
    app.nav.session_action = .deleting;
    try std.testing.expect(closeRuntimeBoundOverlays(&app, "w1"));
    try std.testing.expectEqual(App.Mode.normal, app.mode);
    try std.testing.expectEqual(@import("app_state.zig").NavState.SessionAction.browsing, app.nav.session_action);
    try std.testing.expect(transcriptNoticeContains(&app, "parked"));

    // Provider picker form: borrowed handle dropped, back to list stage.
    app.mode = .provider_picker;
    app.provider_state.picker.stage = .form;
    app.provider_state.picker.form_handle = .{ .builtin = .openai };
    try std.testing.expect(closeRuntimeBoundOverlays(&app, "w1"));
    try std.testing.expectEqual(App.Mode.normal, app.mode);
    try std.testing.expectEqual(@import("widgets/provider_picker.zig").Stage.list, app.provider_state.picker.stage);
    try std.testing.expect(app.provider_state.picker.form_handle == null);

    // Model picker / tree picker / save message: plain close.
    for ([_]App.Mode{ .model_picker, .tree_picker, .save_message }) |m| {
        app.mode = m;
        try std.testing.expect(closeRuntimeBoundOverlays(&app, "w1"));
        try std.testing.expectEqual(App.Mode.normal, app.mode);
    }
}

test "closeRuntimeBoundOverlays leaves runtime-free modes open" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    inline for (.{ App.Mode.help, App.Mode.settings, App.Mode.search, App.Mode.command, App.Mode.lanes }) |m| {
        app.mode = m;
        try std.testing.expect(!closeRuntimeBoundOverlays(&app, "w1"));
        try std.testing.expectEqual(m, app.mode);
    }
}
test "runtime-bound mode set is exhaustive and stable" {
    // Drives `App.isRuntimeBound` over every Mode value and pins the exact
    // classification. The helper is the single source of truth for
    // `closeRuntimeBoundOverlays`, so this test fails if a mode is silently
    // added to or removed from the runtime-bound set (e.g. a new
    // runtime-deref picker that isn't force-closed on park, or a
    // runtime-free mode that gets wrongly force-closed). Add the new mode
    // here when you change the set.
    inline for (std.enums.values(App.Mode)) |m| {
        const expected = switch (m) {
            .session_picker, .provider_picker, .model_picker, .tree_picker, .save_message => true,
            .normal, .command, .diff_viewer, .lanes, .help, .settings, .mcp, .plugins, .search, .theme_picker, .link_picker => false,
        };
        try std.testing.expectEqual(expected, App.isRuntimeBound(m));
    }
    // Set sizes: 5 runtime-bound, 11 runtime-free.
    var bound: u32 = 0;
    var free: u32 = 0;
    inline for (std.enums.values(App.Mode)) |m| {
        if (App.isRuntimeBound(m)) bound += 1 else free += 1;
    }
    try std.testing.expectEqual(@as(u32, 5), bound);
    try std.testing.expectEqual(@as(u32, 11), free);
}

test "modeTextInputSlot set is exhaustive and stable" {
    // Drives `modeTextInputSlot` over every Mode value at its default
    // sub-state and pins the exact classification, mirroring the
    // runtime-bound sweep: `pasteToFocusedInput` routes by this slot, so a
    // new mode (or a default-sub-state change) can't silently fall into the
    // wrong buffer. Add the new mode here when you change the map.
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    inline for (std.enums.values(App.Mode)) |m| {
        app.mode = m;
        const expected: TextInputSlot = switch (m) {
            .normal => .prompt,
            .command, .model_picker, .tree_picker, .search, .theme_picker, .save_message => .palette,
            // Default `.browsing` routes to the palette filter.
            .session_picker => .palette,
            // Default `.list` stage and non-editing defaults are inert.
            .provider_picker, .settings, .diff_viewer, .mcp => .none,
            .lanes, .help, .plugins, .link_picker => .none,
        };
        try std.testing.expectEqual(expected, modeTextInputSlot(&app));
    }

    // Sub-state pins: every sub-state the slot map branches on, including
    // the ones the defaults don't reach.
    app.mode = .session_picker;
    for ([_]@TypeOf(app.nav.session_action){ .browsing, .deleting, .blocked }) |action| {
        app.nav.session_action = action;
        try std.testing.expectEqual(TextInputSlot.palette, modeTextInputSlot(&app));
    }
    app.nav.session_action = .renaming;
    try std.testing.expectEqual(TextInputSlot.session_rename, modeTextInputSlot(&app));
    app.nav.session_action = .locating_project;
    try std.testing.expectEqual(TextInputSlot.session_project_root, modeTextInputSlot(&app));

    app.mode = .provider_picker;
    app.provider_state.picker.stage = .list;
    try std.testing.expectEqual(TextInputSlot.none, modeTextInputSlot(&app));
    app.provider_state.picker.stage = .form;
    try std.testing.expectEqual(TextInputSlot.provider_key, modeTextInputSlot(&app));

    app.mode = .settings;
    app.pickers.settings.edit_target = .system_prompt;
    try std.testing.expectEqual(TextInputSlot.settings_value, modeTextInputSlot(&app));
    app.pickers.settings.edit_target = .bash_classifier_url;
    try std.testing.expectEqual(TextInputSlot.settings_value, modeTextInputSlot(&app));
    app.pickers.settings.edit_target = .none;
    try std.testing.expectEqual(TextInputSlot.none, modeTextInputSlot(&app));

    app.mode = .diff_viewer;
    for ([_]diff_viewer_mod.Sub{ .browse, .file_search, .commenting }) |sub| {
        app.diff.sub = sub;
        const expected: TextInputSlot = switch (sub) {
            .browse => .none,
            .file_search => .palette,
            .commenting => .diff_comment,
        };
        try std.testing.expectEqual(expected, modeTextInputSlot(&app));
    }

    app.mode = .mcp;
    try std.testing.expectEqual(TextInputSlot.none, modeTextInputSlot(&app));
    app.pickers.mcp.adding = true;
    try std.testing.expectEqual(TextInputSlot.mcp_url, modeTextInputSlot(&app));

    app.mode = .plugins;
    try std.testing.expectEqual(TextInputSlot.none, modeTextInputSlot(&app));
    app.pickers.plugins.adding = true;
    try std.testing.expectEqual(TextInputSlot.plugin_store_url, modeTextInputSlot(&app));
}

test "closeRuntimeBoundOverlays closes exactly the runtime-bound set" {
    // Behavioral pin for the sweep (#292): the classification set above
    // stays honest only if `closeRuntimeBoundOverlays` ACTS on exactly that
    // set — closes (with the park notice) every runtime-bound mode and
    // leaves every runtime-free mode open.
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    for (std.enums.values(App.Mode)) |m| {
        app.mode = m;
        const closed = closeRuntimeBoundOverlays(&app, "lane-under-test");
        if (App.isRuntimeBound(m)) {
            try std.testing.expect(closed);
            try std.testing.expectEqual(App.Mode.normal, app.mode);
        } else {
            try std.testing.expect(!closed);
            try std.testing.expectEqual(m, app.mode);
        }
        app.mode = .normal;
    }
}

test "submitMode keeps the session picker open on InFlightTurn" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // One selectable summary + a delivery turn running on the focused lane
    // (started from the tick while the picker was open).
    try app.resume_summaries.append(gpa, .{
        .id = try gpa.dupe(u8, "sess-1"),
        .title = null,
        .cwd = try gpa.dupe(u8, "/tmp"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .leaf_entry_id = null,
        .model_provider = null,
        .model_id = null,
        .reasoning_effort = null,
    });
    // App.init leaves the primary lane idle in tests; make it live so the
    // submit-time idle-lane guard passes. The runtime is never dereferenced
    // on this path (switchToSession refuses on the active turn first).
    const runtime_mod = @import("../runtime.zig");
    var fake_runtime: runtime_mod.AgentRuntime = undefined;
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &fake_runtime, .owns = false } };
    app.thread.turn.state = .active;
    app.mode = .session_picker;
    app.nav.session_action = .browsing;

    try std.testing.expect(try app.submitMode());

    // The picker (and its data) must survive the refusal so Enter can retry
    // once the turn finishes; the notice names the cause.
    try std.testing.expectEqual(App.Mode.session_picker, app.mode);
    try std.testing.expect(app.nav.session_action == .browsing);
    try std.testing.expectEqual(@as(usize, 1), app.resume_summaries.items.len);
    try std.testing.expect(transcriptNoticeContains(&app, "being delivered"));
}

test "setMode performs the transition pairing and setModeKeepInput keeps the buffers" {
    // Contract pin for the #292 transition function: `setMode` flips and
    // clears BOTH input buffers (buffers belong to the mode being left);
    // `setModeKeepInput` is the content-surviving escape hatch used where the
    // buffer IS the content being typed across the flip (`syncModeWithInput`).
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.buf.insertSliceAtCursor("draft text");
    try app.inputs.palette.buf.insertSliceAtCursor("/stale filter");
    app.setMode(.help);
    try std.testing.expectEqual(App.Mode.help, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.realLength());
    try std.testing.expectEqual(@as(usize, 0), app.inputs.palette.buf.realLength());

    try app.inputs.input.buf.insertSliceAtCursor("kept");
    try app.inputs.palette.buf.insertSliceAtCursor("/also kept");
    app.setModeKeepInput(.command);
    try std.testing.expectEqual(App.Mode.command, app.mode);
    // Cursor sits at the end after the inserts, so firstHalf holds the text.
    try std.testing.expectEqualStrings("kept", app.inputs.input.buf.firstHalf());
    try std.testing.expectEqualStrings("/also kept", app.inputs.palette.buf.firstHalf());
}

test "setMode sweep clears the pairing for every mode transition" {
    // Drives `App.setMode` over every Mode value (mirrors the
    // closeRuntimeBoundOverlays sweep): the mode lands and both buffers end
    // cleared regardless of target — the pairing is unconditional, so a new
    // transition can't forget half of it.
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    for (std.enums.values(App.Mode)) |m| {
        try app.inputs.input.buf.insertSliceAtCursor("x");
        try app.inputs.palette.buf.insertSliceAtCursor("/y");
        app.setMode(m);
        try std.testing.expectEqual(m, app.mode);
        try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.realLength());
        try std.testing.expectEqual(@as(usize, 0), app.inputs.palette.buf.realLength());
    }
}

// ---------------------------------------------------------------------------
// #749: inline completion preview and Tab accept for the command menu
//

test "commandCompletionPreview shows the top candidate's remainder" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // "conn" prefix-matches the top candidate "Connect": Tab would append
    // the remainder.
    try std.testing.expectEqualStrings("ect", commandCompletionPreview(&app, "conn").?);

    // The full name typed: nothing left to append.
    try std.testing.expect(commandCompletionPreview(&app, "Connect") == null);

    // A fuzzy-only subsequence (no prefix match) replaces the query on
    // accept, which an after-cursor preview cannot show.
    try std.testing.expect(commandCompletionPreview(&app, "nne") == null);

    // No candidate at all.
    try std.testing.expect(commandCompletionPreview(&app, "zzz") == null);

    // The filter is case-insensitive like the drawn list's scorer.
    try std.testing.expectEqualStrings("ect", commandCompletionPreview(&app, "CONN").?);

    // A filter longer than any name resolves no remainder.
    try std.testing.expect(commandCompletionPreview(&app, "connect now") == null);
}

test "acceptCommandCompletion fills the palette with the name and keeps the menu open" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;
    try app.inputs.palette.insertSliceAtCursor("conn");
    app.nav.command_selection = 3; // a navigated selection the fill resets

    try std.testing.expect(try acceptCommandCompletion(&app));
    try std.testing.expectEqualStrings("Connect", app.inputs.palette.buf.firstHalf());
    try std.testing.expectEqual(App.Mode.command, app.mode);
    try std.testing.expectEqual(@as(u32, 0), app.nav.command_selection);

    // The completed name resolves to the same command Enter would have run:
    // execution stays Enter's job, so nothing else changed.
    const resolved = resolveCommand(&app, app.inputs.palette.buf.firstHalf());
    try std.testing.expectEqual(Command.connect, resolved.?);

    // A filter with no candidate leaves Tab alone.
    app.inputs.palette.clearRetainingCapacity();
    try app.inputs.palette.insertSliceAtCursor("zzz");
    try std.testing.expect(!try acceptCommandCompletion(&app));
    try std.testing.expectEqualStrings("zzz", app.inputs.palette.buf.firstHalf());
}
