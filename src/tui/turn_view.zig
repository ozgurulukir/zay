//! TurnView owns the visible state of the current agent turn.
//!
//! The durable transcript lives in `transcript.zig`. This type only remembers the
//! streaming positions needed to turn `Agent.Event`s into transcript mutations
//! and synthetic UI state such as the loading spinner.

const std = @import("std");

const agent_mod = @import("../agent.zig");
const ai = @import("../ai.zig");
const os = @import("../os.zig");
const transcript_mod = @import("../transcript.zig");
const tools_mod = @import("../tools.zig");
const tool_policy = @import("tool_policy.zig");

const assert = std.debug.assert;

pub const TurnView = struct {
    /// Streaming positions are ABSOLUTE transcript indices (#823): they are
    /// held across appends that may evict front rows, so a slice index
    /// would silently retarget a surviving row. Patch APIs resolve them
    /// through `sliceIndex` and no-op once evicted.
    agent_index: ?u64 = null,
    thinking_index: ?u64 = null,
    /// Monotonic milliseconds when the current turn started (set by `reset`);
    /// drives the elapsed-time segment of the loading row.
    started_ms: i64 = 0,
    activity: Activity = .idle,
    tool_seen_in_response: bool = false,
    pending_redraw: bool = false,
    tool_indexes: std.ArrayList(?u64) = .empty,

    pub const Activity = union(enum) {
        idle,
        awaiting_model,
        thinking: u64,
        writing_response: u64,
        calling_tools,
    };

    pub fn deinit(self: *TurnView, gpa: std.mem.Allocator) void {
        self.tool_indexes.deinit(gpa);
        self.* = undefined;
    }

    pub fn reset(self: *TurnView, io: std.Io) void {
        self.agent_index = null;
        self.thinking_index = null;
        self.activity = .idle;
        self.started_ms = std.Io.Clock.now(.awake, io).toMilliseconds();
        self.tool_seen_in_response = false;
        self.pending_redraw = false;
        self.tool_indexes.clearRetainingCapacity();
    }

    pub fn apply(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        event: agent_mod.Agent.Event,
    ) !bool {
        switch (event) {
            .turn_started => return false,
            .response_delta => |delta| return try self.applyResponseDelta(gpa, transcript, delta),
            .thinking_delta => |delta| return try self.applyThinkingDelta(gpa, transcript, delta),
            .tool_delta => |tool| return try self.applyToolDelta(gpa, transcript, tool),
            .delta_end => return self.takePendingRedraw(),
            .tool_call_finished => |tool| return try self.applyToolFinished(gpa, transcript, tool),
            .tool_batch_finished => return try self.applyToolBatchFinished(gpa, transcript),
            .queued_messages_flushed => return false,
            .skill_inventory_changed => return false,
            .turn_failed => |message| return try self.applyTurnFailed(gpa, transcript, message),
            .turn_finished => return try self.applyTurnFinished(gpa, transcript),
            .history_compacted => |info| return try self.applyHistoryCompacted(gpa, transcript, info),
            .compaction_notice => |notice| return try self.applyCompactionNotice(gpa, transcript, notice),
            .tool_budget_exhausted => |limit| return try self.applyToolBudgetExhausted(gpa, transcript, limit),
            .length_cut => |cut| return try self.applyLengthCut(gpa, transcript, cut),
        }
    }

    /// Human label for the current turn phase — the loading row's first
    /// segment (issue #485: the row should say what is happening, not just
    /// spin).
    pub fn activityLabel(activity: Activity) []const u8 {
        return switch (activity) {
            .idle => "Working",
            .awaiting_model => "Contacting model",
            .thinking => "Thinking",
            .writing_response => "Generating",
            .calling_tools => "Running tools",
        };
    }

    /// The informative loading row: "<phase> · <elapsed> · esc to cancel".
    /// Pure; the caller supplies elapsed milliseconds read from `started_ms`
    /// at props-build time, so the value refreshes with the existing tick
    /// cadence and draw stays side-effect free.
    pub fn formatProgressLabel(buf: []u8, activity: Activity, elapsed_ms: i64, stalled: bool) []const u8 {
        const seconds: i64 = @divTrunc(@max(elapsed_ms, 0), 1000);
        const stall_tag: []const u8 = if (stalled and activity != .idle) " · stalled" else "";
        if (seconds >= 60) {
            return std.fmt.bufPrint(buf, "{s} · {d}m{d:0>2}s{s} · esc to cancel", .{
                activityLabel(activity),
                @divTrunc(seconds, 60),
                @as(u64, @intCast(@mod(seconds, 60))),
                stall_tag,
            }) catch "Working";
        }
        return std.fmt.bufPrint(buf, "{s} · {d}s{s} · esc to cancel", .{
            activityLabel(activity),
            @as(u64, @intCast(seconds)),
            stall_tag,
        }) catch "Working";
    }

    pub fn awaitingOutput(self: *const TurnView) bool {
        return self.activity == .awaiting_model;
    }

    /// Begin waiting for the next chunk of model output. The spinner is drawn
    /// outside the transcript; no transcript mutation.
    pub fn awaitModel(self: *TurnView) void {
        self.activity = .awaiting_model;
    }

    fn applyResponseDelta(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        delta: []const u8,
    ) !bool {
        if (delta.len == 0) return false;
        _ = try self.finishThinking(gpa, transcript);
        self.thinking_index = null;
        try self.applyContentDelta(gpa, transcript, delta);
        self.activity = .{ .writing_response = self.agent_index.? };
        self.pending_redraw = true;
        return true;
    }

    fn applyThinkingDelta(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        delta: []const u8,
    ) !bool {
        if (delta.len > 0) self.agent_index = null;
        if (try self.applyReasoningDelta(gpa, transcript, delta)) self.pending_redraw = true;
        if (self.thinking_index) |index| self.activity = .{ .thinking = index };
        return false;
    }

    fn applyToolDelta(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        tool: ai.ToolDelta,
    ) !bool {
        const thinking_finished = try self.finishThinking(gpa, transcript);
        self.thinking_index = null;
        if (try self.applyToolPreview(gpa, transcript, tool)) {
            self.activity = .calling_tools;
            self.pending_redraw = true;
        }
        if (thinking_finished) self.pending_redraw = true;
        return false;
    }

    fn applyToolFinished(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        tool: agent_mod.Agent.Event.ToolCallFinished,
    ) !bool {
        const thinking_finished = try self.finishThinking(gpa, transcript);
        self.activity = .calling_tools;
        return thinking_finished or try self.finishTool(gpa, transcript, tool);
    }

    fn applyToolBatchFinished(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
    ) !bool {
        _ = try self.finishThinking(gpa, transcript);
        self.agent_index = null;
        self.thinking_index = null;
        self.tool_seen_in_response = false;
        self.tool_indexes.clearRetainingCapacity();
        // The batch is done; wait for the next response segment.
        self.activity = .awaiting_model;
        return true;
    }

    fn applyTurnFailed(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        message: []const u8,
    ) !bool {
        self.activity = .idle;
        _ = transcript.stopRunningTools();
        _ = try transcript.append(gpa, .notice, "notice", message);
        return true;
    }

    fn applyTurnFinished(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
    ) !bool {
        self.activity = .idle;
        _ = try self.finishThinking(gpa, transcript);
        _ = transcript.stopRunningTools();
        return true;
    }

    fn applyHistoryCompacted(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        info: agent_mod.Agent.Event.HistoryCompacted,
    ) !bool {
        _ = self;
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buffer,
            "compacted context ~{d} -> ~{d} tokens",
            .{ info.tokens_before, info.tokens_after },
        ) catch "compacted context";
        _ = try transcript.append(gpa, .info, "notice", text);
        return true;
    }

    fn applyCompactionNotice(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        notice: agent_mod.Agent.Event.CompactionNotice,
    ) !bool {
        _ = self;
        const text = switch (notice) {
            .breaker_tripped => "automatic compaction disabled for this session after 3 failures — use /compact to retry manually",
            .stuck => "context is full but nothing can be summarized — start a new session or raise context.overrideContextWindow",
            .waiting => "waiting for background summary before continuing…",
        };
        _ = try transcript.append(gpa, .notice, "compaction", text);
        return true;
    }

    /// Amber attention row (`.notice`, not `.info`): the budget stop needs the
    /// user to act (send a message to resume), unlike routine compaction info.
    fn applyToolBudgetExhausted(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        limit: u32,
    ) !bool {
        _ = self;
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buffer,
            "tool-call budget reached ({d} calls) — turn stopped early; send a message to continue",
            .{limit},
        ) catch "tool-call budget reached — turn stopped early; send a message to continue";
        _ = try transcript.append(gpa, .notice, "budget", text);
        return true;
    }

    /// Amber rows for a provider output-token-cap cut. `.auto_continued`
    /// keeps the user informed that the turn is still running (and that one
    /// extra model request is being spent); `.stopped` (knob off) and
    /// `.truncation_stopped` (one-shot already spent) both need user action,
    /// with distinct wording so a repeated cap is not passed off as a fresh
    /// resumable cut.
    fn applyLengthCut(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        cut: agent_mod.Agent.Event.LengthCut,
    ) !bool {
        _ = self;
        const text = switch (cut) {
            .auto_continued => "model output hit the token limit — continuing automatically",
            .stopped => "model output hit the token limit — turn ended early; send a message to continue",
            .truncation_stopped => "model output hit the token limit again — turn ended early; send a message to continue",
        };
        _ = try transcript.append(gpa, .notice, "output", text);
        return true;
    }

    fn takePendingRedraw(self: *TurnView) bool {
        const redraw = self.pending_redraw;
        self.pending_redraw = false;
        return redraw;
    }

    fn applyContentDelta(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        delta: []const u8,
    ) !void {
        assert(delta.len > 0);
        // Capture the selection ABSOLUTELY: the append below may evict front
        // rows, which re-bases `selected` to slice space; restoring the
        // pre-append slice index afterwards would point at the wrong row.
        const selected_abs: ?u64 = if (transcript.selected) |sel| transcript.absoluteIndex(sel) else null;
        if (self.agent_index) |index| {
            if (transcript.sliceIndex(index) != null) {
                try transcript.appendAgentDelta(gpa, index, delta);
            } else {
                // The streaming row was evicted mid-turn (>cap rows in one
                // turn). Recreate it so the rest of the turn's text is not
                // silently dropped into a dead index (#823).
                const slice_idx = try transcript.append(gpa, .agent, "agent", delta);
                self.agent_index = transcript.absoluteIndex(slice_idx);
            }
        } else {
            const slice_idx = try transcript.append(gpa, .agent, "agent", delta);
            self.agent_index = transcript.absoluteIndex(slice_idx);
        }
        if (self.tool_seen_in_response) {
            if (selected_abs) |abs| {
                if (transcript.sliceIndex(abs)) |slice| transcript.select(@intCast(slice));
            }
        } else {
            selectGeneratedMessage(transcript, self.agent_index.?);
        }
    }

    fn finishThinking(self: *TurnView, gpa: std.mem.Allocator, transcript: *transcript_mod.Transcript) !bool {
        const index = self.thinking_index orelse return false;
        const slice = transcript.sliceIndex(index) orelse return false;
        if (std.mem.eql(u8, transcript.messages.items[slice].mirror().title, "Thoughts")) return false;
        try transcript.finishThinking(gpa, index);
        return true;
    }

    fn applyReasoningDelta(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        delta: []const u8,
    ) !bool {
        if (delta.len == 0) return false;
        var visible_change = false;
        if (self.thinking_index) |index| {
            if (transcript.sliceIndex(index) != null) {
                try transcript.appendThinkingDelta(gpa, index, delta);
            } else {
                // Thinking row evicted mid-turn: recreate it (see
                // applyContentDelta) so later reasoning is not lost (#823).
                const slice_idx = try transcript.append(gpa, .thinking, "Thinking...", delta);
                self.thinking_index = transcript.absoluteIndex(slice_idx);
                visible_change = true;
            }
        } else {
            const slice_idx = try transcript.append(gpa, .thinking, "Thinking...", delta);
            self.thinking_index = transcript.absoluteIndex(slice_idx);
            visible_change = true;
        }
        if (self.agent_index == null and !self.tool_seen_in_response) selectGeneratedMessage(transcript, self.thinking_index.?);
        return visible_change;
    }

    fn applyToolPreview(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        tool: ai.ToolDelta,
    ) !bool {
        // Streaming deltas can arrive with an empty name before the provider
        // sends the tool-call name chunk. Skip until the name is populated.
        if (tool.name.len == 0) return false;
        if (std.mem.eql(u8, tool.name, "skill")) {
            const JsonArgs = struct {
                name: ?[]const u8 = null,
                skill: ?[]const u8 = null,
                command: ?[]const u8 = null,
            };
            const parsed = std.json.parseFromSlice(JsonArgs, gpa, tool.arguments, .{ .ignore_unknown_fields = true }) catch return false;
            defer parsed.deinit();
            const raw_name = parsed.value.name orelse parsed.value.skill orelse parsed.value.command orelse return false;
            const skill_name = std.mem.trim(u8, raw_name, " \t\r\n$");
            if (skill_name.len > 0) {
                return try self.applySkillPreview(gpa, transcript, tool.index, skill_name);
            }
        }
        // Known limitation (Phase 9): this skill-preview branch is keyed off
        // the canonical shell name (`.bash` on POSIX, `.pwsh` on Windows) so
        // the render rules fire for the host shell, but `skillNameFromBashRead`
        // parses BASH command syntax — it recognizes `cat` of skill files, not
        // PowerShell's `Get-Content`. The branch is therefore gated on
        // `!os.is_windows` (bash hosts); on Windows the skill preview for
        // `<tool>/<skill>` read commands will NOT fire, and the call falls
        // through to the generic display path below. Accepted and documented;
        // a pwsh-aware parser is a follow-up, not part of this change.
        if (std.mem.eql(u8, tool.name, tools_mod.shell_tool.name) and !os.is_windows) {
            const command = agent_mod.parseCommand(gpa, tool.arguments) catch return false;
            gpa.free(command);
            if (try skillNameFromBashRead(gpa, tool.arguments)) |skill_name| {
                defer gpa.free(skill_name);
                return try self.applySkillPreview(gpa, transcript, tool.index, skill_name);
            }
        }
        var display = try agent_mod.formatToolDisplay(
            gpa,
            tools_mod.lookupIn(tools_mod.builtinRegistry(), tool.name),
            tool.arguments,
        );
        defer display.deinit(gpa);
        if (std.mem.eql(u8, tool.name, tools_mod.shell_tool.name) and display.expanded_label == null) return false;

        // Reached only once arguments parse — partial tool args return above,
        // keeping the spinner up. Clearing it here counts as a visible change.
        const was_awaiting = self.awaitingOutput();

        var visible_change = false;
        if (self.toolTranscriptIndex(tool.index)) |index_abs| {
            if (transcript.sliceIndex(index_abs)) |slice| {
                visible_change = !toolDisplayMatches(transcript.messages.items[slice], display);
                try transcript.updateToolExpanded(gpa, index_abs, display.label, display.expanded_label);
            } else {
                // Preview row evicted: recreate it so the finish patch has
                // a live row again (#823).
                const slice_idx = try transcript.startTool(gpa, display.label);
                const recreated_abs = transcript.absoluteIndex(slice_idx);
                try transcript.updateToolExpanded(gpa, recreated_abs, display.label, display.expanded_label);
                try self.putToolTranscriptIndex(gpa, tool.index, recreated_abs);
                visible_change = true;
            }
        } else {
            const slice_idx = try transcript.startTool(gpa, display.label);
            const index_abs = transcript.absoluteIndex(slice_idx);
            try transcript.updateToolExpanded(gpa, index_abs, display.label, display.expanded_label);
            try self.putToolTranscriptIndex(gpa, tool.index, index_abs);
            visible_change = true;
        }
        self.tool_seen_in_response = true;
        self.agent_index = null;
        return was_awaiting or visible_change;
    }

    fn setSkillMessage(gpa: std.mem.Allocator, transcript: *transcript_mod.Transcript, index: u64, title: []const u8) !void {
        const slice = transcript.sliceIndex(index) orelse return;
        const message = &transcript.messages.items[slice];
        const owned_title = try gpa.dupe(u8, title);
        errdefer gpa.free(owned_title);
        const owned_body = try gpa.dupe(u8, "");
        errdefer gpa.free(owned_body);
        // Free whatever payload the previous variant owned.
        switch (message.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |m| {
                gpa.free(m.title);
                gpa.free(m.body);
            },
            .tool => |*t| {
                gpa.free(t.title);
                gpa.free(t.body);
                if (t.stderr) |stderr| gpa.free(stderr);
                if (t.expanded_title) |expanded_title| gpa.free(expanded_title);
                if (t.expanded_title_formatted) |f| gpa.free(f);
                for (t.parts) |*part| part.deinit(gpa);
                if (t.parts.len > 0) gpa.free(t.parts);
            },
        }
        message.* = .{
            .skill = .{
                .title = owned_title,
                .body = owned_body,
                .expanded = false,
            },
        };
    }

    fn applySkillPreview(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        tool_index: u32,
        skill_name: []const u8,
    ) !bool {
        const title = try std.fmt.allocPrint(gpa, "[SKILL] {s}", .{skill_name});
        defer gpa.free(title);

        const was_awaiting = self.awaitingOutput();
        var visible_change = false;
        if (self.toolTranscriptIndex(tool_index)) |index_abs| {
            if (transcript.sliceIndex(index_abs)) |slice| {
                const m = transcript.messages.items[slice].mirror();
                visible_change = m.kind != .skill or !std.mem.eql(u8, m.title, title);
                if (visible_change) try setSkillMessage(gpa, transcript, index_abs, title);
            } else {
                // Preview row evicted: recreate it (#823).
                const slice_idx = try transcript.append(gpa, .skill, title, "");
                try self.putToolTranscriptIndex(gpa, tool_index, transcript.absoluteIndex(slice_idx));
                visible_change = true;
            }
        } else {
            const slice_idx = try transcript.append(gpa, .skill, title, "");
            try self.putToolTranscriptIndex(gpa, tool_index, transcript.absoluteIndex(slice_idx));
            visible_change = true;
        }
        self.tool_seen_in_response = true;
        self.agent_index = null;
        return was_awaiting or visible_change;
    }

    fn finishTool(
        self: *TurnView,
        gpa: std.mem.Allocator,
        transcript: *transcript_mod.Transcript,
        tool: agent_mod.Agent.Event.ToolCallFinished,
    ) !bool {
        const policy = tool_policy.forName(tool.name);
        const existing_index = self.toolTranscriptIndex(tool.index);
        if (std.mem.eql(u8, tool.name, "skill")) {
            const target_index = if (existing_index) |idx_abs| idx: {
                if (transcript.sliceIndex(idx_abs)) |idx| {
                    if (transcript.messages.items[idx] != .skill) {
                        const skill_name = if (tool.display_expanded_label) |exp|
                            (if (std.mem.startsWith(u8, exp, "skill: ")) exp[7..] else exp)
                        else
                            (if (std.mem.startsWith(u8, tool.display_label, "Read ") and std.mem.endsWith(u8, tool.display_label, " skill"))
                                tool.display_label[5 .. tool.display_label.len - 6]
                            else
                                tool.display_label);
                        const title = try std.fmt.allocPrint(gpa, "[SKILL] {s}", .{skill_name});
                        defer gpa.free(title);
                        try setSkillMessage(gpa, transcript, idx_abs, title);
                    }
                }
                break :idx idx_abs;
            } else idx: {
                const skill_name = if (tool.display_expanded_label) |exp|
                    (if (std.mem.startsWith(u8, exp, "skill: ")) exp[7..] else exp)
                else
                    (if (std.mem.startsWith(u8, tool.display_label, "Read ") and std.mem.endsWith(u8, tool.display_label, " skill"))
                        tool.display_label[5 .. tool.display_label.len - 6]
                    else
                        tool.display_label);
                const title = try std.fmt.allocPrint(gpa, "[SKILL] {s}", .{skill_name});
                defer gpa.free(title);
                const created_slice = try transcript.append(gpa, .skill, title, "");
                const created = transcript.absoluteIndex(created_slice);
                try self.putToolTranscriptIndex(gpa, tool.index, created);
                break :idx created;
            };
            try transcript.finishSkill(gpa, target_index, tool.display_body, tool.failed);
            self.tool_seen_in_response = true;
            self.agent_index = null;
            return true;
        }
        if (existing_index) |index_abs| {
            if (transcript.sliceIndex(index_abs)) |slice| {
                if (transcript.messages.items[slice].mirror().kind == .skill) {
                    try transcript.finishSkill(gpa, index_abs, tool.display_body, tool.failed);
                    self.tool_seen_in_response = true;
                    self.agent_index = null;
                    return true;
                }
            }
        }
        const index = if (existing_index) |index_abs| index_abs else index: {
            const created_slice = try transcript.startTool(gpa, tool.display_label);
            const created = transcript.absoluteIndex(created_slice);
            try transcript.updateToolExpanded(gpa, created, tool.display_label, tool.display_expanded_label);
            try self.putToolTranscriptIndex(gpa, tool.index, created);
            break :index created;
        };
        const index_slice = transcript.sliceIndex(index) orelse {
            // The tool row was evicted before finishing; nothing to patch.
            self.tool_seen_in_response = true;
            self.agent_index = null;
            return true;
        };

        const visible_before = toolFinishVisibleChange(transcript, @intCast(index_slice), tool.display_label);
        const was_expanded = transcript.messages.items[index_slice].mirror().expanded;
        const was_running = transcript.messages.items[index_slice].mirror().tool_running;
        // M4: compute the render before finishTool — it now consumes it. A diff
        // body keeps diff rendering; a plain body gets JSON/text classification.
        const is_diff = tool.display_kind == .diff;
        const render: transcript_mod.Render = if (is_diff) .diff else policy.render;
        try transcript.updateToolExpanded(gpa, index, tool.display_label, tool.display_expanded_label);
        try transcript.finishTool(gpa, index, tool.display_body, tool.stderr, tool.failed, render, tool.duration_ms, tool.exit_code);
        const expand = policy.expand_by_default or is_diff;
        transcript.setExpanded(index, expand);
        var final_index = index;
        if (!expand) {
            if (try transcript.mergeConsecutiveTool(gpa, index)) |merged_slice| {
                const merged_abs = transcript.absoluteIndex(merged_slice);
                if (tool.index < self.tool_indexes.items.len) {
                    self.tool_indexes.items[tool.index] = merged_abs;
                }
                final_index = merged_abs;
            }
        }
        selectGeneratedMessage(transcript, final_index);
        self.tool_seen_in_response = true;
        self.agent_index = null;
        return existing_index == null or was_running or visible_before or expand != was_expanded;
    }

    fn selectGeneratedMessage(transcript: *transcript_mod.Transcript, index: u64) void {
        const slice = transcript.sliceIndex(index) orelse return;
        if (transcript.selected) |selected| {
            if (selected != slice) return;
        }
        transcript.select(@intCast(slice));
    }

    fn toolFinishVisibleChange(transcript: *const transcript_mod.Transcript, index: u32, command: []const u8) bool {
        if (index >= transcript.messages.items.len) return true;
        const message = transcript.messages.items[index];
        if (message != .tool) return true;
        if (message.tool.expanded) return true;
        return !toolTitleMatchesCommand(message.tool.title, command);
    }

    fn toolTranscriptIndex(self: *const TurnView, tool_index: u32) ?u64 {
        if (tool_index >= self.tool_indexes.items.len) return null;
        return self.tool_indexes.items[tool_index];
    }

    fn skillNameFromBashRead(gpa: std.mem.Allocator, arguments: []const u8) !?[]u8 {
        const JsonArgs = struct {
            command: ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSlice(JsonArgs, gpa, arguments, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        const command = parsed.value.command orelse return null;
        if (!commandReadsSkill(command)) return null;
        const name = skillNameFromCommand(command) orelse return null;
        return try gpa.dupe(u8, name);
    }

    fn commandReadsSkill(command: []const u8) bool {
        // Verb-agnostic (TD-13): any read tool qualifies; the filename
        // boundary check in `skillNameFromCommand` handles the false positive.
        if (std.mem.indexOf(u8, command, ".agents/") == null) return false;
        return std.mem.indexOf(u8, command, "/SKILL.md") != null;
    }

    fn skillNameFromCommand(command: []const u8) ?[]const u8 {
        const skill_suffix = "/SKILL.md";
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, command, search_from, skill_suffix)) |suffix_start| {
            const after = suffix_start + skill_suffix.len;
            const boundary = after >= command.len or isSkillPathBoundary(command[after]);
            if (boundary) {
                var name_start = suffix_start;
                while (name_start > 0) {
                    const byte = command[name_start - 1];
                    if (byte == '/' or byte == '\'' or byte == '"' or std.ascii.isWhitespace(byte)) break;
                    name_start -= 1;
                }
                const name = command[name_start..suffix_start];
                if (name.len > 0 and std.mem.indexOfScalar(u8, name, '/') == null) return name;
            }
            search_from = suffix_start + 1;
        }
        return null;
    }

    fn isSkillPathBoundary(byte: u8) bool {
        return byte == ' ' or byte == '\t' or byte == '\'' or byte == '"' or
            byte == ';' or byte == '|' or byte == '&' or byte == ')' or byte == '\n';
    }

    fn putToolTranscriptIndex(
        self: *TurnView,
        gpa: std.mem.Allocator,
        tool_index: u32,
        transcript_index: u64,
    ) !void {
        while (self.tool_indexes.items.len <= tool_index) {
            try self.tool_indexes.append(gpa, null);
        }
        self.tool_indexes.items[tool_index] = transcript_index;
    }
};

