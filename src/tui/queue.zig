//! Queue management: enqueue, flush, and navigate queued user messages.
//! Free functions taking `*App` — extracted from `tui.zig`.

const std = @import("std");

const tui = @import("../tui.zig");
const queue_ops = @import("../agent/queue_ops.zig");
const lane_inbox = @import("lane_inbox.zig");

const App = tui.App;
const Thread = tui.Thread;

fn appendMessageQueueFullNotice(app: *App) !void {
    _ = try app.thread.transcript.append(app.gpa, .notice, "notice", "MessageQueueFull");
}

pub fn enqueueSubmit(app: *App) !bool {
    const raw_prompt = try app.inputs.input.buf.dupe();
    // Expand without clearing: a full queue leaves the draft (and its paste
    // stash) intact for a retry, so the placeholder must not become literal
    // text (#858.3). The stash is cleared only after the enqueue commits.
    const prompt = if (app.inputs.paste_stash.entries.items.len > 0) blk: {
        defer app.gpa.free(raw_prompt);
        break :blk try app.inputs.paste_stash.expand(app.gpa, raw_prompt);
    } else raw_prompt;
    errdefer app.gpa.free(prompt);
    if (prompt.len == 0) {
        app.gpa.free(prompt);
        return false;
    }
    const seq = queue_ops.enqueueUser(app.thread.agent.?, prompt) catch |err| switch (err) {
        error.QueueFull => {
            // Notify first: if the append fails, the `errdefer` above frees `prompt` (#862).
            try appendMessageQueueFullNotice(app);
            app.gpa.free(prompt);
            return false;
        },
        else => return err,
    };
    try app.thread.queued.append(app.gpa, .{ .text = prompt, .seq = seq });
    app.nav.queued_selection = app.thread.queued.items.len - 1;
    app.inputs.paste_stash.clear(app.gpa);
    app.clearInput();
    return false;
}

pub fn selectPrevQueued(app: *App) void {
    if (app.thread.queued.items.len == 0) return;
    if (app.nav.queued_selection > 0) app.nav.queued_selection -= 1;
}

pub fn selectNextQueued(app: *App) void {
    const len = app.thread.queued.items.len;
    if (len == 0) return;
    if (app.nav.queued_selection + 1 < len) app.nav.queued_selection += 1;
}

pub fn steerSelectedQueued(app: *App) void {
    const items = app.thread.queued.items;
    if (items.len == 0) return;
    const index = @min(app.nav.queued_selection, items.len - 1);
    items[index].steer = true;
    // Target by the stable sequence id, not the mirror index: the worker may
    // have drained the queue between the mirror update and this call (#658).
    queue_ops.setQueuedSteerSeq(app.thread.agent.?, items[index].seq);
}

// ── Tests ──

const agent_mod = @import("../agent.zig");
const agent_queue = @import("../agent/queue.zig");

// The raw/steer mirror tests for `lane_inbox` live with that module
// (`src/tui/lane_inbox.zig`, wired in via `src/root.zig`); the
// index-alignment test below stays here because it exercises
// `steerSelectedQueued`, which still lives in this file.

test "M2: steer marks the selected entry despite interleaved raw messages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(io, gpa, &agent);
    defer app.deinit();

    // Mirror [user, raw, user] — the raw entry is a machine-generated message
    // interleaved between two user messages.
    const seq_first = try queue_ops.enqueueUser(&agent, "first");
    try app.thread.queued.append(gpa, .{ .text = try gpa.dupe(u8, "first"), .seq = seq_first });
    const seq_raw = try queue_ops.enqueueRaw(&agent, "lane finished");
    lane_inbox.mirrorRawEnqueue(&app, app.thread, "lane finished", seq_raw);
    const seq_third = try queue_ops.enqueueUser(&agent, "third");
    try app.thread.queued.append(gpa, .{ .text = try gpa.dupe(u8, "third"), .seq = seq_third });

    // Steer the third entry (mirror index 2) — the agent queue's third entry
    // must be flagged, not the raw one at index 1.
    app.nav.queued_selection = 2;
    steerSelectedQueued(&app);
    try std.testing.expectEqual(@as(u32, 3), agent.message_queue.len());
    try std.testing.expect(!agent.message_queue.at(&agent.message_queue_storage, 0).?.steer);
    try std.testing.expect(!agent.message_queue.at(&agent.message_queue_storage, 1).?.steer);
    try std.testing.expect(agent.message_queue.at(&agent.message_queue_storage, 2).?.steer);
}

test "QueueFull notice append failure frees the prompt exactly once (#862)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(io, gpa, &agent);
    defer app.deinit();

    // Fill the agent queue so the next enqueue takes the QueueFull branch.
    for (0..@as(usize, agent_queue.capacity)) |_| _ = try queue_ops.enqueueUser(&agent, "queued");
    const draft = "hello";
    try app.inputs.input.insertSliceAtCursor(draft);

    // Fail the notice append's first allocation. Before the fix the branch
    // freed `prompt` before that fallible call, so the armed `errdefer` freed
    // it a second time (two deallocations of the same slice).
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    app.gpa = failing.allocator();
    const result = enqueueSubmit(&app);
    app.gpa = gpa;
    try std.testing.expectError(error.OutOfMemory, result);
    // `fail_index = 0`: the notice append's FIRST allocation failed and no
    // earlier allocation succeeded through the failing allocator.
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);

    // The prompt was freed once (via the errdefer), and the draft survives a
    // failed submit so the user can retry.
    try std.testing.expectEqual(@as(usize, 1), failing.deallocations);
    const remaining = try app.peekInput();
    defer gpa.free(remaining);
    try std.testing.expectEqualStrings(draft, remaining);
}
