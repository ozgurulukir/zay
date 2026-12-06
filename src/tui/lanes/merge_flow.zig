//! Merge flow subsystem for parallel lanes — extracted from `lane_lifecycle.zig`.
//!
//! Handles merge destination picking, workspace borrow checks, git merge execution,
//! conflict detection, and parked worktree merging.

const std = @import("std");
const tui = @import("../../tui.zig");
const lanes_util = @import("../lanes.zig");
const lanes_picker = @import("../widgets/lanes_picker.zig");
const vcs = @import("../../vcs.zig");
const command_router = @import("../command_router.zig");
const vaxis = @import("vaxis");
const worktree_job = @import("worktree_job.zig");
const branch_naming = @import("branch_naming.zig");
const lane_recovery = @import("recovery.zig");
const mode_lifecycle = @import("../mode_lifecycle.zig");
const lifecycle = @import("../lifecycle.zig");
const session_mod = @import("../../session.zig");

const App = tui.App;
const Thread = tui.Thread;
const max_threads = tui.max_threads;

pub fn activeIndex(app: *const App) u32 {
    std.debug.assert(app.threads.len() > 0);
    std.debug.assert(app.threads.len() <= max_threads);
    for (app.threads.slice(), 0..) |lane, index| {
        if (lane == app.thread) return @intCast(index);
    }
    return 0;
}

pub fn laneMergeDir(app: *App, lane: *Thread) ?[]const u8 {
    if (lanes_util.workingLaneOf(lane)) |w| return w.path;
    return app.repoRoot();
}

pub fn laneOpenAtPath(app: *App, path: []const u8) bool {
    for (app.threads.slice()) |lane| {
        if (lanes_util.workingLaneOf(lane)) |w| {
            if (lanes_util.pathsEqual(w.path, path)) return true;
        }
    }
    return false;
}

pub fn clearWorkspaceBorrowForPath(app: *App, path: []const u8) !void {
    std.debug.assert(app.threads.len() <= max_threads);
    std.debug.assert(path.len > 0);
    for (app.threads.slice()) |other| {
        const agent = other.agent orelse continue;
        const ws = agent.workspaceBorrow() orelse continue;
        if (!lanes_util.pathsEqual(ws, path)) continue;
        if (other.turn.isActive() or other.cancel_job != null) return error.InFlightTurn;
        agent.setWorkspace(null);
    }
}

/// Precondition check for `clearWorkspaceBorrowForPath` that changes nothing.
///
/// Split out so `mergeLane` can verify the borrow is releasable before it
/// performs an irreversible `vcs.merge`; the clear itself still re-checks
/// under the same rules (#791).
fn requireWorkspaceBorrowClearable(app: *App, path: []const u8) !void {
    std.debug.assert(app.threads.len() <= max_threads);
    std.debug.assert(path.len > 0);
    for (app.threads.slice()) |other| {
        const agent = other.agent orelse continue;
        const ws = agent.workspaceBorrow() orelse continue;
        if (!lanes_util.pathsEqual(ws, path)) continue;
        if (other.turn.isActive() or other.cancel_job != null) return error.InFlightTurn;
    }
}

pub fn clearWorkspaceBorrows(app: *App, lane: *Thread) !void {
    const path = if (lanes_util.workingLaneOf(lane)) |w| w.path else return;
    return clearWorkspaceBorrowForPath(app, path);
}

pub fn collectParkedLanes(app: *App, repo: []const u8) ![]vcs.WorktreeEntry {
    const all = try vcs.worktreeList(app.gpa, app.io, repo);
    defer vcs.freeWorktreeList(app.gpa, all);

    var out: std.ArrayList(vcs.WorktreeEntry) = .empty;
    errdefer {
        for (out.items) |*entry| entry.deinit(app.gpa);
        out.deinit(app.gpa);
    }
    for (all) |entry| {
        if (!std.mem.startsWith(u8, entry.branch, "zay/")) continue;
        if (laneOpenAtPath(app, entry.path)) continue;
        const path_dup = try app.gpa.dupe(u8, entry.path);
        errdefer app.gpa.free(path_dup);
        const branch_dup = try app.gpa.dupe(u8, entry.branch);
        errdefer app.gpa.free(branch_dup);
        try out.append(app.gpa, .{ .path = path_dup, .branch = branch_dup });
    }
    return out.toOwnedSlice(app.gpa);
}

