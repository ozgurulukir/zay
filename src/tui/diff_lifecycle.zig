//! Diff lifecycle: async diff refresh pipeline and diff-count display.
//! Free functions taking `*App` — extracted from `tui.zig` (Phase 2 of
//! `_pm/Projects/tui-domain-extract`).

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui = @import("../tui.zig");
const bash_mod = @import("../tools/bash_exec.zig");
const diff_utils = @import("diff_utils.zig");
const diff_viewer = @import("diff_viewer.zig");
const app_state = @import("app_state.zig");
const lifecycle = @import("lifecycle.zig");

const App = tui.App;

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

pub const DiffCounts = app_state.DiffCounts;

const DiffRefreshJob = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []u8,

    fn deinit(self: *DiffRefreshJob) void {
        self.gpa.free(self.cwd);
        self.* = undefined;
    }
};

pub const DiffRefreshOutcome = union(enum) {
    ready: []u8,
    failed,

    pub fn deinit(self: *DiffRefreshOutcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ready => |raw| gpa.free(raw),
            .failed => {},
        }
        self.* = undefined;
    }
};

const diffCountCommand =
    \\if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    \\  git diff --numstat HEAD -- 2>/dev/null
    \\  git ls-files --others --exclude-standard -z 2>/dev/null | while IFS= read -r -d '' file; do
    \\    lines=$(wc -l < "$file" 2>/dev/null | tr -d ' ')
    \\    if [ -n "$lines" ]; then printf '%s\t0\t%s\n' "$lines" "$file"; fi
    \\  done
    \\fi
;

