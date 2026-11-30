//! Lane merge-source helpers — extracted from `tui.zig` (R7.4 of tui-split).
//!
//! Types and helpers for the parallel-lane merge workflow: identifying
//! the worktree backing a lane (`workingLaneOf`), and formatting merge
//! errors for the model-status bar (`laneErrorText`). The pure path
//! helpers (`pathsEqual`, `lastPathSegment`) live in the root leaf
//! `src/paths.zig` and are re-exported here for in-TUI callers — the
//! execution layer imports the leaf directly and must never reach them
//! through this file (it would pull the whole App into the executor's
//! dependency closure).

const std = @import("std");
const vcs = @import("../vcs.zig");
const paths = @import("../paths.zig");

const Thread = @import("../tui.zig").Thread;

pub const pathsEqual = paths.pathsEqual;
pub const lastPathSegment = paths.lastPathSegment;

/// A lane being merged away. `branch`/`path` identify its `zay/<id>` worktree;
/// `active_index` is its `threads` slot when it's an open lane (torn down via
/// `abandonLane` after a successful merge), or null for a parked worktree
/// (removed directly). Strings are borrowed for the duration of the merge.
pub const MergeSource = struct {
    branch: []const u8,
    path: []const u8,
    active_index: ?usize,
};

/// The `zay/<id>` worktree of `lane` if it's a working lane, else null (the
/// primary lane carries no dedicated branch/worktree).
pub fn workingLaneOf(lane: *Thread) ?vcs.Lane.Working {
    const lane_ref: *const vcs.Lane = switch (lane.engine) {
        .live => |*live| &live.lane,
        .idle => |*l| l,
    };
    return switch (lane_ref.*) {
        .working => |w| w,
        .primary => null,
    };
}

/// Idle-lane refusal notice shared by `beginSubmit` (turn_lifecycle) and
/// `refuseOnIdleLane` (mode_lifecycle). The exact bytes are pinned by the
/// test below — transcript output depends on them.
pub const idle_lane_notice_template = "Lane {s} is idle — no agent is attached. From the driver, `lane enter {s}` to work here, or `lane spawn` to start a worker in it.\n";
/// Fallback for callers whose formatting buffer the id does not fit.
pub const idle_lane_notice_fallback = "This lane is idle — no agent is attached. From the driver, use `lane enter` or `lane spawn`.\n";

/// Display id for an idle-lane notice: the focused lane's worktree name, or
/// `"this lane"` when the focused lane is the primary (no dedicated worktree).
pub fn idleLaneId(lane: *Thread) []const u8 {
    if (workingLaneOf(lane)) |working| return lastPathSegment(working.path);
    return "this lane";
}

const App = @import("../tui.zig").App;

/// THE idle-lane refusal gate: append the pinned notice to the focused
/// lane's transcript. Stack-buffer formatting — a refusal must never itself
/// fail (a former allocPrint version silently refused without a notice on
/// OOM), so fall back to the static literal when the id does not fit.
/// The exact bytes are pinned by the test below.
pub fn appendIdleLaneNotice(app: *App) void {
    const id = idleLaneId(app.thread);
    var buffer: [192]u8 = undefined;
    const notice = std.fmt.bufPrint(
        &buffer,
        idle_lane_notice_template,
        .{ id, id },
    ) catch idle_lane_notice_fallback;
    _ = app.thread.transcript.append(app.gpa, .notice, "lane", notice) catch {};
}

/// Resolve the focused lane's live runtime through the single refusal gate.
/// Returns the runtime when the lane is live; appends the idle notice and
/// returns null otherwise. All idle refusals go through this — callers must
/// not re-derive liveness.
pub fn requireLiveRuntime(app: *App) ?*@import("../runtime.zig").AgentRuntime {
    return app.liveRuntime() orelse {
        appendIdleLaneNotice(app);
        return null;
    };
}

test "idle-lane notice template bytes are pinned" {
    var buffer: [256]u8 = undefined;
    const notice = try std.fmt.bufPrint(
        &buffer,
        idle_lane_notice_template,
        .{ "alpha", "alpha" },
    );
    try std.testing.expectEqualStrings(
        "Lane alpha is idle — no agent is attached. From the driver, `lane enter alpha` to work here, or `lane spawn` to start a worker in it.\n",
        notice,
    );
}

/// Cleanliness of a working tree as a merge precondition. `unverifiable` is
/// deliberately distinct from `clean`: a failed `git status` must never
/// authorize a destructive merge.
pub const DirtyState = enum { clean, dirty, unverifiable };

/// Classify `dir` for the merge destination/source gate. A `git status` failure
/// is `unverifiable`, never `clean`.
pub fn workingTreeState(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) DirtyState {
    const dirty = vcs.workingTreeDirty(gpa, io, dir) catch return .unverifiable;
    return if (dirty) .dirty else .clean;
}

/// Friendly text for the lane-operation errors surfaced by `reportLaneError`.
pub fn laneErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.InFlightTurn => "a turn is still running — wait for it to finish",
        error.MergeConflict => "merge conflict — the lanes changed the same lines (rolled back, nothing lost)",
        error.CannotMergePrimaryLane => "can't merge the primary lane; switch to a working lane first",
        error.CannotClosePrimaryLane => "can't close the primary lane",
        error.NoMergeDestination => "no other lane to merge into",
        error.DirtySourceLane => "the lane has uncommitted changes — commit them first (via the model or `/save`), then merge",
        error.DirtyDestinationLane => "the destination lane has uncommitted changes — commit or stash them first, then merge",
        error.DestinationUnverifiable => "cannot verify the destination lane is clean — `git status` failed; commit or stash your changes and confirm git works, then retry",
        error.TooManyLanes => "too many lanes (max 4 total: driver + 3)",
        else => @errorName(err),
    };
}
