//! Thread — a lane: one unit of parallel work the developer can branch, run an
//! agent in, and merge back. It bundles the always-present UI projection
//! (transcript + turn state) with an `engine` that is attached lazily.
//!
//! The engine is a sum type so the expensive parts — an `AgentRuntime` owns a
//! client connection, a session writer, and a worker thread — exist only when a
//! lane is actually being run:
//!   - `idle`     a parked lane: its jj workspace identity, but no runtime
//!                attached. Cheap. Smartlog entries, headless rendering, and
//!                tests live here. Wake it to attach a runtime.
//!   - `live`     workspace + an owned `AgentRuntime` (tools rooted at the
//!                workspace path). The lane is in use.
//!   - `archived` squashed into a target and popped: only the merge record
//!                remains, so there is no workspace path to dangle and no
//!                runtime to accidentally drive.
//!
//! The transcript/turn UI lives outside the union because it's needed in every
//! state (you still render a parked or archived lane's history), and a turn is
//! cheap value state. `id` is optional: bound once the lane has a persisted
//! session; null for a fresh or headless UI.
//!
//! Scaffolding for now — the `App` still owns the single primary lane as inline
//! fields; a later stage moves those into one of these.

const std = @import("std");
const vaxis = @import("vaxis");

const agent_mod = @import("../agent.zig");
const vcs = @import("../vcs.zig");
const runtime = @import("../runtime.zig");
const session = @import("../session.zig");
const transcript_mod = @import("../transcript.zig");
const Turn = @import("turn.zig");
const turn_view_mod = @import("turn_view.zig");
const agent_worker = @import("agent_worker.zig");
const turn_cancel = @import("turn_cancel.zig");
const naming = @import("naming.zig");

pub const Thread = @This();