pub fn reloadParkedLanes(app: *App) !void {
    const repo = app.repoRoot() orelse return;
    if (app.parked_lanes.len > 0) {
        vcs.freeWorktreeList(app.gpa, app.parked_lanes);
        app.parked_lanes = &.{};
    }
    app.parked_lanes = try collectParkedLanes(app, repo);
    if (app.nav.lanes_selection >= app.parked_lanes.len) {
        app.nav.lanes_selection = if (app.parked_lanes.len == 0) 0 else @intCast(app.parked_lanes.len - 1);
    }
}

pub fn clearLanesState(app: *App) void {
    if (app.parked_lanes.len > 0) {
        vcs.freeWorktreeList(app.gpa, app.parked_lanes);
        app.parked_lanes = &.{};
    }
    if (app.merge_dest_indices.len > 0) {
        app.gpa.free(app.merge_dest_indices);
        app.merge_dest_indices = &.{};
    }
    app.nav.lanes_selection = 0;
}

pub fn laneEntryCount(app: *const App) u32 {
    return switch (app.nav.lanes_purpose) {
        // Parked worktrees first, then open-but-idle working lanes (the
        // `o` open action's targets) — must match buildLaneEntries' walk.
        .manage => @intCast(app.parked_lanes.len + lane_recovery.countOpenIdleLanes(app)),
        .merge_dest => @intCast(app.merge_dest_indices.len),
    };
}

pub fn buildLaneEntries(app: *App, arena: std.mem.Allocator) ![]lanes_picker.Entry {
    switch (app.nav.lanes_purpose) {
        .manage => {
            // Parked worktrees first, then open-but-idle working lanes —
            // crash-restored lanes and rested workers the user can re-open
            // with `o`. Same walk as laneEntryCount/countOpenIdleLanes.
            const out = try arena.alloc(lanes_picker.Entry, app.parked_lanes.len + lane_recovery.countOpenIdleLanes(app));
            for (app.parked_lanes, 0..) |entry, i| {
                out[i] = .{ .title = entry.branch, .subtitle = entry.path };
            }
            var i: usize = app.parked_lanes.len;
            for (app.threads.slice(), 0..) |lane, ti| {
                if (ti == 0) continue; // driver
                if (lane.engine != .idle) continue;
                const w = lanes_util.workingLaneOf(lane) orelse continue;
                out[i] = .{ .title = lane.title orelse w.branch, .subtitle = w.path };
                i += 1;
            }
            return out;
        },
        .merge_dest => {
            const out = try arena.alloc(lanes_picker.Entry, app.merge_dest_indices.len);
            for (app.merge_dest_indices, 0..) |ti, i| {
                const lane = app.threads.slice()[ti];
                out[i] = .{
                    .title = lane.title orelse (if (ti == 0) "primary" else "lane"),
                    .subtitle = if (lanes_util.workingLaneOf(lane)) |w| w.branch else "(primary working copy)",
                };
            }
            return out;
        },
    }
}

pub fn handleLanesKey(app: *App, key: vaxis.Key) !bool {
    return command_router.Lanes.handle(app, key);
}

pub fn laneIdOf(lane: *Thread) ?[]const u8 {
    const working = lanes_util.workingLaneOf(lane) orelse return null;
    return lanes_util.lastPathSegment(working.path);
}

pub fn discardUndeliveredCompletion(app: *App, lane: *Thread) void {
    if (lane.spawned_by_generation == null) return;
    if (lane.completion_delivered) return;
    const finished = (lane.engine == .idle) or
        (lane.engine == .live and lane.turn.state == .idle and
            lane.transcript.messages.items.len > 0);
    if (!finished) return;
    const spawner = app.laneByGeneration(lane.spawned_by_generation.?) orelse {
        lane.completion_delivered = true;
        return;
    };
    const id = laneIdOf(lane) orelse {
        lane.completion_delivered = true;
        return;
    };
    const title = lane.title orelse id;
    const note = std.fmt.allocPrint(app.gpa, "Lane {s} ({s}) was closed before its completion was delivered — result discarded.", .{ title, id }) catch {
        lane.completion_delivered = true;
        return;
    };
    defer app.gpa.free(note);
    _ = spawner.transcript.append(app.gpa, .notice, "lane", note) catch {};
    lane.completion_delivered = true;
}

