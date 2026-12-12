//! Transcript and session conversation rebuilding logic.
//! Free functions taking `*App` — extracted from `tui.zig`.

const std = @import("std");
const tui = @import("../tui.zig");
const ai = @import("../ai.zig");
const agent_mod = @import("../agent.zig");
const tools_mod = @import("../tools.zig");
const transcript_mod = @import("../transcript.zig");
const runtime_mod = @import("../runtime.zig");
const search_mod = @import("../search.zig");
const skill_mod = @import("../skill.zig");
const skill_rows = @import("skill_rows.zig");
const lifecycle = @import("lifecycle.zig");
const lane_recovery = @import("lanes/recovery.zig");

const App = tui.App;
const Thread = tui.Thread;

pub fn installRuntime(app: *App, runtime: *runtime_mod.AgentRuntime) !void {
    // Session switch: only the ACTIVE lane's turn is checked and only the
    // active lane's runtime is swapped. Non-primary lanes keep running against
    // their OWN runtimes/sessions — a deliberate decision, not an oversight:
    // each lane owns its runtime, so a switch must not tear down lanes the
    // user is still working in. Completion routing is generation-safe across
    // the switch (M1: `laneByGeneration`, not a raw `*Agent` pointer), so a
    // worker finishing after the switch still reaches its spawner. See
    // `_plan/plan-lane-worker-hardening-2026-08-05.md` (I4).
    // `cancel_job` covers the post-idle window where an interrupted worker is
    // still unwinding against the runtime about to be destroyed here.
    if (app.thread.turn.isActive() or app.thread.cancel_job != null) return error.InFlightTurn;
    app.cancelLaneNaming(app.thread);
    // Compare before destroying: the old cwd is freed by deinit.
    const cwd_changed = if (app.liveRuntime()) |old| !std.mem.eql(u8, old.cwd, runtime.cwd) else true;
    if (app.liveRuntime()) |old| {
        // Before destroying the old runtime, reset vxfw focus to the root
        // widget (see lifecycle.pinFocusToRoot for the FocusHandler crash
        // this prevents). One auditable site shared with the lane park/close
        // teardown paths.
        lifecycle.pinFocusToRoot(app);
        old.deinit();
        app.gpa.destroy(old);
    }
    // Tear down the stale search index and re-index the new project directory.
    // The old walk's worker thread keeps scanning the previous cwd until
    // destroyed; releasing here prevents stale search results and frees the
    // index memory before the new walk allocates.
    if (cwd_changed) search_mod.restart(app.gpa, app.io, runtime.cwd);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = runtime, .owns = true } };
    app.thread.agent = &runtime.agent;
    app.thread.id = runtime.session_writer.session.id;
    try app.thread.syncSkillInventorySnapshot(app.gpa, "");
    // Pin the driver's current session. This keeps crash recovery pointed at
    // the session actually in use, not merely the most recently updated row.
    lane_recovery.syncDriverPin(app);
    // The label belongs to the departed session; the next first prompt
    // re-derives it.
    if (app.thread.title) |title| app.gpa.free(title);
    app.thread.title = null;
    // Load prompt history from the session DB.
    app.thread.prompt_history_index = null;
    app.thread.prompt_history.deinit(app.gpa);
    app.thread.prompt_history = .empty;
    if (runtime.session_writer.loadPromptHistory(app.gpa)) |prompts| {
        // loadPromptHistory returns newest-first; reverse to oldest-first.
        var i: usize = prompts.len;
        while (i > 0) {
            i -= 1;
            app.thread.prompt_history.append(app.gpa, prompts[i]) catch {};
        }
        app.gpa.free(prompts);
    } else |_| {}
    app.setMode(.normal);
    app.resetTurnState();
    app.armGitLabelRefresh();
}