/// Identity: the conversation tree this lane talks to. Null until the lane has a
/// persisted session (fresh startup before the first turn, or a headless/test
/// UI). Branching the timeline forks a new session (a new `Thread`).
id: ?session.SessionId = null,
/// One-line label, lazily derived from the first user message. Owned.
title: ?[]u8 = null,
/// Names of skills activated on this lane, owned by the UI projection.
/// This inventory is deliberately separate from `transcript`: durable
/// `Agent.skill_context` metadata is model state, not a chat message.
skill_inventory: std.ArrayList([]u8) = .empty,
/// Rendered history — present in every engine state, even archived.
transcript: transcript_mod.Transcript = .{},
/// Lifecycle of the in-progress turn (idle / active / interrupting).
turn: Turn = .{},
/// Streaming positions + synthetic UI state for the current turn.
turn_view: turn_view_mod.TurnView = .{},
/// Index of the animated "waiting for background summary…" status row a manual
/// /compact appended to this lane's transcript. Removed when the compact
/// completes (or is aborted), so the row neither lingers nor re-animates with
/// a later turn's spinner. Null when no compact is in flight.
manual_compact_waiting_row: ?u32 = null,
/// Messages the user queued behind a running turn on this lane. Owned text.
queued: std.ArrayList(QueuedMessage) = .empty,
/// Prompt history submitted on this lane for Up/Down navigation.
prompt_history: std.ArrayList([]u8) = .empty,
prompt_history_index: ?usize = null,
/// Per-lane viewport state that outlives any single turn.
auto_scroll: bool = true,
/// Per-lane scroll/viewport state for rendering this lane's transcript in its
/// own pane, so split columns scroll independently.
transcript_list: vaxis.vxfw.ListView = .{ .children = .{ .slice = &.{} }, .draw_cursor = false, .wheel_scroll = 4 },
transcript_view_width: u16 = 80,
transcript_view_height: u16 = 1,
/// Per-lane turn execution: the worker's event queue + cancel flags (null until
/// the lane runs turns), the in-flight turn's future, and the raw prompt
/// awaiting handoff to the worker. Each lane runs its turn independently of the
/// others.
worker_context: ?agent_worker.Context = null,
turn_future: ?std.Io.Future(void) = null,
/// In-flight async interrupt teardown: owns the turn future (moved out of
/// `turn_future`) until the worker has fully unwound. Set by
/// `turn_lifecycle.beginTurnCancel`; joined and freed by `drainTurnCancels`
/// (or `deinitWorkersTop` at teardown), so it is always null in `deinit`.
cancel_job: ?*turn_cancel.TurnCancelJob = null,
permission_selection: agent_worker.ApprovalChoice = .approve,
permission_scroll: u32 = 0,
/// When true, the permission overlay shows the full command instead of the
/// scroll-windowed head (#750). Toggled with `e`.
permission_expanded: bool = false,
/// The turn-driving handle: enqueue user input, start turns, read messages.
/// Orthogonal to `engine` — in production it points into the live runtime's
/// agent, but it's a borrowed handle (never freed here), and it can be present
/// without a runtime (the test/headless path drives a free-standing agent).
/// Null until an agent is attached.
agent: ?*agent_mod.Agent = null,
engine: Engine = .{ .idle = .primary },
/// Recent parent-lane messages captured when this lane was forked with
/// `/parallel` (oldest first) — context for the branch-naming request fired
/// on the lane's first submit. Owned; consumed by the naming job.
parent_context: [][]u8 = &.{},
/// The async branch-naming request (the lane starts on a `zay/<hex>` branch
/// and is renamed in place when the model's name lands). The future needs
/// `io` to cancel, so the App (not `deinit` here) is responsible for it.
naming_future: ?std.Io.Future(naming.BranchOutcome) = null,
naming_done: std.atomic.Value(bool) = .init(false),
/// Set on a lane spawned by the model via `lane spawn`: the generation of
/// the `Thread` that spawned it. Completion delivery routes to the lane
/// whose `generation` matches; a spawner that is closed/abandoned first
/// makes `laneByGeneration` return null and the delivery is dropped (M7).
/// A generation counter (not a raw `*Agent` pointer) survives session
/// switches, where the spawner's agent is freed and allocator address
/// reuse could otherwise misroute a completion.
spawned_by_generation: ?u64 = null,
/// Snapshot review lifecycle attached to this worker lane while its isolated
/// reviewer session is active. The original session identity is restored on
/// completion; the reviewer session remains linked from the durable run row.
review_run: ?ReviewRun = null,
/// Monotonic identity for this lane, assigned from the App's
/// `lane_generation_counter` at every Thread creation site. Used to route
/// spawned-worker completions across session switches (see
/// `spawned_by_generation`).
generation: u64 = 0,
/// Set by `lane read`/`await`/successful `merge` (M2): the orchestrator has
/// consumed the worker's result, so completion delivery appends only a terse
/// notice — no raw enqueue, no answer turn.
acknowledged: bool = false,
/// Set once a finished worker's completion has been delivered (or dropped).
/// Guards the park+deliver pass so it runs exactly once per worker.
completion_delivered: bool = false,
/// Activity bookkeeping for the model-driven `lane` ops. UI-thread writes:
/// `resetTurnState` anchors the clock at submit (a fresh worker legitimately
/// sits silent while its first model request is in flight) and
/// `applyAgentEvent` advances it on every event the worker emits; the
/// `lane` ops read it to tell a busy worker from a stalled one. `stall_warned`
/// latches once `lane await` has already surfaced the current silent stretch,
/// so the blocking wait doesn't resolve a stall notice every tick. Monotonic
/// milliseconds (`Clock.now(.awake)`) so NTP/wall-clock jumps can't false-
/// trigger a stall.
last_activity_ms: i64 = 0,
turn_tool_calls: u32 = 0,
stall_warned: bool = false,
last_stall_warn_ms: i64 = 0,
/// Why the lane's last turn failed (the `turn_failed` notice text), or null
/// when the turn finished cleanly. Owned. Set by `applyAgentEvent`, read by
/// spawned-worker completion delivery so a failed worker is reported to its
/// spawner honestly (not as "final state: done"), and reset when a new turn
/// starts on the lane.
turn_failed: ?[]u8 = null,
/// A `bash_classifier_url` saved in Settings while this lane was mid-turn,
/// parked until the turn boundary (see `settings_lifecycle.syncClassifierUrls`).
/// The executor copies the agent's URL pointer per tool batch and reads it
/// per tool call, so the field must not be swapped or freed while a turn (or
/// a cancel teardown) is in flight — a busy lane parks the raw pending text
/// here instead; the next turn boundary (`spawnTurn`, reached directly or
/// through `convergeFinishedTurn` when a queue restart follows) applies it.
/// Same contract as the settings pending: "" = clear, null = nothing parked.
/// Owned.
pending_classifier_url: ?[]u8 = null,

