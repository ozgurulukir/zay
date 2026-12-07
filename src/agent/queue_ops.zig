//! Agent-bound queue operations: enqueue, drain, steer and clear paths over the
//! `message_queue` fields Agent owns. The data structure lives in
//! `agent/queue.zig` (`QueuedUserMessage` + `MessageQueue`); this module holds
//! the operations.
//!
//! Ownership: imports agent.zig only for the `Agent` type — the queue fields
//! stay on the owner struct, and the one dependency out of the seam
//! (`drainQueuedUserMessage` → `addUser`/`addUserPrompt`, the message-append +
//! skill-prefixing concern that remains on Agent) is a type-level call, the
//! same shape as `tool_batch.runToolBatch` → `takeToolResults` (#367 slice 7).
//! The deinit queue-drain block stays on Agent: it differs subtly from
//! `clearQueue` on lock failure (deinit skips the section and continues
//! cleanup; `clearQueue` no-ops) and sits outside this seam.
//!
//! Invariants carried by this module (do not split across modules): the
//! uncancelable lock paths (`hasQueuedMessages`, `clearQueue`,
//! `peekQueuedUserMessage`, `takeQueuedUserMessage`), the lock-failure-tolerant
//! `setQueuedSteer` no-op path, the FIFO-steer drain contract, the atomic
//! `enqueueSteer` push+mark under one lock, and the `raw` bypass of `@`-mention
//! expansion / skill prefixing.

const std = @import("std");
const log = std.log.scoped(.agent);
const agent_mod = @import("../agent.zig");
const agent_queue = @import("queue.zig");

const Agent = agent_mod.Agent;
const QueuedUserMessage = agent_queue.QueuedUserMessage;
const assert = std.debug.assert;