/// Best-effort fail any pending `review_runs` row when a lane is removed
/// before review delivery completes so the DB row does not stay `running`.
pub fn failPendingReviewRun(app: *App, lane: *Thread, reason: []const u8) void {
    const review = lane.review_run orelse return;
    const home = (app.templateRuntime() orelse {
        lane.review_run = null;
        return;
    }).home_dir;
    if (app.localLaneConnection(home)) |conn| {
        session_mod.review_runs.fail(
            conn,
            review.id[0..],
            reason,
            std.Io.Clock.now(.real, app.io).toMilliseconds(),
        ) catch {};
    } else |_| {}
    lane.review_run = null;
}

pub fn abandonLane(app: *App, index: u32) !void {
    std.debug.assert(index > 0);
    std.debug.assert(index < app.threads.len());
    std.debug.assert(app.threads.len() <= max_threads);
    const lane = app.threads.slice()[index];
    if (lane.turn.isActive() or lane.cancel_job != null) return error.InFlightTurn;
    var branch: ?[]u8 = null;
    var dir: ?[]u8 = null;
    if (lanes_util.workingLaneOf(lane)) |w| {
        branch = try app.gpa.dupe(u8, w.branch);
        dir = try app.gpa.dupe(u8, w.path);
    }
    defer if (branch) |b| app.gpa.free(b);
    defer if (dir) |d| app.gpa.free(d);

    branch_naming.cancelLaneNaming(app, lane);
    failPendingReviewRun(app, lane, "lane removed before delivery");
    discardUndeliveredCompletion(app, lane);
    // The driver may delete/merge the lane the user is currently viewing —
    // the lane workspace boundary makes that legal — so the focused-lane
    // pointer must never dangle here. Re-point it to the surviving neighbor
    // BEFORE the removal (the same re-point closeActiveLane performs);
    // `index > 0` is asserted above.
    const focused = lane == app.thread;
    if (focused) app.thread = app.threads.slice()[index - 1];
    if (app.git_label_thread == lane) app.git_label_thread = null;
    // A focused lane that still owns a runtime loses it to this teardown:
    // open runtime-bound overlays would deref a null liveRuntime() on submit
    // (the FocusHandler crash class parkFinishedWorker guards). Close them
    // and pin vxfw focus to the root before the runtime dies. The re-point
    // above already moved `app.thread`, so the helper's notice lands on the
    // surviving lane's transcript instead of the lane about to be freed.
    var refocus_input = false;
    if (focused and lane.engine == .live) {
        refocus_input = mode_lifecycle.closeRuntimeBoundOverlays(app, laneIdOf(lane) orelse "this lane");
        if (refocus_input) lifecycle.pinFocusToRoot(app);
    }
    _ = app.threads.orderedRemove(index);
    lane.deinit(app.gpa);
    app.gpa.destroy(lane);
    // Keep the dual-mode worker focus inside the shrunken range. The read
    // sites clamp defensively too (layout.computeSplitLayout,
    // drawRoot), so this is semantics, not crash prevention.
    app.focused_worker_index = @max(@min(app.focused_worker_index, app.threads.len() - 1), 1);
    if (refocus_input) lifecycle.focusPrimaryInput(app);

    if (app.repoRoot()) |repo| {
        worktree_job.cleanupLaneWorktreeAndBranch(app, repo, dir, branch);
    }
}