/// A user message queued behind a running turn. `steer` injects it after the
/// next tool batch instead of waiting for the turn to go idle. `raw` marks a
/// machine-generated message (lane completion / background delivery) that the
/// mirror holds only to keep 1:1 parity with the agent queue — it is never
/// rendered as a user row (the delivery path already wrote its own notice).
/// Text is owned.
pub const QueuedMessage = struct {
    text: []const u8,
    steer: bool = false,
    raw: bool = false,
    /// The agent queue's stable sequence id for this entry, so a steer can
    /// target the exact entry even if the worker drained the queue in between
    /// (#658). 0 for manually-built test mirrors.
    seq: u64 = 0,
};

pub const ReviewRun = struct {
    id: [12]u8,
    base_oid: vcs.ObjectId,
    head_oid: vcs.ObjectId,
    source_session_id: ?session.SessionId,
};

/// A live lane: its git worktree identity plus the owned runtime driving it.
pub const Live = struct {
    lane: vcs.Lane,
    runtime: *runtime.AgentRuntime,
    /// Whether this lane owns `runtime` and frees it on deinit. False for a
    /// borrowed runtime — e.g. a test that attaches a stack-allocated stub it
    /// frees itself.
    owns: bool = true,
};

/// Whether — and how — this lane is attached to an execution engine. A lane is
/// either parked (`idle`, no runtime) or running (`live`). Closing a lane tears
/// it down and removes it from the list. A live lane can be *rested* (S11): a
/// finished worker's runtime is freed and the engine downgraded to `.idle` —
/// the lane stays in the grid, its transcript intact, so `read`/`await`/`merge`
/// keep working on it.
pub const Engine = union(enum) {
    idle: vcs.Lane,
    live: Live,
};

/// This lane's live runtime, or null when the lane is idle. The per-lane
/// truth for "which runtime drives this lane" — `App.liveRuntime()` is this
/// for the focused lane. Lane-targeted helpers take a `*Thread` and read
/// the runtime here instead of relying on the focused lane.
pub fn liveRuntime(self: *const Thread) ?*runtime.AgentRuntime {
    return switch (self.engine) {
        .live => |live| live.runtime,
        .idle => null,
    };
}

/// Replace the UI-owned skill inventory from an owned worker snapshot. The
/// snapshot is newline-separated because skill names cannot contain newlines.
pub fn syncSkillInventorySnapshot(self: *Thread, gpa: std.mem.Allocator, snapshot: []const u8) !void {
    var next: std.ArrayList([]u8) = .empty;
    errdefer {
        for (next.items) |name| gpa.free(name);
        next.deinit(gpa);
    }
    var lines = std.mem.splitScalar(u8, snapshot, '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        try next.append(gpa, try gpa.dupe(u8, name));
    }
    for (self.skill_inventory.items) |name| gpa.free(name);
    self.skill_inventory.deinit(gpa);
    self.skill_inventory = next;
}