pub fn enqueueUser(self: *Agent, content: []const u8) !u64 {
    assert(content.len > 0);
    const owned = try self.gpa.dupe(u8, content);
    errdefer self.gpa.free(owned);
    try self.message_queue_mutex.lock(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const seq = self.message_queue_seq;
    if (!self.message_queue.push(&self.message_queue_storage, .{ .prompt = owned, .seq = seq })) return error.QueueFull;
    self.message_queue_seq += 1;
    return seq;
}

/// Queue a machine-generated user message delivered verbatim (no `@`-mention
/// expansion or skill prefixing) at the next turn boundary. Thread-safe — the
/// `BackgroundManager` callers reach it from the UI thread while the worker
/// may be draining the same queue. See `QueuedUserMessage.raw`.
pub fn enqueueRaw(self: *Agent, content: []const u8) !u64 {
    assert(content.len > 0);
    const owned = try self.gpa.dupe(u8, content);
    errdefer self.gpa.free(owned);
    try self.message_queue_mutex.lock(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const seq = self.message_queue_seq;
    if (!self.message_queue.push(&self.message_queue_storage, .{ .prompt = owned, .raw = true, .seq = seq })) return error.QueueFull;
    self.message_queue_seq += 1;
    return seq;
}

/// Queue a user message marked to steer (inject after the next tool batch).
/// Atomic push + mark under one lock, so the lane-steer path can't
/// interleave a concurrent drain between `enqueueUser` and `setQueuedSteer`.
pub fn enqueueSteer(self: *Agent, content: []const u8) !u64 {
    assert(content.len > 0);
    const owned = try self.gpa.dupe(u8, content);
    errdefer self.gpa.free(owned);
    try self.message_queue_mutex.lock(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const seq = self.message_queue_seq;
    if (!self.message_queue.push(&self.message_queue_storage, .{ .prompt = owned, .steer = true, .seq = seq })) return error.QueueFull;
    self.message_queue_seq += 1;
    return seq;
}

/// Whether any user message is waiting in the queue. The UI uses this to
/// decide whether an idle lane should start a turn to deliver a background
/// completion that was enqueued while no turn was running.
pub fn hasQueuedMessages(self: *Agent) bool {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    return self.message_queue.len() > 0;
}

pub fn drainQueuedUserMessage(self: *Agent, steer_only: bool) !u32 {
    // Take the entry BEFORE inserting it into history. The old peek→insert→
    // take order left the prompt in the conversation when a concurrent
    // clearQueue won the sequence check (#775). Once popped, the message is
    // already being delivered, so clearQueue cancels only the still-queued
    // remainder; re-queue on an insertion failure so OOM never loses it.
    const popped = takeQueuedUserMessageForDelivery(self, steer_only) orelse return 0;
    if (popped.raw) {
        self.addUser(popped.prompt) catch |err| {
            requeueFront(self, popped);
            return err;
        };
    } else {
        self.addUserPrompt(popped.prompt) catch |err| {
            requeueFront(self, popped);
            return err;
        };
    }
    self.gpa.free(popped.prompt);
    return 1;
}

/// Pop the front queued message for delivery (no sequence check needed: the
/// entry is removed atomically, so a concurrent `clearQueue` cannot cancel it
/// after it was observed). A `steer_only` drain leaves a non-steer front in
/// place.
fn takeQueuedUserMessageForDelivery(self: *Agent, steer_only: bool) ?QueuedUserMessage {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const front = self.message_queue.peek(&self.message_queue_storage) orelse return null;
    if (steer_only and !front.steer) return null;
    return self.message_queue.pop(&self.message_queue_storage);
}

/// Put a just-popped message back at the front after an insertion failure.
fn requeueFront(self: *Agent, message: QueuedUserMessage) void {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    // We popped one, so the queue has room; if it somehow does not, the
    // caller already owns the prompt and it is dropped rather than leaked.
    // Dropping a user message is data loss, so say so: the failure is silent
    // otherwise, and 64 concurrent enqueues refilling the queue during the
    // OOM window is exactly when the user is least likely to retype (#790).
    if (!self.message_queue.pushFront(&self.message_queue_storage, message)) {
        log.warn("queued message dropped: the queue refilled while re-queueing after an insertion failure", .{});
        self.gpa.free(message.prompt);
    }
}

/// Move every queued message into history in FIFO order, returning how many
/// were drained. Used to deliver a stranded queue as a fresh turn (e.g.
/// after a user interrupt): the leading messages become context and the
/// last one is the latest user message the next prompt answers.
pub fn drainAllQueuedToHistory(self: *Agent) !u32 {
    var count: u32 = 0;
    while ((try drainQueuedUserMessage(self, false)) > 0) count += 1;
    return count;
}

/// Drop every queued message without delivering it. Thread-safe; the worker
/// drains under the same mutex.
pub fn clearQueue(self: *Agent) void {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    while (self.message_queue.pop(&self.message_queue_storage)) |queued| {
        self.gpa.free(queued.prompt);
    }
}

fn peekQueuedUserMessage(self: *Agent, steer_only: bool) !?QueuedUserMessage {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const front = self.message_queue.peek(&self.message_queue_storage) orelse return null;
    if (steer_only and !front.steer) return null;
    const prompt_copy = try self.gpa.dupe(u8, front.prompt);
    return .{ .prompt = prompt_copy, .steer = front.steer, .raw = front.raw, .seq = front.seq };
}

/// Pop and return the front queued message if and only if its sequence ID
/// matches `expected_seq`. Uses `lockUncancelable` so cancellation cannot
/// leave an already-delivered entry stuck at the front of the queue, and
/// checks `seq` so a concurrent `clearQueue` + `enqueueUser` never loses a
/// newer undelivered message. Caller owns `queued.prompt`.
fn takeQueuedUserMessage(self: *Agent, expected_seq: u64) ?QueuedUserMessage {
    self.message_queue_mutex.lockUncancelable(self.io);
    defer self.message_queue_mutex.unlock(self.io);
    const front = self.message_queue.peek(&self.message_queue_storage) orelse return null;
    if (front.seq != expected_seq) return null;
    return self.message_queue.pop(&self.message_queue_storage);
}

/// Mark the queued message at logical `index` to steer (inject after the
/// next tool batch). Called from the UI thread; guarded by the queue mutex
/// the worker also holds while draining.
pub fn setQueuedSteer(self: *Agent, index: u32) void {
    if (self.message_queue_mutex.lock(self.io) catch null) |_| {
        defer self.message_queue_mutex.unlock(self.io);
        if (self.message_queue.at(&self.message_queue_storage, index)) |entry| entry.steer = true;
    } else {
        // The documented lock-failure no-op stays a no-op, but a dropped
        // steer is a user action that did nothing — leave a trace.
        log.warn("queued steer dropped: queue mutex lock failed", .{});
    }
}

/// Mark the queued message whose sequence ID matches `seq` to steer. Matching
/// on the stable sequence id (not a UI-mirror index that the worker's
/// asynchronous drain may have shifted) prevents steering the wrong entry
/// when a steer is pressed in the drain window (#658).
pub fn setQueuedSteerSeq(self: *Agent, seq: u64) void {
    if (self.message_queue_mutex.lock(self.io) catch null) |_| {
        defer self.message_queue_mutex.unlock(self.io);
        var index: u32 = 0;
        while (index < self.message_queue.len()) : (index += 1) {
            if (self.message_queue.at(&self.message_queue_storage, index)) |entry| {
                if (entry.seq == seq) {
                    entry.steer = true;
                    return;
                }
            }
        }
    } else {
        log.warn("queued steer dropped: queue mutex lock failed", .{});
    }
}

// ── Tests ──────────────────────────────────────────────────────────

test "queued user messages drain one at a time" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "first");
    _ = try enqueueUser(&agent, "second");

    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, false));
    try std.testing.expectEqual(@as(usize, 1), agent.messages().len);
    try std.testing.expectEqual(@as(u32, 1), agent.message_queue.len());
    try std.testing.expectEqualStrings("first", agent.messages()[0].text());
}