fn runDiffRefresh(job: *DiffRefreshJob, cancel_requested: *const std.atomic.Value(bool)) DiffRefreshOutcome {
    const gpa = job.gpa;
    defer {
        job.deinit();
        gpa.destroy(job);
    }

    var result = bash_mod.runWithOptions(gpa, job.io, .{
        .cwd = job.cwd,
        .command = diff_viewer.diff_command,
        .timeout = bash_mod.timeoutFromSeconds(5),
        .cancel_requested = cancel_requested,
    }) catch return .failed;
    defer result.deinit(gpa);

    const raw = gpa.dupe(u8, result.stdout) catch return .failed;
    return .{ .ready = raw };
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

pub fn refreshDiffCounts(app: *App) !bool {
    const cwd = if (app.liveRuntime()) |runtime| runtime.cwd else ".";
    var result = try bash_mod.runWithOptions(app.gpa, app.io, .{
        .cwd = cwd,
        .command = diffCountCommand,
        .timeout = bash_mod.timeoutFromSeconds(1),
    });
    defer result.deinit(app.gpa);
    if (result.code != 0) return false;

    return installDiffCounts(app, diff_utils.parseDiffCounts(result.stdout));
}

fn installDiffCounts(app: *App, next: DiffCounts) bool {
    if (next.additions == app.metrics.diff_counts.additions) {
        if (next.deletions == app.metrics.diff_counts.deletions) return false;
    }
    app.metrics.diff_counts = next;
    return true;
}

pub fn scheduleDiffRefresh(app: *App) !void {
    // The cache a failed refresh must restore (null on a cold load).
    const prior_cache: ?[]u8 = switch (app.metrics.diff) {
        .ready => |r| r.cache,
        .refreshing => |r| r.cache,
        else => null,
    };
    switch (app.metrics.diff) {
        .loading, .refreshing => return, // already in flight
        .ready => |r| {
            // Already cached — transition to refreshing, keeping the old cache.
            app.metrics.diff = .{ .refreshing = .{
                .job = .{},
                .cache = r.cache,
            } };
        },
        .idle => {
            const cwd_source = if (app.liveRuntime()) |runtime| runtime.cwd else ".";
            const cwd = try app.gpa.dupe(u8, cwd_source);
            errdefer app.gpa.free(cwd);

            const job = try app.gpa.create(DiffRefreshJob);
            errdefer app.gpa.destroy(job);
            job.* = .{
                .gpa = app.gpa,
                .io = app.io,
                .cwd = cwd,
            };
            app.metrics.diff = .{ .loading = .{ .job = .{} } };
            // The errdefer chain frees cwd + job exactly once and disarms
            // the union on spawn failure.
            errdefer app.metrics.diff = .idle;
            try app.metrics.diff.loading.job.spawnCancelable(app.io, job, runDiffRefresh);
            return;
        },
    }

    // refreshing path — fire off the new worker. On spawn failure the
    // errdefer chain frees cwd + job exactly once and restores the prior
    // cache state.
    const cwd_source = if (app.liveRuntime()) |runtime| runtime.cwd else ".";
    const cwd = try app.gpa.dupe(u8, cwd_source);
    errdefer app.gpa.free(cwd);

    const job = try app.gpa.create(DiffRefreshJob);
    errdefer app.gpa.destroy(job);
    job.* = .{
        .gpa = app.gpa,
        .io = app.io,
        .cwd = cwd,
    };
    app.metrics.diff = .{ .refreshing = .{ .job = .{}, .cache = prior_cache.? } };
    errdefer app.metrics.diff = if (prior_cache) |cache|
        .{ .ready = .{ .cache = cache } }
    else
        .idle;
    try app.metrics.diff.refreshing.job.spawnCancelable(app.io, job, runDiffRefresh);
}

pub fn cancelDiffRefresh(app: *App) void {
    switch (app.metrics.diff) {
        .loading => |*l| {
            var outcome = l.job.cancel(app.io);
            outcome.deinit(app.gpa);
            app.metrics.diff = .idle;
        },
        .refreshing => |*r| {
            var outcome = r.job.cancel(app.io);
            outcome.deinit(app.gpa);
            // Keep the old cache — promote back to ready.
            app.metrics.diff = .{ .ready = .{ .cache = r.cache } };
        },
        else => {},
    }
}

pub fn drainDiffRefresh(app: *App) !bool {
    // Only loading/refreshing states can drain.
    switch (app.metrics.diff) {
        .loading => |*l| if (!l.job.isDone()) return false,
        .refreshing => |*r| if (!r.job.isDone()) return false,
        else => return false,
    }

    var outcome = switch (app.metrics.diff) {
        .loading => |*l| l.job.adopt(app.io),
        .refreshing => |*r| r.job.adopt(app.io),
        else => unreachable,
    };
    defer outcome.deinit(app.gpa);

    // Capture whether this was a cold load before the state transition below
    // erases it. A cold `/diff` has no cache/parsed state yet, so the viewer is
    // waiting to be populated; a refresh already has a populated viewer (#763).
    const was_cold_load = app.metrics.diff == .loading;
    const viewer_waiting = was_cold_load and app.getMode() == .diff_viewer;

    var visible_change = false;
    switch (outcome) {
        .ready => |raw| {
            // Free any previous cache, then store the new one in .ready.
            switch (app.metrics.diff) {
                .loading => app.metrics.diff = .{ .ready = .{ .cache = raw } },
                .refreshing => |r| {
                    app.gpa.free(r.cache);
                    app.metrics.diff = .{ .ready = .{ .cache = raw } };
                },
                else => app.metrics.diff = .{ .ready = .{ .cache = raw } },
            }
            outcome = .failed;
            if (installDiffCounts(app, diff_utils.countDiff(app.metrics.diff_cache().?))) visible_change = true;
            // Diff viewer was waiting for the cache to populate.
            if (viewer_waiting) {
                try populateDiffFromCache(app);
                visible_change = true;
            }
        },
        .failed => {
            // Drop the loading state; keep the old cache if refreshing.
            switch (app.metrics.diff) {
                .loading => app.metrics.diff = .idle,
                .refreshing => |r| app.metrics.diff = .{ .ready = .{ .cache = r.cache } },
                else => {},
            }
            if (viewer_waiting) {
                app.setMode(.normal);
                // Tick drains carry no EventContext, so the wrapper-level
                // syncFocus is unavailable: land on the primary input via the
                // app-level helper instead (same destination as closeDiff's
                // mode-aware router; the parked diff-viewer focus would
                // otherwise leave typed input dead — #313 class).
                lifecycle.focusPrimaryInput(app);
                _ = try app.thread.transcript.append(app.gpa, .agent, "agent", "Couldn't load diff.");
                visible_change = true;
            }
        },
    }
    return visible_change;
}

/// Build the viewer's state from the cached diff (parse only — no git).
fn populateDiffFromCache(app: *App) !void {
    const raw = app.metrics.diff_cache() orelse return;
    var state = try diff_viewer.fromRaw(app.gpa, raw);
    if (state.isEmpty()) {
        state.deinit(app.gpa);
        app.setMode(.normal);
        // Same tick-path focus duty as the failure arm above: no EventContext
        // here, so land on the primary input directly (#313 class).
        lifecycle.focusPrimaryInput(app);
        _ = try app.thread.transcript.append(app.gpa, .agent, "agent", "No changes to review.");
        return;
    }
    app.diff.deinit(app.gpa);
    app.diff = state;
}

// ---------------------------------------------------------------------------
// Viewer navigation (moved from provider_model.zig)
// ---------------------------------------------------------------------------

pub fn openTimelineSelector(app: *App) !void {
    if (app.thread.turn.isActive()) return error.InFlightTurn;
    app.setMode(.tree_picker);
    try app.reloadTreeNodes();
}

/// Enter the full-screen diff viewer. Warm path: parse the cached diff
/// instantly. Cold path: navigate immediately and show "Loading diff…" while
/// a background refresh fetches it (never blocks on git).
pub fn openDiffViewer(app: *App) !void {
    if (app.liveRuntime() == null) return error.NoWorkingDirectory;
    enterDiffMode(app);

    if (app.metrics.diff_cache()) |raw| {
        var state = try diff_viewer.fromRaw(app.gpa, raw);
        if (state.isEmpty()) {
            state.deinit(app.gpa);
            app.setMode(.normal);
            _ = try app.thread.transcript.append(app.gpa, .agent, "agent", "No changes to review.");
            return;
        }
        app.diff.deinit(app.gpa);
        app.diff = state;
        return;
    }

    // Cold start: show the loading state and kick (or ride) a refresh.
    app.diff.deinit(app.gpa);
    app.diff = .{};
    if (!app.metrics.diff_loading()) try scheduleDiffRefresh(app);
}

pub fn enterDiffMode(app: *App) void {
    app.setMode(.diff_viewer);
    app.inputs.comment.clearRetainingCapacity();
}

pub fn reportDiffError(app: *App, err: anyerror) !void {
    const message = try std.fmt.allocPrint(app.gpa, "Couldn't open diff: {s}", .{@errorName(err)});
    defer app.gpa.free(message);
    _ = try app.thread.transcript.append(app.gpa, .agent, "agent", message);
    app.setMode(.normal);
}

/// Leave the diff viewer. When `send` is set, composed review comments (if
/// any) are stuffed into the main input so the caller can run them through
/// the normal submit path; an Esc-style exit discards them. Returns true when
/// there is text queued to submit.
pub fn closeDiffViewer(app: *App, send: bool) !bool {
    const composed = if (send) try app.diff.composeMessage(app.gpa) else null;
    app.diff.deinit(app.gpa);
    app.setMode(.normal);
    app.inputs.comment.clearRetainingCapacity();
    if (composed) |message| {
        defer app.gpa.free(message);
        try app.inputs.input.insertSliceAtCursor(message);
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Diff-key routing (#293 — relocated verbatim from lifecycle.zig)
// ---------------------------------------------------------------------------

const RootWidget = tui.RootWidget;

/// The focus target for the diff viewer's current sub-state. The single
/// source for the `.diff_viewer` arm of `lifecycle.syncFocus` — both this
/// module's key handlers and the lifecycle-wide focus router resolve the
/// same mapping here.
pub fn diffFocusTarget(root: *RootWidget) vxfw.Widget {
    return switch (root.app.diff.sub) {
        .commenting => root.app.inputs.comment.widget(),
        .file_search => root.app.inputs.palette.widget(),
        .browse => root.widget(),
    };
}

/// In-mode focus: identical to `lifecycle.syncFocus` whenever `app.mode` is
/// still `.diff_viewer` (every caller here is a diff-viewer key handler).
/// `closeDiff` must NOT use this — the viewer is torn down by then, so the
/// mode-aware router is the correct target.
fn syncDiffFocus(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    try ctx.requestFocus(diffFocusTarget(root));
}

/// Dispatch key events to the per-sub-mode diff viewer handlers.
pub fn handleDiffViewerEvent(root: *RootWidget, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
    switch (root.app.diff.sub) {
        .browse => try handleDiffBrowseKey(root, ctx, key),
        .file_search => try handleDiffSearchKey(root, ctx, key),
        .commenting => try handleDiffCommentKey(root, ctx, key),
    }
}

/// Route keys while the user is browsing the `/diff` viewer body. Returns
/// without consuming when a key targets the search popup or the comment editor
/// (their own routers handle those).
pub fn handleDiffBrowseKey(root: *RootWidget, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
    const app = root.app;
    std.debug.assert(app.mode == .diff_viewer);
    // Esc / Ctrl+C exit cleanly (comments discarded); Ctrl+S exits and sends.
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
        try closeDiff(root, ctx, false);
        return;
    }
    if (key.matches('s', .{ .ctrl = true })) {
        try closeDiff(root, ctx, true);
        return;
    }
    // Nothing to navigate or comment on while the diff is still loading (or
    // genuinely empty) — swallow everything except the exit keys above.
    if (app.diff.lines.items.len == 0) {
        ctx.consumeEvent();
        return;
    }
    if (key.matches('w', .{ .ctrl = true })) {
        // Edit the comment on the exact selected range if one exists, else new.
        const prefill = app.diff.beginComment();
        app.inputs.comment.clearRetainingCapacity();
        if (prefill.len > 0) try app.inputs.comment.insertSliceAtCursor(prefill);
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches('e', .{ .ctrl = true })) {
        if (app.diff.editActiveComment()) |prefill| {
            app.inputs.comment.clearRetainingCapacity();
            if (prefill.len > 0) try app.inputs.comment.insertSliceAtCursor(prefill);
            try syncDiffFocus(root, ctx);
            ctx.consumeAndRedraw();
            return;
        }
        ctx.consumeEvent();
        return;
    }
    if (key.matches('d', .{ .ctrl = true })) {
        if (app.diff.deleteActiveComment(app.gpa)) ctx.consumeAndRedraw() else ctx.consumeEvent();
        return;
    }
    if (key.matches('p', .{ .ctrl = true })) {
        app.diff.sub = .file_search;
        app.diff.search_sel = 0;
        app.clearPaletteInput();
        try app.diff.filterFiles(app.gpa, "");
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    // File jumps via Ctrl+↑/↓ (Ctrl+Shift+arrows aren't reported reliably).
    if (key.matches(vaxis.Key.up, .{ .ctrl = true })) {
        app.diff.jumpFile(-1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.down, .{ .ctrl = true })) {
        app.diff.jumpFile(1);
        ctx.consumeAndRedraw();
        return;
    }
    // Hunk-level jumps: `[` / `]` walk the `@@` markers within and across files.
    if (key.matches('[', .{})) {
        app.diff.jumpHunk(-1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(']', .{})) {
        app.diff.jumpHunk(1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches('w', .{})) {
        app.diff.toggleWrap();
        ctx.consumeAndRedraw();
        return;
    }
    // `v` cycles the body layout: auto → unified → side_by_side → auto (#744).
    if (key.matches('v', .{})) {
        app.diff.view = app.diff.view.next();
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches('h', .{}) or key.matches(vaxis.Key.left, .{})) {
        app.diff.scrollLeft(8);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches('l', .{}) or key.matches(vaxis.Key.right, .{})) {
        app.diff.scrollRight(8);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.up, .{ .shift = true })) {
        app.diff.extendSelection(-1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.down, .{ .shift = true })) {
        app.diff.extendSelection(1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.up, .{})) {
        app.diff.moveCursor(-1);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        app.diff.moveCursor(1);
        ctx.consumeAndRedraw();
        return;
    }
    const page: i32 = @intCast(@max(@as(u16, 1), app.frame_geometry.diff_viewport_rows));
    if (key.matches(vaxis.Key.page_up, .{})) {
        app.diff.moveCursor(-page);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        app.diff.moveCursor(page);
        ctx.consumeAndRedraw();
        return;
    }
    // Swallow anything else so stray keys don't leak to a focused widget.
    ctx.consumeEvent();
}

/// Close the `/diff` viewer, optionally saving any pending comments.
/// When saved comments exist, begins a turn so the agent sees them.
pub fn closeDiff(root: *RootWidget, ctx: *vxfw.EventContext, send: bool) !void {
    const has_comments = try closeDiffViewer(root.app, send);
    // The viewer is torn down here (mode is `.normal`, `app.diff` deinit'd),
    // so the in-mode `syncDiffFocus` would resolve a dead sub-state and pin
    // focus on the root widget — typed input would stay dead until some
    // other key re-synced focus (review of #313). The mode-aware router
    // lands on the primary input, exactly like the pre-relocation code.
    try lifecycle.syncFocus(root, ctx);
    if (has_comments) {
        _ = try root.app.beginSubmit();
        try lifecycle.ensureTick(root, ctx);
    }
    ctx.consumeAndRedraw();
}

/// Route keys while the `/diff` file-search popup is open. Esc/Enter exit
/// the search (Enter jumps to the selected file); ↑↓ scroll the match list.
/// Typed text / backspace bubble to the focused palette input.
pub fn handleDiffSearchKey(root: *RootWidget, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
    const app = root.app;
    if (key.matches(vaxis.Key.escape, .{})) {
        app.diff.sub = .browse;
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.enter, .{})) {
        const matches = app.diff.search_matches.items;
        if (matches.len > 0) app.diff.jumpToFile(matches[@min(app.diff.search_sel, matches.len - 1)]);
        app.diff.sub = .browse;
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.up, .{})) {
        app.diff.search_sel = tui.previousIndex(app.diff.search_sel, @intCast(app.diff.search_matches.items.len));
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        app.diff.search_sel = tui.nextIndex(app.diff.search_sel, @intCast(app.diff.search_matches.items.len));
        ctx.consumeAndRedraw();
        return;
    }
    // Typed text / backspace bubbles to the focused palette input; its
    // onChange (paletteInputChanged) refilters the match list.
}

/// Route keys while the `/diff` comment editor is focused. Esc discards the
/// draft and returns to browse mode; Ctrl+S / Enter saves the comment.
pub fn handleDiffCommentKey(root: *RootWidget, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
    const app = root.app;
    if (key.matches(vaxis.Key.escape, .{})) {
        app.diff.sub = .browse;
        app.diff.sel_anchor = null;
        app.inputs.comment.clearRetainingCapacity();
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    if (key.matches('s', .{ .ctrl = true }) or key.matches(vaxis.Key.enter, .{})) {
        const draft = try app.peekCommentInput();
        defer app.gpa.free(draft);
        _ = try app.diff.saveComment(app.gpa, draft);
        app.inputs.comment.clearRetainingCapacity();
        try syncDiffFocus(root, ctx);
        ctx.consumeAndRedraw();
        return;
    }
    // Typed text / backspace handled by the focused comment input.
}

test "installDiffCounts installs changed counts and reports no-op repeats" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // First install differs from the zero default → reported as changed.
    try std.testing.expect(installDiffCounts(&app, .{ .additions = 12, .deletions = 3 }));
    try std.testing.expectEqual(@as(u32, 12), app.metrics.diff_counts.additions);
    try std.testing.expectEqual(@as(u32, 3), app.metrics.diff_counts.deletions);
    // The same counts install as a no-op.
    try std.testing.expect(!installDiffCounts(&app, .{ .additions = 12, .deletions = 3 }));
    // Only one half changing still reports a change.
    try std.testing.expect(installDiffCounts(&app, .{ .additions = 12, .deletions = 4 }));
}

test "handleDiffBrowseKey cycles the view with v; the comment editor ignores it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    enterDiffMode(&app);
    // The browse router swallows everything except exit keys while the diff is
    // empty, so give it one row before exercising the toggle.
    try app.diff.lines.append(gpa, .{ .kind = .context, .text = "x" });

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };
    const v_key: vaxis.Key = .{ .codepoint = 'v' };

    // auto → unified → side_by_side → auto, each press consuming + redrawing.
    try handleDiffBrowseKey(&root, &ctx, v_key);
    try std.testing.expectEqual(diff_viewer.DiffView.unified, app.diff.view);
    try std.testing.expect(ctx.consume_event);

    try handleDiffBrowseKey(&root, &ctx, v_key);
    try std.testing.expectEqual(diff_viewer.DiffView.side_by_side, app.diff.view);

    try handleDiffBrowseKey(&root, &ctx, v_key);
    try std.testing.expectEqual(diff_viewer.DiffView.auto, app.diff.view);

    // While the comment editor is active its router owns the keys: `v` types
    // into the draft instead of cycling the view.
    _ = app.diff.beginComment();
    try handleDiffViewerEvent(&root, &ctx, v_key);
    try std.testing.expectEqual(diff_viewer.DiffView.auto, app.diff.view);
}

test "runDiffRefresh reports .failed when the working directory is missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    // The directory does not exist, so process spawn itself fails before any
    // git runs — the catch maps every launch failure to .failed, and the
    // drain path keeps the prior cache in that case rather than crashing
    // the pipeline.
    const dir_path = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "missing" });
    defer gpa.free(dir_path);

    const job = try gpa.create(DiffRefreshJob);
    job.* = .{ .gpa = gpa, .io = io, .cwd = try gpa.dupe(u8, dir_path) };
    // runDiffRefresh takes ownership: it deinits and destroys the job itself.
    // The testing allocator's leak check proves the handoff is complete.
    const cancel_requested: std.atomic.Value(bool) = .init(false);
    var outcome = runDiffRefresh(job, &cancel_requested);
    defer outcome.deinit(gpa);

    try std.testing.expect(outcome == .failed);
}