/// Free everything this thread owns. For `.live`, that includes tearing down and
/// destroying the owned `AgentRuntime` — the lane is the runtime's owner.
pub fn deinit(self: *Thread, gpa: std.mem.Allocator) void {
    if (self.title) |title| gpa.free(title);
    if (self.turn_failed) |reason| gpa.free(reason);
    if (self.pending_classifier_url) |url| gpa.free(url);
    for (self.parent_context) |message| gpa.free(message);
    if (self.parent_context.len > 0) gpa.free(self.parent_context);
    for (self.skill_inventory.items) |name| gpa.free(name);
    self.skill_inventory.deinit(gpa);
    self.transcript.deinit(gpa);
    self.turn_view.deinit(gpa);
    for (self.queued.items) |*message| gpa.free(message.text);
    self.queued.deinit(gpa);
    for (self.prompt_history.items) |p| gpa.free(p);
    self.prompt_history.deinit(gpa);
    if (self.worker_context) |*worker| {
        // The prompt slot is freed through its own context so the bytes are
        // released by the same allocator that allocated them.
        worker.pending_prompt.freeStale(worker.gpa);
        worker.approval.deinit(worker.io, worker.gpa);
        worker.queue.deinit(worker.io, worker.gpa);
    }
    switch (self.engine) {
        .idle => |*lane| lane.deinit(gpa),
        .live => |*live| {
            // Free the runtime before the lane: a workspace runtime borrows the
            // lane's `path` as its `cwd`, so the owner must outlive the borrower.
            if (live.owns) {
                live.runtime.deinit();
                gpa.destroy(live.runtime);
            }
            live.lane.deinit(gpa);
        },
    }
    self.* = undefined;
}

/// Build a live lane `Thread` for `createParallelLane`: a worktree identity
/// (`branch`/`path`) plus the owned runtime driving it, carrying the
/// fork-time parent context. The moved fields (`branch`, `path`, `context`,
/// `runtime`) are adopted by the returned thread, so the caller keeps the
/// `errdefer`s that free/destroy them until this returns. Centralizes the
/// nested `.engine.live` literal so the lane-creation call site reads as
/// intent, not boilerplate.
pub fn initLive(
    id: session.SessionId,
    agent: *agent_mod.Agent,
    io: std.Io,
    runtime_gpa: std.mem.Allocator,
    context: [][]u8,
    branch: []u8,
    path: []u8,
    live_runtime: *runtime.AgentRuntime,
) Thread {
    return .{
        .id = id,
        .agent = agent,
        .worker_context = .{ .io = io, .gpa = runtime_gpa },
        .parent_context = context,
        .engine = .{ .live = .{
            .lane = .{ .working = .{ .branch = branch, .path = path } },
            .runtime = live_runtime,
            .owns = true,
        } },
    };
}

pub fn pushPromptHistory(self: *Thread, gpa: std.mem.Allocator, text: []const u8) !void {
    if (text.len == 0) return;
    if (self.prompt_history.items.len > 0) {
        const last = self.prompt_history.items[self.prompt_history.items.len - 1];
        if (std.mem.eql(u8, last, text)) {
            self.prompt_history_index = null;
            return;
        }
    }
    const dup = try gpa.dupe(u8, text);
    try self.prompt_history.append(gpa, dup);
    self.prompt_history_index = null;
}

pub const HistoryDirection = enum { up, down };

/// Reverse-i-search over the prompt history (issue #486): the most recent
/// entry containing `filter` at or before `prompt_history_index`. Reuses
/// `prompt_history_index` so Ctrl+Up/Down continue from the hit;
/// `pushPromptHistory` resets it. `filter` may be empty (any entry).
pub fn searchPromptHistoryBackward(self: *Thread, filter: []const u8) ?[]const u8 {
    if (self.prompt_history.items.len == 0) return null;
    var i: usize = self.prompt_history_index orelse self.prompt_history.items.len;
    while (i > 0) {
        i -= 1;
        const entry = self.prompt_history.items[i];
        if (filter.len == 0 or std.mem.indexOf(u8, entry, filter) != null) {
            self.prompt_history_index = i;
            return entry;
        }
    }
    return null;
}