pub fn clearConversation(app: *App) !void {
    // Prior rows are freed in place — the same shape rebuildTranscriptRows
    // uses. Nothing ever read the retired list (it was append-only and only
    // freed at exit), so retiring on every /clear, /new, and /resume rebuild
    // kept every dropped conversation alive for the whole process.
    // The fresh transcript must inherit the configured retained-row cap
    // (#832) — `= .{}` would silently restore the hardcoded default.
    const retained_cap = app.thread.transcript.max_messages;
    if (app.thread.transcript.messages.items.len > 0) {
        app.thread.transcript.deinit(app.gpa);
        app.thread.transcript = .{};
    }
    app.thread.transcript.max_messages = retained_cap;
    app.thread.transcript_list.scroll = .{};
}

/// Append the intro splash logo — the ONLY production site. The splash is
/// created exactly once per process, at startup: session switches
/// deliberately leave a bare transcript (`/new` clears the conversation,
/// `/resume` rebuilds from persisted agent messages — neither re-adds the
/// logo), so the black-hole intro never returns after the first prompt.
/// Do not call this from a session-switch path.
///
/// The logo message is a marker: the black-hole animation renders its frames
/// directly (see tui/blackhole.zig), so the body is intentionally empty.
pub fn appendStartupIntroLogo(app: *App) !void {
    if (app.thread.transcript.messages.items.len == 0) {
        _ = try app.thread.transcript.append(app.gpa, .logo, "logo", "");
    }
}

pub fn rebuildTranscriptFromAgent(app: *App) !void {
    try clearConversation(app);
    try rebuildTranscriptRows(app, app.thread);
    // A freshly installed (resumed) session left the label unset; re-derive
    // it from the conversation's first user message.
    if (app.thread.title == null) {
        for (app.thread.agent.?.messages()) |message| {
            if (message.role() != .user) continue;
            try app.setLaneTitleIfUnset(message.text());
            break;
        }
    }
}

/// Rebuild `lane`'s transcript mirror from the lane's own agent history —
/// the lane-scoped core shared by the /resume rebuild and the /lanes open
/// action (a restored lane's mirror is in-memory only and must come back
/// from the persisted conversation). Prior rows are cleared in place.
pub fn rebuildTranscriptRows(app: *App, lane: *Thread) !void {
    const agent = lane.agent orelse return;
    // Rebuild clears into a FRESH transcript below (`deinit` + `= .{}`), so
    // `base_index` resets to 0; if the rebuilt rows exceed the cap, natural
    // eviction re-advances it (#823). Agent history itself is untouched.
    // The configured retained-row cap (#832) is captured BEFORE the reset
    // and restored after, so a rebuild never silently reverts to the
    // hardcoded default.
    const retained_cap = lane.transcript.max_messages;
    if (lane.transcript.messages.items.len > 0) {
        lane.transcript.deinit(app.gpa);
        lane.transcript = .{};
        lane.transcript_list.scroll = .{};
    }
    lane.transcript.max_messages = retained_cap;
    for (agent.messages()) |message| {
        if (message.role() == .system) continue;
        const text = message.text();
        if (message.role() == .user) {
            _ = try lane.transcript.append(app.gpa, .user, "you", text);
            const injected = try skill_mod.collectInjectedSkillNames(app.gpa, text);
            defer {
                for (injected) |n| app.gpa.free(n);
                app.gpa.free(injected);
            }
            for (injected) |name| try skill_rows.appendOnce(app.gpa, &lane.transcript, name);
        } else if (message.role() == .assistant) {
            for (message.assistant.content) |block| {
                switch (block) {
                    .text, .refusal => |part| {
                        if (part.text.len > 0) _ = try lane.transcript.append(app.gpa, .agent, "agent", part.text);
                    },
                    .reasoning => |part| {
                        if (part.text.len > 0) _ = try lane.transcript.append(app.gpa, .thinking, "Thoughts", part.text);
                    },
                    else => {},
                }
            }
        } else if (message.role() == .tool) {
            const title = try resumedToolTitleFor(app, agent, message);
            defer app.gpa.free(title);
            _ = try lane.transcript.appendTool(app.gpa, title, text, message.tool.failed);
        }
    }
    // Durable skill metadata belongs to the lane-owned inventory, not to the
    // transcript. The runtime has already restored it before this rebuild.
    lane.skill_inventory.deinit(app.gpa);
    lane.skill_inventory = .empty;
    if (lane.agent) |inventory_agent| {
        for (inventory_agent.skill_context.entries.items) |entry| {
            try lane.skill_inventory.append(app.gpa, try app.gpa.dupe(u8, entry.name));
        }
    }
    if (lane.transcript.messages.items.len > 0) lane.transcript.selected = @intCast(lane.transcript.messages.items.len - 1);
}

