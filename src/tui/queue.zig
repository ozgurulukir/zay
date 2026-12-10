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
    const prompt = if (app.inputs.paste_stash.entries.items.len > 0) blk: {
        defer app.gpa.free(raw_prompt);
        break :blk try app.inputs.paste_stash.expandAndClear(app.gpa, raw_prompt);
    } else raw_prompt;
    errdefer app.gpa.free(prompt);
    if (prompt.len == 0) {
        app.gpa.free(prompt);
        return false;
    }
    const seq = queue_ops.enqueueUser(app.thread.agent.?, prompt) catch |err| switch (err) {
        error.QueueFull => {
            app.gpa.free(prompt);
            try appendMessageQueueFullNotice(app);
            return false;
        },
        else => return err,
    };
    try app.thread.queued.append(app.gpa, .{ .text = prompt, .seq = seq });
    app.nav.queued_selection = app.thread.queued.items.len - 1;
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

test "M2: raw delivery keeps the UI mirror 1:1 with the agent queue" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(io, gpa, &agent);
    defer app.deinit();

    // A raw message enqueued on the agent queue, mirrored into the UI queue.
    const seq = try queue_ops.enqueueRaw(&agent, "lane finished");
    lane_inbox.mirrorRawEnqueue(&app, app.thread, "lane finished", seq);

    // Mirror and agent queue are the same length; the entry is marked raw.
    try std.testing.expectEqual(@as(usize, 1), app.thread.queued.items.len);
    try std.testing.expectEqual(@as(u32, 1), agent.message_queue.len());
    try std.testing.expect(app.thread.queued.items[0].raw);
    try std.testing.expectEqualStrings("lane finished", app.thread.queued.items[0].text);
}

test "M2: mirrorSteerEnqueue mirrors the steer entry with its seq" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(io, gpa, &agent);
    defer app.deinit();

    const seq = try queue_ops.enqueueSteer(&agent, "change course");
    lane_inbox.mirrorSteerEnqueue(&app, app.thread, "change course", seq);

    // The mirror row carries the steer flag (rendered as the steer affordance)
    // and the agent-side sequence id, and is not a raw entry.
    try std.testing.expectEqual(@as(usize, 1), app.thread.queued.items.len);
    try std.testing.expect(app.thread.queued.items[0].steer);
    try std.testing.expect(!app.thread.queued.items[0].raw);
    try std.testing.expectEqual(seq, app.thread.queued.items[0].seq);
    try std.testing.expectEqualStrings("change course", app.thread.queued.items[0].text);
}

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