fn toolDisplayMatches(message: transcript_mod.Message, display: tools_mod.ToolDisplay) bool {
    if (message != .tool) return false;
    if (!toolTitleMatchesText(message.tool.title, display.label)) return false;
    if (display.expanded_label) |label| {
        const title = message.tool.expanded_title orelse return false;
        return toolTitleMatchesText(title, label);
    }
    return message.tool.expanded_title == null;
}

fn toolTitleMatchesCommand(title: []const u8, command: []const u8) bool {
    return toolTitleMatchesText(title, command);
}

fn toolTitleMatchesText(title: []const u8, text: []const u8) bool {
    const prefix = "🛠  ";
    return std.mem.startsWith(u8, title, prefix) and std.mem.eql(u8, title[prefix.len..], text);
}

test "skill tool invocation renders skill row on both Windows and POSIX" {
    const gpa = std.testing.allocator;
    var view: TurnView = .{};
    defer view.deinit(gpa);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const changed = try view.applyToolPreview(gpa, &transcript, .{
        .index = 0,
        .name = "skill",
        .arguments = "{\"name\":\"tigerstyle\"}",
    });

    try std.testing.expect(changed);
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    try std.testing.expectEqual(transcript_mod.MessageKind.skill, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("[SKILL] tigerstyle", transcript.messages.items[0].mirror().title);

    const finished = try view.applyToolFinished(gpa, &transcript, .{
        .index = 0,
        .name = "skill",
        .display_label = "Read tigerstyle skill",
        .display_expanded_label = "skill: tigerstyle",
        .display_body = "# Tigerstyle Guidelines",
    });
    try std.testing.expect(finished);
    try std.testing.expectEqualStrings("# Tigerstyle Guidelines", transcript.messages.items[0].mirror().body);
    try std.testing.expect(!transcript.messages.items[0].mirror().expanded);
    transcript.toggleSelected();
    try std.testing.expect(transcript.messages.items[0].mirror().expanded);
}

test "skill tool finished converts existing generic tool row into skill card" {
    const gpa = std.testing.allocator;
    var view: TurnView = .{};
    defer view.deinit(gpa);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    // Simulate preview as a generic tool before full JSON parsed
    const idx = try transcript.startTool(gpa, "skill");
    try view.putToolTranscriptIndex(gpa, 0, idx);

    const finished = try view.applyToolFinished(gpa, &transcript, .{
        .index = 0,
        .name = "skill",
        .display_label = "Read tigerstyle skill",
        .display_expanded_label = "skill: tigerstyle",
        .display_body = "# Tigerstyle Guidelines",
    });
    try std.testing.expect(finished);
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    try std.testing.expectEqual(transcript_mod.MessageKind.skill, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("[SKILL] tigerstyle", transcript.messages.items[0].mirror().title);
    try std.testing.expectEqualStrings("# Tigerstyle Guidelines", transcript.messages.items[0].mirror().body);
}

test "bash read of skill renders skill row" {
    // The skill-preview branch is deliberately gated to bash hosts
    // (`applyToolPreview` fires it only when `!os.is_windows`); on Windows the
    // host shell is pwsh and a `bash` skill read falls through to the generic
    // tool display, so this rendering assertion is POSIX-only.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var view: TurnView = .{};
    defer view.deinit(gpa);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const changed = try view.applyToolPreview(gpa, &transcript, .{
        .index = 0,
        .name = "bash",
        .arguments = "{\"command\":\"cat .agents/skills/tigerstyle/SKILL.md\",\"description\":\"Read the tigerstyle skill instructions\"}",
    });

    try std.testing.expect(changed);
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    try std.testing.expectEqual(transcript_mod.MessageKind.skill, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("[SKILL] tigerstyle", transcript.messages.items[0].mirror().title);

    const finished = try view.applyToolFinished(gpa, &transcript, .{
        .index = 0,
        .name = "bash",
        .display_label = "Read the tigerstyle skill instructions",
        .display_expanded_label = "cat .agents/skills/tigerstyle/SKILL.md",
        .display_body = "skill file contents",
    });
    try std.testing.expect(finished);
    try std.testing.expectEqualStrings("skill file contents", transcript.messages.items[0].mirror().body);
    try std.testing.expect(!transcript.messages.items[0].mirror().expanded);
    transcript.toggleSelected();
    try std.testing.expect(transcript.messages.items[0].mirror().expanded);
}

test "bash skill detection uses command, not reason" {
    const gpa = std.testing.allocator;
    const skill_name = try TurnView.skillNameFromBashRead(gpa, "{\"command\":\"cat .agents/skills/tigerstyle/SKILL.md\",\"description\":\"Read the skill file\"}");
    defer if (skill_name) |name| gpa.free(name);
    try std.testing.expectEqualStrings("tigerstyle", skill_name.?);
}

test "head read of skill renders skill row" {
    const gpa = std.testing.allocator;
    const skill_name = try TurnView.skillNameFromBashRead(gpa, "{\"command\":\"head -50 .agents/skills/tigerstyle/SKILL.md\"}");
    defer if (skill_name) |name| gpa.free(name);
    try std.testing.expectEqualStrings("tigerstyle", skill_name.?);
}

test "SKILL.md.bak does not render skill row" {
    const gpa = std.testing.allocator;
    const skill_name = try TurnView.skillNameFromBashRead(gpa, "{\"command\":\"cat .agents/skills/tigerstyle/SKILL.md.bak\"}");
    defer if (skill_name) |name| gpa.free(name);
    try std.testing.expect(skill_name == null);
}

test "turn view streams content into transcript" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    turn_view.awaitModel();
    try std.testing.expect(turn_view.activity == .awaiting_model);

    try std.testing.expect(try turn_view.apply(gpa, &transcript, .{ .response_delta = "hello" }));
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    try std.testing.expectEqualStrings("hello", transcript.messages.items[0].mirror().body);
    try std.testing.expect(turn_view.activity == .writing_response);
    try std.testing.expectEqual(@as(u64, 0), turn_view.activity.writing_response);
}

test "history compacted appends a white info notice, not a red error" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    try std.testing.expect(try turn_view.apply(gpa, &transcript, .{
        .history_compacted = .{ .tokens_before = 90_000, .tokens_after = 20_000 },
    }));
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    // Neutral `.info` (white), distinct from `.notice` (red error).
    try std.testing.expectEqual(transcript_mod.MessageKind.info, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("compacted context ~90000 -> ~20000 tokens", transcript.messages.items[0].mirror().body);
}

test "tool budget exhausted appends a budget notice row carrying the limit" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    try std.testing.expect(try turn_view.apply(gpa, &transcript, .{ .tool_budget_exhausted = 40 }));
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    // Amber attention row (`.notice`) — the stop needs user action, unlike
    // the neutral compaction `.info`.
    try std.testing.expectEqual(transcript_mod.MessageKind.notice, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("budget", transcript.messages.items[0].mirror().title);
    try std.testing.expectEqualStrings(
        "tool-call budget reached (40 calls) — turn stopped early; send a message to continue",
        transcript.messages.items[0].mirror().body,
    );
}

test "length cut appends an output notice row for both variants" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    try std.testing.expect(try turn_view.apply(gpa, &transcript, .{ .length_cut = .auto_continued }));
    try std.testing.expect(try turn_view.apply(gpa, &transcript, .{ .length_cut = .stopped }));
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.items.len);
    // Amber attention rows (`.notice`) like the budget notice — the stopped
    // variant needs user action; the auto-continuing one keeps the user
    // informed that the turn is still running on an extra request.
    try std.testing.expectEqual(transcript_mod.MessageKind.notice, transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("output", transcript.messages.items[0].mirror().title);
    try std.testing.expectEqualStrings("model output hit the token limit — continuing automatically", transcript.messages.items[0].mirror().body);
    try std.testing.expectEqual(transcript_mod.MessageKind.notice, transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("output", transcript.messages.items[1].mirror().title);
    try std.testing.expectEqualStrings("model output hit the token limit — turn ended early; send a message to continue", transcript.messages.items[1].mirror().body);
}

test "formatProgressLabel shows phase, elapsed, and cancel hint" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Contacting model · 14s · esc to cancel",
        TurnView.formatProgressLabel(&buf, .awaiting_model, 14_000, false),
    );
    try std.testing.expectEqualStrings(
        "Running tools · 1m05s · esc to cancel",
        TurnView.formatProgressLabel(&buf, .calling_tools, 65_000, false),
    );
    try std.testing.expectEqualStrings(
        "Generating · 20s · stalled · esc to cancel",
        TurnView.formatProgressLabel(&buf, .{ .writing_response = 0 }, 20_000, true),
    );
    // Negative (clock skew) clamps to zero.
    try std.testing.expectEqualStrings(
        "Working · 0s · esc to cancel",
        TurnView.formatProgressLabel(&buf, .idle, -5, false),
    );
}

