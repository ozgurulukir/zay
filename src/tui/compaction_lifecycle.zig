//! Manual `/compact` — the non-blocking command dispatch and the per-tick
//! poll that drives it to completion.
//!
//! The old handler ran `agent.forceCompact()` synchronously on the UI thread,
//! blocking the event loop for the whole summarizer request (up to the
//! request timeout) — the app froze with no repaint, no input, no cancel.
//! The manual compact is now two-phase: `requestManualCompact` snapshots the
//! prefix and spawns the summarizer thread (fast, never blocks), and the UI
//! tick loop polls `agent.pollManualCompact` until the summary lands, keeping
//! the UI live. The agent owns the pending flags and the summarizer thread;
//! this module owns the command dispatch, the per-lane poll, and the notice
//! text.

const std = @import("std");

const tui = @import("../tui.zig");
const agent_mod = @import("../agent.zig");

const App = tui.App;
const Thread = tui.Thread;

/// Error → user-facing notice text for the manual compact path. `@errorName`
/// covers anything the switch doesn't name (provider errors, etc.).
pub fn compactErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.NoCompactionClient => "No compaction client configured — compaction unavailable",
        error.UnknownContextWindow => "Context window unknown — compaction unavailable",
        error.NoSessionWriter => "No active session — compaction unavailable",
        error.CompactionInProgress => "Compaction is already in progress",
        error.CompactionNotReady => "Compaction did not produce a result",
        error.CompactionFailed => "Background compaction failed",
        error.NothingToCompact => "Nothing to compact — the recent history already fits the retention budget",
        else => @errorName(err),
    };
}

/// Whether any lane has a manual compact in flight (pending) or a waiting
/// status row still to clean up (aborted). Feeds the tick loop's `should_tick`
/// and the submit-time `ensureTick`, so the poll keeps running (and the first
/// tick gets scheduled) while a compact is pending, and an orphaned row is
/// dropped on the next tick after a disconnect.
pub fn manualCompactActive(app: *const App) bool {
    for (app.threads.slice()) |lane| {
        if (lane.manual_compact_waiting_row != null) return true;
        if (lane.agent) |agent| {
            if (agent_mod.manualCompactPending(agent)) return true;
        }
    }
    return false;
}

/// Dispatch the `/compact` command on the active lane. Never blocks — the
/// heavy summarizer request runs on the agent's own thread. Returns true when
/// the compact was accepted (the UI should keep ticking); false when a notice
/// was appended instead (turn in progress, no engine, guard error).
pub fn requestManualCompact(app: *App) !bool {
    // A `cancel_job` means the previous turn's worker is still unwinding and
    // may still be mutating history; installing a compact now would race it
    // (#766).
    if (app.thread.turn.isActive() or app.thread.cancel_job != null) {
        _ = try app.thread.transcript.append(app.gpa, .notice, "compaction", "Cannot compact while a turn is in progress. Wait for it to finish.");
        return false;
    }
    const agent = app.thread.agent orelse {
        _ = try app.thread.transcript.append(app.gpa, .notice, "compaction", "No active session — compaction unavailable");
        return false;
    };
    agent_mod.requestManualCompact(agent) catch |err| {
        _ = try app.thread.transcript.append(app.gpa, .notice, "compaction", compactErrorText(err));
        return false;
    };
    // An animated status row (spinner + text) so the user sees the compact is
    // in flight. The glyph advances with the shared loading frame and the row
    // is removed when the compact completes (drainManualCompactions), so it
    // never lingers or re-animates with a later turn's spinner.
    const index = try app.thread.transcript.append(app.gpa, .status, "waiting for background summary…", "");
    app.thread.manual_compact_waiting_row = index;
    return true;
}

/// Poll every lane's in-flight manual compact from the UI tick loop. Appends
/// the completion or error notice to the lane that owns the compact, and
/// returns true when any visible state changed. Lane scoping mirrors
/// `lifecycle.drainAgentEvents`: `app.thread` is a `*Thread` into
/// `threads.items`, so the notice lands on the right transcript.
pub fn drainManualCompactions(app: *App) !bool {
    var visible_change = false;
    for (app.threads.slice()) |lane| {
        const pending = if (lane.agent) |a| agent_mod.manualCompactPending(a) else false;
        if (!pending and lane.manual_compact_waiting_row == null) continue;

        // The compact was aborted out-of-band (disconnect drained the compactor
        // and reset the pending flag) but its waiting row is still up — drop
        // the spinner without a result notice.
        if (!pending) {
            removeWaitingRow(lane, app.gpa);
            visible_change = true;
            continue;
        }

        const agent = lane.agent.?;
        const result = agent_mod.pollManualCompact(agent) catch |err| {
            removeWaitingRow(lane, app.gpa);
            _ = try lane.transcript.append(app.gpa, .notice, "compaction", compactErrorText(err));
            visible_change = true;
            continue;
        };
        if (result) |info| {
            removeWaitingRow(lane, app.gpa);
            var buffer: [128]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buffer,
                "compacted context ~{d} -> ~{d} tokens",
                .{ info.tokens_before, info.tokens_after },
            ) catch "compacted context";
            _ = try lane.transcript.append(app.gpa, .info, "notice", text);
            visible_change = true;
        }
        // Null while the summarizer is still producing — the tick loop keeps
        // going because `manualCompactActive` stays true.
    }
    return visible_change;
}

/// Drop the "waiting for background summary…" status row once the compact it
/// belongs to finishes or is aborted, so it neither lingers in the stream nor
/// re-animates with a later turn's spinner. `remove` fixes up the selection.
fn removeWaitingRow(lane: *Thread, gpa: std.mem.Allocator) void {
    const index = lane.manual_compact_waiting_row orelse return;
    lane.manual_compact_waiting_row = null;
    if (index >= lane.transcript.messages.items.len) return;
    // Verify the row is still the status row we inserted. Transcript index
    // shifts (e.g. dropIntroLogo) must not delete an unrelated message (#767).
    const message = &lane.transcript.messages.items[index];
    if (message.kind() != .status) return;
    if (!std.mem.eql(u8, message.titlePtr().*, "waiting for background summary…")) return;
    lane.transcript.remove(gpa, index);
}