pub fn reportLaneError(app: *App, err: anyerror) !void {
    app.setMode(.normal);
    clearLanesState(app);
    var buf: [256]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "Lane operation failed: {s}", .{lanes_util.laneErrorText(err)}) catch blk: {
        break :blk try std.fmt.allocPrint(app.gpa, "Lane operation failed: {s}", .{lanes_util.laneErrorText(err)});
    };
    defer if (message.ptr != &buf) app.gpa.free(message);
    _ = try app.thread.transcript.append(app.gpa, .agent, "agent", message);
}

pub fn mergeLane(app: *App, source: lanes_util.MergeSource, dest: *Thread) !void {
    std.debug.assert(app.threads.len() <= max_threads);
    if (dest.turn.isActive() or dest.cancel_job != null) return error.InFlightTurn;
    if (source.active_index) |si| {
        const src_lane = app.threads.slice()[si];
        if (src_lane.turn.isActive() or src_lane.cancel_job != null) return error.InFlightTurn;
    }
    const dest_dir = laneMergeDir(app, dest) orelse return error.NoActiveRuntime;

    if (try vcs.workingTreeDirty(app.gpa, app.io, source.path)) {
        return error.DirtySourceLane;
    }
    // A dirty (or unverifiable) destination is misread by `vcs.merge` as a
    // content conflict, and its unconditional `git merge --abort` can discard
    // the user's pre-merge uncommitted changes. Refuse before merging — the
    // same gate the model-facing `mergeLaneOp` applies.
    switch (lanes_util.workingTreeState(app.gpa, app.io, dest_dir)) {
        .clean => {},
        .dirty => return error.DirtyDestinationLane,
        .unverifiable => return error.DestinationUnverifiable,
    }

    // The borrow can only be released while the borrowing thread is idle, so
    // check that precondition BEFORE merging: checking it afterwards returned
    // `InFlightTurn` for a merge that had already landed, leaving the caller
    // with a completed merge reported as a failure (#791).
    try requireWorkspaceBorrowClearable(app, source.path);

    switch (try vcs.merge(app.gpa, app.io, dest_dir, source.branch)) {
        .conflict => return error.MergeConflict,
        .ok => {},
    }

    // Release the source lane's workspace borrow only after the merge
    // succeeded. Clearing it before the dirty checks/merge left it cleared on
    // any early return, so later tool batches silently ran at the repo root
    // while the UI still showed the lane (#767).
    try clearWorkspaceBorrowForPath(app, source.path);

    app.thread = dest;
    if (source.active_index) |si| {
        try abandonLane(app, @intCast(si));
    } else if (app.repoRoot()) |repo| {
        worktree_job.cleanupLaneWorktreeAndBranch(app, repo, source.path, source.branch);
    }

    if (app.threads.len() < 2) app.split_mode = .tab;
    app.clearBlockNav();
}

pub fn createMergePicker(app: *App) !void {
    std.debug.assert(app.threads.len() >= 2);
    std.debug.assert(app.threads.len() <= max_threads);
    if (app.thread.turn.isActive()) return error.InFlightTurn;
    const src_index = activeIndex(app);
    if (src_index == 0) return error.CannotMergePrimaryLane;
    const src = lanes_util.workingLaneOf(app.thread) orelse return error.CannotMergePrimaryLane;
    if (app.threads.len() < 2) return error.NoMergeDestination;

    const source: lanes_util.MergeSource = .{ .branch = src.branch, .path = src.path, .active_index = src_index };

    if (app.threads.len() == 2) {
        const dest = app.threads.slice()[if (src_index == 0) 1 else 0];
        defer {
            app.clearPaletteInput();
            clearLanesState(app);
        }
        try mergeLane(app, source, dest);
        app.setMode(.normal);
        return;
    }

    var dests: std.ArrayList(usize) = .empty;
    errdefer dests.deinit(app.gpa);
    for (app.threads.slice(), 0..) |_, i| {
        if (i != src_index) try dests.append(app.gpa, i);
    }
    clearLanesState(app);
    app.merge_dest_indices = try dests.toOwnedSlice(app.gpa);
    app.merge_source_index = src_index;
    app.nav.lanes_purpose = .merge_dest;
    app.nav.lanes_selection = 0;
    app.setMode(.lanes);
}