test "runDiffRefresh outside a git repository reports an empty ready diff" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    // A real non-repository directory: runDiffRefresh does not inspect the
    // exit code, so a non-zero git exit (an empty repo's `git diff HEAD` is
    // fatal: unknown revision) arrives as .ready with whatever stdout came
    // back — empty here. That is the empty-diff path the viewer renders as
    // "No changes to review."
    const dir_path = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "emptyrepo" });
    defer gpa.free(dir_path);
    try std.Io.Dir.createDirPath(.cwd(), io, dir_path);

    // An initialized-but-commitless repo keeps the fixture hermetic: an
    // uninitialized directory under .zig-cache/tmp would still resolve
    // rev-parse up to the enclosing zay repo.
    var init_result = try bash_mod.runWithOptions(gpa, io, .{
        .cwd = dir_path,
        .command = "git init",
        .timeout = bash_mod.timeoutFromSeconds(10),
    });
    defer init_result.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), init_result.code);

    const job = try gpa.create(DiffRefreshJob);
    job.* = .{ .gpa = gpa, .io = io, .cwd = try gpa.dupe(u8, dir_path) };
    const cancel_requested: std.atomic.Value(bool) = .init(false);
    var outcome = runDiffRefresh(job, &cancel_requested);
    defer outcome.deinit(gpa);

    const raw = switch (outcome) {
        .ready => |payload| payload,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("", raw);
}