pub fn resumedToolTitle(app: *App, message: ai.ChatMessage) ![]u8 {
    return resumedToolTitleFor(app, app.thread.agent.?, message);
}

/// Tool row title for a resumed message, re-matched against `agent`'s own
/// tool calls when the payload carries no display label. Parameterized so a
/// non-focused lane's rebuild matches against ITS agent, not `app.thread`'s.
pub fn resumedToolTitleFor(app: *App, agent: *agent_mod.Agent, message: ai.ChatMessage) ![]u8 {
    if (message == .tool) {
        if (message.tool.display_label) |label| return transcript_mod.toolTitle(app.gpa, label);
        const id = message.tool.call_id.slice();
        for (agent.messages()) |candidate| {
            switch (candidate) {
                .assistant => |a| {
                    for (a.content) |block| {
                        if (block != .tool_call) continue;
                        if (!std.mem.eql(u8, block.tool_call.call_id.slice(), id)) continue;
                        var display = try agent_mod.formatToolDisplay(
                            app.gpa,
                            tools_mod.lookupIn(tools_mod.builtinRegistry(), block.tool_call.name),
                            block.tool_call.arguments,
                        );
                        defer display.deinit(app.gpa);
                        return transcript_mod.toolTitle(app.gpa, display.label);
                    }
                },
                else => {},
            }
        }
        return transcript_mod.toolTitle(app.gpa, id);
    }
    return transcript_mod.toolTitle(app.gpa, "tool");
}

test "clearConversation empties the transcript in place" {
    // #444: /clear used to retire the live transcript onto an append-only
    // list that nothing read back and only exit freed — unbounded growth
    // across every /clear, /new, and /resume rebuild. The rows must be freed
    // in place instead; the leak check on `app.deinit` catches a transcript
    // that was dropped without a deinit.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_helpers = @import("test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "cc-clear");
    _ = try app.thread.transcript.append(gpa, .user, "you", "first prompt");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "first answer");
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);

    try app.clearConversation();

    try std.testing.expectEqual(@as(usize, 0), app.thread.transcript.messages.items.len);
    // The cleared transcript accepts new rows again — a fresh value, not a
    // drained shell.
    _ = try app.thread.transcript.append(gpa, .user, "you", "second prompt");
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
}

test "clearConversation and rebuild preserve the configured retained cap (#832)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_helpers = @import("test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "cc-cap");
    app.thread.transcript.max_messages = 500;
    _ = try app.thread.transcript.append(gpa, .user, "you", "kept cap prompt");

    // /clear path: the fresh transcript must not revert to the default.
    try app.clearConversation();
    try std.testing.expectEqual(@as(usize, 500), app.thread.transcript.max_messages);

    // Rebuild path: same preservation when rows are rebuilt from history.
    _ = try app.thread.transcript.append(gpa, .user, "you", "rebuild me");
    try rebuildTranscriptRows(&app, app.thread);
    try std.testing.expectEqual(@as(usize, 500), app.thread.transcript.max_messages);
}

test "applyTranscriptRetainedCap pushes the config knob onto every lane (#832)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_helpers = @import("test_helpers.zig");
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    try test_helpers.addIdleFocusedLane(gpa, &app, "cc-knob");
    app.cached_config.tui.max_retained_messages = 750;
    app.applyTranscriptRetainedCap();
    try std.testing.expectEqual(@as(usize, 750), app.thread.transcript.max_messages);

    // 0 keeps the unbounded escape hatch end to end.
    app.cached_config.tui.max_retained_messages = 0;
    app.applyTranscriptRetainedCap();
    try std.testing.expectEqual(@as(usize, 0), app.thread.transcript.max_messages);
}