pub fn navigatePromptHistory(self: *Thread, direction: HistoryDirection) ?[]const u8 {
    if (self.prompt_history.items.len == 0) return null;
    const len = self.prompt_history.items.len;
    switch (direction) {
        .up => {
            if (self.prompt_history_index) |idx| {
                if (idx > 0) self.prompt_history_index = idx - 1;
            } else {
                self.prompt_history_index = len - 1;
            }
        },
        .down => {
            if (self.prompt_history_index) |idx| {
                if (idx + 1 < len) {
                    self.prompt_history_index = idx + 1;
                } else {
                    self.prompt_history_index = null;
                    return "";
                }
            } else {
                return null;
            }
        },
    }
    if (self.prompt_history_index) |idx| {
        return self.prompt_history.items[idx];
    }
    return null;
}

test "idle thread frees its owned title, transcript, and queue" {
    const gpa = std.testing.allocator;
    var thread: Thread = .{ .title = try gpa.dupe(u8, "feature x") };
    try thread.queued.append(gpa, .{ .text = try gpa.dupe(u8, "queued prompt") });

    try std.testing.expectEqualStrings("feature x", thread.title.?);
    try std.testing.expectEqual(@as(usize, 1), thread.queued.items.len);

    thread.deinit(gpa);
}

test "lane frees its captured parent context" {
    const gpa = std.testing.allocator;
    const context = try gpa.alloc([]u8, 2);
    context[0] = try gpa.dupe(u8, "fix the login race");
    context[1] = try gpa.dupe(u8, "I found the mutex issue");
    var thread: Thread = .{ .parent_context = context };

    try std.testing.expectEqual(@as(usize, 2), thread.parent_context.len);
    try std.testing.expectEqualStrings("fix the login race", thread.parent_context[0]);

    thread.deinit(gpa);
}

test "idle working lane frees its worktree branch and path" {
    const gpa = std.testing.allocator;
    var thread: Thread = .{ .engine = .{ .idle = .{ .working = .{
        .branch = try gpa.dupe(u8, "zay/x"),
        .path = try gpa.dupe(u8, "/home/user/.config/zay/worktrees/x"),
    } } } };

    try std.testing.expectEqualStrings("zay/x", thread.engine.idle.working.branch);
    try std.testing.expectEqualStrings("/home/user/.config/zay/worktrees/x", thread.engine.idle.working.path);

    thread.deinit(gpa);
}

test "prompt history navigation cycles through saved prompts" {
    const gpa = std.testing.allocator;
    var thread: Thread = .{};
    defer thread.deinit(gpa);

    try thread.pushPromptHistory(gpa, "first prompt");
    try thread.pushPromptHistory(gpa, "second prompt");

    try std.testing.expectEqualStrings("second prompt", thread.navigatePromptHistory(.up).?);
    try std.testing.expectEqualStrings("first prompt", thread.navigatePromptHistory(.up).?);
    try std.testing.expectEqualStrings("second prompt", thread.navigatePromptHistory(.down).?);
    try std.testing.expectEqualStrings("", thread.navigatePromptHistory(.down).?);
}

test "searchPromptHistoryBackward filters by the current prompt text" {
    const gpa = std.testing.allocator;
    var thread: Thread = .{};
    defer thread.deinit(gpa);

    try thread.pushPromptHistory(gpa, "zig build test");
    try thread.pushPromptHistory(gpa, "git status");
    try thread.pushPromptHistory(gpa, "zig build test-plugin");

    // Empty filter recalls the most recent entry.
    try std.testing.expectEqual(@as(usize, 3), thread.prompt_history.items.len);
    try std.testing.expectEqualStrings("zig build test-plugin", thread.searchPromptHistoryBackward("").?);
    // Filtered repeats walk further back (reverse-i-search): the next older
    // entry containing the filter — "git status" is skipped as a non-match.
    try std.testing.expectEqualStrings("zig build test", thread.searchPromptHistoryBackward("zig").?);
    // Exhausted matches return null (the index stays on the last hit).
    try std.testing.expect(thread.searchPromptHistoryBackward("zig") == null);
    // A non-matching filter from a fresh position finds nothing.
    try std.testing.expect(thread.searchPromptHistoryBackward("nomatch") == null);
}