/// Stand-in for `runDiffRefresh` that returns a canned payload instead of
/// shelling out to git. Only the fetch is replaced: the Job protocol, the
/// `was_cold_load` capture, the `viewer_waiting` gate, and the
/// `populateDiffFromCache` call still run exactly as in production.
const FakeDiffJob = struct {
    gpa: std.mem.Allocator,
    payload: []const u8,
    /// Drive the fetch-failure arm without relying on a real git failure.
    fail: bool = false,

    fn run(self: FakeDiffJob, _: *const std.atomic.Value(bool)) DiffRefreshOutcome {
        if (self.fail) return .failed;
        return .{ .ready = self.gpa.dupe(u8, self.payload) catch return .failed };
    }
};

/// Arm a cold load on `app.metrics.diff` and block the UI thread until the
/// worker marks it done, so the test starts from the exact post-fetch state
/// `drainDiffRefresh` consumes.
fn awaitColdDiffLoad(app: *App, payload: []const u8) !void {
    app.metrics.diff = .{ .loading = .{ .job = .{} } };
    const ctx: FakeDiffJob = .{ .gpa = app.gpa, .payload = payload };
    try app.metrics.diff.loading.job.spawnCancelable(app.io, ctx, FakeDiffJob.run);

    var spins: usize = 0;
    while (!app.metrics.diff.loading.job.isDone()) {
        spins += 1;
        if (spins > 5_000) return error.TestTimeout;
        app.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

/// Arm a warm refresh on `app.metrics.diff` — the `.refreshing` state
/// `scheduleDiffRefresh` installs when a cache already exists — and block
/// until the worker is done. `cache` is the prior cache slice the drain must
/// keep (failure arm) or free (ready arm); the job protocol adopts it, so the
/// caller passes ownership exactly as `scheduleDiffRefresh` would.
fn awaitWarmDiffRefresh(app: *App, cache: []u8, payload: []const u8, fail: bool) !void {
    app.metrics.diff = .{ .refreshing = .{ .job = .{}, .cache = cache } };
    const ctx: FakeDiffJob = .{ .gpa = app.gpa, .payload = payload, .fail = fail };
    try app.metrics.diff.refreshing.job.spawnCancelable(app.io, ctx, FakeDiffJob.run);

    var spins: usize = 0;
    while (!app.metrics.diff.refreshing.job.isDone()) {
        spins += 1;
        if (spins > 5_000) return error.TestTimeout;
        app.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

const cold_load_diff =
    \\diff --git a/cold.zig b/cold.zig
    \\--- a/cold.zig
    \\+++ b/cold.zig
    \\@@ -1,1 +1,2 @@
    \\ const a = 1;
    \\+const b = 2;
;

test "a cold diff load drains into the open viewer and populates app.diff" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // The cold `/diff` entry state: viewer mode, no parsed rows, fetch armed.
    enterDiffMode(&app);
    app.diff.deinit(gpa);
    app.diff = .{};
    try awaitColdDiffLoad(&app, cold_load_diff);
    try std.testing.expect(app.metrics.diff == .loading);

    try std.testing.expect(try drainDiffRefresh(&app));

    // The fetch installed its cache and the viewer was populated from it:
    // rows exist and the mode stayed on the viewer (#763 regression).
    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expect(!app.diff.isEmpty());
    try std.testing.expectEqualStrings(cold_load_diff, app.diff.raw);
    try std.testing.expectEqualStrings("cold.zig", app.diff.files.items[0].path);
    try std.testing.expectEqual(App.Mode.diff_viewer, app.getMode());
    // The same fetch feeds the status-bar counts.
    try std.testing.expectEqual(@as(u32, 1), app.metrics.diff_counts.additions);
    try std.testing.expectEqual(@as(u32, 0), app.metrics.diff_counts.deletions);
}

test "a cold diff load with an empty cache exits the viewer with the notice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    enterDiffMode(&app);
    app.diff.deinit(gpa);
    app.diff = .{};
    try awaitColdDiffLoad(&app, "");

    try std.testing.expect(try drainDiffRefresh(&app));

    // Nothing to review: the viewer backs out to `.normal` (rather than
    // stranding an empty full-screen view) and says so in the transcript.
    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expect(app.diff.isEmpty());
    try std.testing.expect(app.isNormalMode());
    try std.testing.expect(app.thread.transcript.containsText("No changes to review."));
}

test "a cold diff load does not populate a viewer that is not open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A refresh can finish while the user is elsewhere (`/diff` then Esc).
    // The cache must install, but no rows may appear behind the user's back.
    try std.testing.expect(app.getMode() == .normal);
    try awaitColdDiffLoad(&app, cold_load_diff);

    try std.testing.expect(try drainDiffRefresh(&app));

    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expect(app.diff.isEmpty());
    try std.testing.expect(app.isNormalMode());
}

test "a failed cold load backs out of the viewer with the notice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    enterDiffMode(&app);
    app.diff.deinit(gpa);
    app.diff = .{};
    try awaitColdDiffLoadFail(&app);

    try std.testing.expect(try drainDiffRefresh(&app));

    // The viewer cannot be populated: back out to .normal (focus re-landed
    // on the primary input, same contract as the empty-cache exit), say so
    // in the transcript, and drop the fetch state entirely.
    try std.testing.expect(app.metrics.diff == .idle);
    try std.testing.expect(app.isNormalMode());
    try std.testing.expect(app.thread.transcript.containsText("Couldn't load diff."));
}