test "steer-only drain pops a steered front but leaves default-queued messages" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "steer me");
    _ = try enqueueUser(&agent, "later");
    setQueuedSteer(&agent, 0);

    // The steered front injects mid-turn...
    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, true));
    try std.testing.expectEqualStrings("steer me", agent.messages()[0].text());
    // ...but the default-queued one behind it waits for turn end.
    try std.testing.expectEqual(@as(u32, 0), try drainQueuedUserMessage(&agent, true));
    try std.testing.expectEqual(@as(u32, 1), agent.message_queue.len());
    // The turn-end drain (steer_only = false) takes it.
    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, false));
    try std.testing.expectEqualStrings("later", agent.messages()[1].text());
}

test "drain all queued moves the whole queue to history in FIFO order" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "a");
    _ = try enqueueUser(&agent, "b");
    _ = try enqueueUser(&agent, "c");

    try std.testing.expectEqual(@as(u32, 3), try drainAllQueuedToHistory(&agent));
    try std.testing.expectEqual(@as(usize, 3), agent.messages().len);
    try std.testing.expectEqualStrings("a", agent.messages()[0].text());
    try std.testing.expectEqualStrings("c", agent.messages()[2].text());
    try std.testing.expectEqual(@as(u32, 0), agent.message_queue.len());
}