pub fn confirmMergeDest(app: *App) !void {
    defer {
        app.clearPaletteInput();
        clearLanesState(app);
    }
    if (app.merge_dest_indices.len == 0 or app.nav.lanes_selection >= app.merge_dest_indices.len) {
        app.setMode(.normal);
        return;
    }
    const dest = app.threads.slice()[app.merge_dest_indices[app.nav.lanes_selection]];
    const src = lanes_util.workingLaneOf(app.threads.slice()[app.merge_source_index]) orelse {
        app.setMode(.normal);
        return;
    };
    const source: lanes_util.MergeSource = .{ .branch = src.branch, .path = src.path, .active_index = app.merge_source_index };
    mergeLane(app, source, dest) catch |err| {
        try reportLaneError(app, err);
        return;
    };
    app.setMode(.normal);
}

pub fn openLanesPicker(app: *App) !void {
    const repo = app.repoRoot() orelse return error.NoActiveRuntime;
    clearLanesState(app);
    app.parked_lanes = try collectParkedLanes(app, repo);
    app.nav.lanes_purpose = .manage;
    app.nav.lanes_selection = 0;
    app.setMode(.lanes);
}

pub fn mergeSelectedParked(app: *App) !void {
    if (app.nav.lanes_selection >= app.parked_lanes.len) return;
    const entry = app.parked_lanes[app.nav.lanes_selection];
    const source: lanes_util.MergeSource = .{ .branch = entry.branch, .path = entry.path, .active_index = null };
    try mergeLane(app, source, app.thread);
    try reloadParkedLanes(app);
}

pub fn deleteSelectedParked(app: *App) !void {
    if (app.nav.lanes_selection >= app.parked_lanes.len) return;
    const entry = app.parked_lanes[app.nav.lanes_selection];
    try clearWorkspaceBorrowForPath(app, entry.path);
    if (app.repoRoot()) |repo| {
        worktree_job.cleanupLaneWorktreeAndBranch(app, repo, entry.path, entry.branch);
    }
    try reloadParkedLanes(app);
}

test "activeIndex reports the focused lane's position" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../../agent.zig");
    const test_helpers = @import("../test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A fresh app carries its primary lane; each fixture lane is appended
    // after it and focused, so its index equals the list length before it.
    const base = app.threads.len();
    try test_helpers.addIdleFocusedLane(gpa, &app, "mf-a");
    try std.testing.expectEqual(base, @as(usize, activeIndex(&app)));
    // The second fixture lane is focused, so its index is one further.
    try test_helpers.addIdleFocusedLane(gpa, &app, "mf-b");
    try std.testing.expectEqual(base + 1, @as(usize, activeIndex(&app)));
}

test "laneIdOf returns the worktree path's last segment" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../../agent.zig");
    const test_helpers = @import("../test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "lane-abc123");
    const id = laneIdOf(app.thread).?;
    try std.testing.expectEqualStrings("lane-abc123", id);
}

test "laneMergeDir prefers the lane worktree path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../../agent.zig");
    const test_helpers = @import("../test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "mf-dir");
    // A working lane merges from its own worktree, not the repo root.
    try std.testing.expectEqualStrings("/tmp/zay-lanes/mf-dir", laneMergeDir(&app, app.thread).?);
}

test "laneOpenAtPath matches open worktrees exactly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../../agent.zig");
    const test_helpers = @import("../test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "mf-open");
    try std.testing.expect(laneOpenAtPath(&app, "/tmp/zay-lanes/mf-open"));
    try std.testing.expect(!laneOpenAtPath(&app, "/tmp/zay-lanes/other"));
    try std.testing.expect(!laneOpenAtPath(&app, "/tmp/zay-lanes/mf-open/extra"));
}

test "discardUndeliveredCompletion is a no-op for a primary lane" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../../agent.zig");
    const test_helpers = @import("../test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A primary lane has no spawner generation: the discard path must
    // return without touching engine state.
    try test_helpers.addIdleFocusedLane(gpa, &app, "mf-primary");
    discardUndeliveredCompletion(&app, app.thread);
    try std.testing.expect(app.thread.engine == .idle);
    try std.testing.expect(!app.thread.completion_delivered);
}