test "streaming deltas keep targeting the right row after front eviction (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    // Fill to the cap so the next append triggers a batch eviction.
    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "old{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    _ = try turn_view.apply(gpa, &transcript, .{ .response_delta = "streamed " });
    // The eviction dropped old0..old2; the streaming row is absolute 8.
    try std.testing.expectEqual(@as(u64, 8), turn_view.agent_index.?);
    try std.testing.expectEqual(@as(u64, 3), transcript.base_index);

    _ = try turn_view.apply(gpa, &transcript, .{ .response_delta = "tail" });
    const slice = transcript.sliceIndex(turn_view.agent_index.?).?;
    try std.testing.expectEqualStrings("streamed tail", transcript.messages.items[slice].mirror().body);

    // Thinking deltas follow the same absolute addressing.
    _ = try turn_view.apply(gpa, &transcript, .{ .thinking_delta = "hmm " });
    _ = try turn_view.apply(gpa, &transcript, .{ .thinking_delta = "more" });
    const tslice = transcript.sliceIndex(turn_view.thinking_index.?).?;
    try std.testing.expectEqualStrings("hmm more", transcript.messages.items[tslice].mirror().body);
}

test "streaming row evicted mid-turn is recreated for later deltas (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    // Stream one agent row, then push it out with unrelated appends
    // (a long turn with interleaved tool/notice rows).
    _ = try turn_view.apply(gpa, &transcript, .{ .response_delta = "early " });
    const evicted_abs = turn_view.agent_index.?;
    for (0..9) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "filler{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.sliceIndex(evicted_abs) == null);

    // The next delta must land on a FRESH row, not vanish into the void:
    // agent_index is repointed and the tail text is present verbatim.
    _ = try turn_view.apply(gpa, &transcript, .{ .response_delta = "late" });
    try std.testing.expect(turn_view.agent_index.? != evicted_abs);
    const slice = transcript.sliceIndex(turn_view.agent_index.?).?;
    try std.testing.expectEqualStrings("late", transcript.messages.items[slice].mirror().body);

    // Same for thinking deltas.
    _ = try turn_view.apply(gpa, &transcript, .{ .thinking_delta = "hmm " });
    const evicted_think = turn_view.thinking_index.?;
    for (0..9) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "more{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.sliceIndex(evicted_think) == null);
    _ = try turn_view.apply(gpa, &transcript, .{ .thinking_delta = "again" });
    try std.testing.expect(turn_view.thinking_index.? != evicted_think);
    const tslice = transcript.sliceIndex(turn_view.thinking_index.?).?;
    try std.testing.expectEqualStrings("again", transcript.messages.items[tslice].mirror().body);
}