/// Mutex-wrapped allocator facade for the concurrency test below: the raw
/// testing allocator is not thread-safe, and both the enqueuer and the
/// drainer allocate through `agent.gpa`. (Same shape as tui/test_helpers'
/// `LockedAllocator`, re-declared here so agent tests don't import the TUI.)
const TestLockedAllocator = struct {
    child: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    pub fn allocator(self: *TestLockedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TestLockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TestLockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TestLockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TestLockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "concurrent enqueue and drain never deadlock or lose messages" {
    // Test-gap closure (PRIORITY_ACTIONS): the UI thread enqueues while a
    // worker-shaped task drains — the queue mutex guards only push/pop, and
    // the lock-failure-tolerant paths (`clearQueue`/`setQueuedSteer` treat
    // lock failure as a no-op) must not drop or corrupt entries under
    // contention. FIFO order and the exact count are the assertion; a
    // deadlock surfaces as the test runner's timeout.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var safe_gpa = TestLockedAllocator{ .child = gpa, .io = io };
    const alg = safe_gpa.allocator();

    var agent = Agent.init(alg, io, ".", .none);
    defer agent.deinit();

    const Drainer = struct {
        fn run(a: *Agent, done: *std.atomic.Value(bool)) void {
            var spins: u32 = 0;
            while (!done.load(.acquire)) : (spins += 1) {
                if (spins > 100_000) return; // bounded: never spin forever
                _ = drainAllQueuedToHistory(a) catch return;
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var task = try io.concurrent(Drainer.run, .{ &agent, &done });

    const total: usize = 200;
    var buf: [32]u8 = undefined;
    var i: usize = 0;
    // Block-scoped errdefer: an enqueue-section failure still stops and joins
    // the drainer before `agent.deinit` (the block exit guarantees it can
    // never double-await the post-join section).
    {
        errdefer {
            done.store(true, .release);
            task.await(io);
        }
        while (i < total) : (i += 1) {
            const text = try std.fmt.bufPrint(&buf, "m{d}", .{i});
            // Retry on QueueFull: the drainer is consuming concurrently, so
            // the 64-slot queue drains — the loop terminates.
            var spins: u32 = 0;
            while (true) : (spins += 1) {
                try std.testing.expect(spins < 100_000);
                _ = enqueueUser(&agent, text) catch |err| switch (err) {
                    error.QueueFull => {
                        io.sleep(.fromMilliseconds(1), .awake) catch {};
                        continue;
                    },
                    else => return err,
                };
                break;
            }
            // Exercise the steer-marking path under contention too (mark the
            // front entry; `drainAllQueuedToHistory` drains it regardless).
            if (i % 50 == 0) setQueuedSteer(&agent, 0);
        }
    }
    done.store(true, .release);
    // Single await: the drainer exits within one 1 ms sleep of the flag.
    task.await(io);
    // Drain whatever the drainer hadn't reached when the flag flipped.
    while (agent.message_queue.len() > 0) {
        try std.testing.expect(try drainAllQueuedToHistory(&agent) > 0);
    }

    // No loss, FIFO preserved, nothing left behind.
    const messages = agent.messages();
    try std.testing.expectEqual(total, messages.len);
    try std.testing.expectEqualStrings("m0", messages[0].text());
    try std.testing.expectEqualStrings("m199", messages[total - 1].text());
    try std.testing.expectEqual(@as(u32, 0), agent.message_queue.len());
}

test "raw enqueued messages are delivered verbatim without @-mention expansion" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    try std.testing.expect(!hasQueuedMessages(&agent));
    // A background completion notice may contain an `@` that must not be treated
    // as a file mention.
    _ = try enqueueRaw(&agent, "Background command bg_1 (`echo @no/such/file`) finished — exit 0");
    try std.testing.expect(hasQueuedMessages(&agent));

    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, false));
    try std.testing.expectEqual(@as(usize, 1), agent.messages().len);
    try std.testing.expectEqualStrings(
        "Background command bg_1 (`echo @no/such/file`) finished — exit 0",
        agent.messages()[0].text(),
    );
    try std.testing.expect(!hasQueuedMessages(&agent));
}

test "clear queue drops messages without delivering them" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "x");
    _ = try enqueueUser(&agent, "y");
    clearQueue(&agent);

    try std.testing.expectEqual(@as(u32, 0), agent.message_queue.len());
    try std.testing.expectEqual(@as(usize, 0), agent.messages().len);
}

test "takeQueuedUserMessage refuses to pop a newer entry after clearQueue + enqueue" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "first");
    const peeked = (try peekQueuedUserMessage(&agent, false)).?;
    defer gpa.free(peeked.prompt);

    clearQueue(&agent);
    _ = try enqueueUser(&agent, "second");

    // Sequence ID mismatch: must not pop the newer "second" message.
    try std.testing.expect(takeQueuedUserMessage(&agent, peeked.seq) == null);
    try std.testing.expectEqual(@as(u32, 1), agent.message_queue.len());

    // Draining now delivers "second".
    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, false));
    try std.testing.expectEqualStrings("second", agent.messages()[0].text());
    try std.testing.expectEqual(@as(u32, 0), agent.message_queue.len());
}

// #790: a drain that pops the front and then fails to insert into history
// must put the message back at the head, not the tail — otherwise the user's
// first queued prompt is delivered out of order. Exercise `requeueFront`
// directly so the assertion is about ordering, not the failure injection.
test "requeueFront restores a popped message at the logical head" {
    const gpa = std.testing.allocator;
    var agent = Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    _ = try enqueueUser(&agent, "first");
    _ = try enqueueUser(&agent, "second");

    // Advance the ring so head no longer sits at slot 0 before the requeue.
    const popped = takeQueuedUserMessageForDelivery(&agent, false).?;
    try std.testing.expectEqualStrings("first", popped.prompt);
    requeueFront(&agent, popped);

    try std.testing.expectEqual(@as(u32, 2), agent.message_queue.len());
    try std.testing.expectEqualStrings("first", agent.message_queue.at(&agent.message_queue_storage, 0).?.prompt);
    try std.testing.expectEqualStrings("second", agent.message_queue.at(&agent.message_queue_storage, 1).?.prompt);

    try std.testing.expectEqual(@as(u32, 1), try drainQueuedUserMessage(&agent, false));
    try std.testing.expectEqualStrings("first", agent.messages()[0].text());
}