/// Arm a cold load whose fetch fails, and block until the worker is done.
/// The failure is synthesized in the fixture (`fail = true`) so the test
/// exercises `drainDiffRefresh`'s `.failed` arm deterministically instead of
/// depending on a real git failure.
fn awaitColdDiffLoadFail(app: *App) !void {
    app.metrics.diff = .{ .loading = .{ .job = .{} } };
    const ctx: FakeDiffJob = .{ .gpa = app.gpa, .payload = "", .fail = true };
    try app.metrics.diff.loading.job.spawnCancelable(app.io, ctx, FakeDiffJob.run);

    var spins: usize = 0;
    while (!app.metrics.diff.loading.job.isDone()) {
        spins += 1;
        if (spins > 5_000) return error.TestTimeout;
        app.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

test "a warm refresh that lands keeps the populated viewer and swaps the cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // First fill the viewer the cold way, so the refresh below really is
    // warm: viewer open, rows populated, cache installed.
    enterDiffMode(&app);
    app.diff.deinit(gpa);
    app.diff = .{};
    try awaitColdDiffLoad(&app, cold_load_diff);
    try std.testing.expect(try drainDiffRefresh(&app));
    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expectEqualStrings("cold.zig", app.diff.files.items[0].path);

    // A refresh lands while the viewer is open (`scheduleDiffRefresh` from a
    // `.ready` state keeps the old cache in the union). The new payload has
    // different counts so the drain's counts install is observable.
    const old_cache = app.metrics.diff.ready.cache;
    try awaitWarmDiffRefresh(&app, old_cache, warm_load_diff, false);

    try std.testing.expect(try drainDiffRefresh(&app));

    // The cache swapped to the fresh fetch, but the populated viewer was NOT
    // re-derived from it: the drain only populates a viewer that was waiting
    // on a cold load (#763), so the user keeps reading the rows they opened.
    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expectEqualStrings(warm_load_diff, app.metrics.diff.ready.cache);
    try std.testing.expectEqualStrings("cold.zig", app.diff.files.items[0].path);
    try std.testing.expectEqual(App.Mode.diff_viewer, app.getMode());
    // The fresh fetch feeds the status-bar counts (2 additions vs 1).
    try std.testing.expectEqual(@as(u32, 2), app.metrics.diff_counts.additions);
}

test "a failed warm refresh keeps the old cache and the viewer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    enterDiffMode(&app);
    app.diff.deinit(gpa);
    app.diff = .{};
    try awaitColdDiffLoad(&app, cold_load_diff);
    try std.testing.expect(try drainDiffRefresh(&app));

    const old_cache = app.metrics.diff.ready.cache;
    try awaitWarmDiffRefresh(&app, old_cache, "", true);

    // No visible change: the failure arm installs no counts and appends no
    // notice when the viewer was already populated.
    try std.testing.expect(!try drainDiffRefresh(&app));

    // The pre-refresh cache survives the failure and is promoted back to
    // `.ready`, so the next open still renders what the user last had.
    try std.testing.expect(app.metrics.diff == .ready);
    try std.testing.expectEqualStrings(cold_load_diff, app.metrics.diff.ready.cache);
    try std.testing.expectEqual(App.Mode.diff_viewer, app.getMode());
    try std.testing.expect(!app.thread.transcript.containsText("Couldn't load diff."));
}

const warm_load_diff =
    \\diff --git a/warm.zig b/warm.zig
    \\--- a/warm.zig
    \\+++ b/warm.zig
    \\@@ -1,1 +1,3 @@
    \\ const a = 1;
    \\+const b = 2;
    \\+const c = 3;
;