test "tool preview recreates its row after eviction (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    const preview: ai.ToolDelta = .{
        .index = 3,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    };
    _ = try turn_view.apply(gpa, &transcript, .{ .tool_delta = preview });
    const evicted_abs = turn_view.toolTranscriptIndex(3).?;
    for (0..9) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "filler{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.sliceIndex(evicted_abs) == null);

    // A repeat preview for the same tool must recreate the row (the old
    // code returned false forever, so ToolCallFinished later found nothing).
    _ = try turn_view.apply(gpa, &transcript, .{ .tool_delta = preview });
    const recreated_abs = turn_view.toolTranscriptIndex(3).?;
    try std.testing.expect(recreated_abs != evicted_abs);
    const slice = transcript.sliceIndex(recreated_abs).?;
    try std.testing.expect(transcript.messages.items[slice].kind() == .tool);
}

test "skill preview recreates its row after eviction (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    const preview: ai.ToolDelta = .{
        .index = 5,
        .name = "skill",
        .arguments = "{\"name\":\"demo\"}",
    };
    _ = try turn_view.apply(gpa, &transcript, .{ .tool_delta = preview });
    const evicted_abs = turn_view.toolTranscriptIndex(5).?;
    for (0..9) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "filler{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.sliceIndex(evicted_abs) == null);

    _ = try turn_view.apply(gpa, &transcript, .{ .tool_delta = preview });
    const recreated_abs = turn_view.toolTranscriptIndex(5).?;
    try std.testing.expect(recreated_abs != evicted_abs);
    const slice = transcript.sliceIndex(recreated_abs).?;
    try std.testing.expect(transcript.messages.items[slice].kind() == .skill);
}

test "content delta across eviction does not restore a stale slice selection (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    var turn_view: TurnView = .{};
    defer turn_view.deinit(gpa);

    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "row{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    // Simulate a tool having been seen this response, so applyContentDelta
    // takes the restore-selected branch; select the OLDEST retained row.
    turn_view.tool_seen_in_response = true;
    turn_view.agent_index = transcript.absoluteIndex(0);
    transcript.select(0);
    const selected_before_abs = transcript.absoluteIndex(transcript.selected.?);
    try std.testing.expectEqual(@as(u64, 0), selected_before_abs);

    // This append evicts the front (including the selected row) and the
    // eviction re-bases selection to the first retained selectable row.
    _ = try turn_view.apply(gpa, &transcript, .{ .response_delta = "burst" });
    // The restore must NOT resurrect the stale slice index: selection must
    // still point at a retained row at or after the eviction frontier.
    const sel = transcript.selected.?;
    try std.testing.expect(transcript.absoluteIndex(sel) >= transcript.base_index);
    try std.testing.expect(sel < transcript.messages.items.len);
}
