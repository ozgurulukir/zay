//! SSE streaming parser for OpenAI-compatible chat completions.
//!
//! Extracted from openai_compatible.zig. Pure parsing logic: consumes SSE
//! data lines via `stream_part.Source`, accumulates content/reasoning/tool-call
//! deltas through a `std.json.Scanner`, and emits observer callbacks. No HTTP,
//! no Client state — just the wire format → `ai.Turn` projection.

const std = @import("std");
const log = std.log.scoped(.ai);

const ai = @import("../ai.zig");
const stream_part = @import("stream_part.zig");
const tool_call_args = @import("tool_call_args.zig");

const Scanner = std.json.Scanner;

const TextRange = struct { start: usize, end: usize };
const Part = union(enum) {
    text: TextRange,
    reasoning: TextRange,
    tool_call: u32,
};

/// Hard upper bound for fixed-size remap/index arrays in ToolCallStream
/// and ChunkChange. The runtime-configurable gate is `max_parallel_tool_calls`
/// in ai.Config (default 16); this cap just sizes the stack arrays.
pub const tool_call_array_cap: u32 = 64;

/// A provider (intern-ai/internlm gateway) was observed splitting ONE tool call
/// across two `tool_calls` array entries: the first streams name+id with NO
/// arguments payload, the second carries a bare `arguments` string under a
/// DIFFERENT index (e.g. `index:2` after `index:0`). Rejoining them at
/// assembly time recovers the call.
fn joinSeveredArguments(builders: *std.ArrayList(ToolCallBuilder), gpa: std.mem.Allocator) !void {
    for (builders.items, 0..) |*call, i| {
        // A call that never received executable arguments may have its payload
        // living in a later bare-arguments builder.
        if (tool_call_args.argumentsAreExecutable(call.arguments.items)) continue;
        for (builders.items[(i + 1)..], 0..) |*orphan, k| {
            const j = i + 1 + k;
            if (orphan.name.items.len > 0 or orphan.id.items.len > 0) continue;
            if (orphan.arguments.items.len == 0) continue;
            log.info("readStream.joinSeveredArguments call[{d}] <- args from orphan[{d}] ({d} bytes)", .{ i, j, orphan.arguments.items.len });
            try call.arguments.appendSlice(gpa, orphan.arguments.items);
            orphan.arguments.clearRetainingCapacity();
            break;
        }
    }
}
const ToolCallBuilder = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *ToolCallBuilder, gpa: std.mem.Allocator) void {
        self.id.deinit(gpa);
        self.name.deinit(gpa);
        self.arguments.deinit(gpa);
        self.* = undefined;
    }

    /// Finalise the accumulated chunks into a canonical `ai.ToolCall`.
    /// When the server omitted an id, synthesise one from `tool_call_seq`
    /// — the agent never sees an empty id.
    /// Arguments are sanitised (markdown fences stripped, empty → "{}")
    /// so downstream consumers (executor, display) always see valid JSON.
    fn toToolCall(self: *ToolCallBuilder, gpa: std.mem.Allocator, id_seq: *u64) !ai.ToolCall {
        const id = if (self.id.items.len > 0)
            try self.id.toOwnedSlice(gpa)
        else
            try tool_call_args.mintSyntheticCallId(gpa, id_seq);
        errdefer gpa.free(id);

        const raw_args = try self.arguments.toOwnedSlice(gpa);
        const sanitized = tool_call_args.sanitizeToolArguments(raw_args);
        const arguments = if (sanitized.ptr == raw_args.ptr and sanitized.len == raw_args.len)
            raw_args
        else blk: {
            errdefer gpa.free(raw_args);
            const duped = try gpa.dupe(u8, sanitized);
            gpa.free(raw_args);
            break :blk duped;
        };
        errdefer gpa.free(arguments);

        const name = try self.name.toOwnedSlice(gpa);
        return .{
            .call_id = .{ .value = id },
            .name = name,
            .arguments = arguments,
        };
    }
};

/// Streaming tool-call accumulator with logical-to-physical index remapping.
///
/// Some OpenAI-compatible providers reuse `index: 0` for parallel tool calls
/// instead of incrementing the index per call. This struct detects that by
/// comparing tool-call IDs — which are always unique — and forks a new
/// physical builder slot when a collision is found. Subsequent argument
/// deltas (which carry no ID) route through the remap to the correct slot.
pub const ToolCallStream = struct {
    builders: std.ArrayList(ToolCallBuilder) = .empty,
    /// Ordered references into the text buffers and tool builders. The same
    /// sequence drives live callbacks and completed-turn assembly.
    parts: std.ArrayList(Part) = .empty,
    remapped_slot: [tool_call_array_cap]u32 = @splat(0),
    is_remapped: [tool_call_array_cap]bool = @splat(false),
    /// Runtime-configurable upper bound on parallel tool calls (from
    /// ai.Config.max_parallel_tool_calls). Indices at or above this
    /// are dropped rather than executed so the remaining calls can still
    /// complete the turn. The hard `tool_call_array_cap` still aborts if it
    /// would overflow the fixed remap arrays.
    limits: stream_part.StreamLimits = .{},
    response_policy: ai.response_policy.Policy = .{},
    /// Number of tool-call deltas dropped because their logical index was
    /// at or above `max_calls`. Surfaced at the end of the stream so the
    /// caller can decide whether to inform the model.
    dropped: u32 = 0,
    /// Tool calls dropped because their arguments payload was severed by the
    /// provider (name+id arrived, no argument bytes streamed). Surfaced to the
    /// caller so the model can be told to retry — distinct from dropped,
    /// which counts parallel-call-cap overflows.
    truncated: u32 = 0,

    fn physicalSlot(self: *const ToolCallStream, logical: u32) u32 {
        return if (self.is_remapped[logical]) self.remapped_slot[logical] else logical;
    }

    pub fn deinit(self: *ToolCallStream, gpa: std.mem.Allocator) void {
        self.parts.deinit(gpa);
        for (self.builders.items) |*b| b.deinit(gpa);
        self.builders.deinit(gpa);
    }
};

/// Uniform stream-adapter entry name for the transport (alias of `readStream`).
pub const run = readStream;
pub fn readStream(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    observer: anytype,
    env: stream_part.StreamEnv,
) !ai.Turn {
    // Root of the observer seam: the concrete observer type is fixed
    // here, so `applyChunkCallbacks` stays `anytype` without re-validating
    // (see ai.validateStreamObserver).
    comptime ai.validateStreamObserver(@TypeOf(observer));
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    // Pre-size the body buffers from the first delta as a sizing hint, so long
    // generations (100s of KB) don't realloc repeatedly during the stream.
    // `appendStringValue` grew the ArrayList on that first delta, so the flags
    // (not `capacity == 0`) are the reliable one-shot signal.
    var content_sized: bool = false;
    var reasoning_sized: bool = false;
    var stream: ToolCallStream = .{ .limits = env.limits, .response_policy = env.response_policy };
    defer stream.deinit(gpa);

    // Parse and apply each chunk inline (rather than via `processStreamChunk`)
    // so the final usage-only chunk's `change.usage` reaches the Turn. The
    // server emits at most one usage chunk; the last one observed wins.
    var usage: ?ai.Usage = null;
    // Same last-wins accumulation for the terminal `finish_reason`.
    var finish_reason: ?ai.FinishReason = null;
    var source: stream_part.Source = .{ .reader = reader };
    defer source.deinit(gpa);
    while (try source.next(gpa)) |data| {
        defer gpa.free(data);
        const change = try parseStreamChunk(gpa, data, &content, &reasoning, &stream);
        if (change.usage) |chunk_usage| usage = chunk_usage;
        if (change.finish_reason) |chunk_finish| finish_reason = chunk_finish;
        if (!content_sized and content.items.len > 0) {
            try content.ensureTotalCapacity(gpa, content.items.len * 4);
            content_sized = true;
        }
        if (!reasoning_sized and reasoning.items.len > 0) {
            try reasoning.ensureTotalCapacity(gpa, reasoning.items.len * 4);
            reasoning_sized = true;
        }
        try applyChunkCallbacks(change, content.items, reasoning.items, &stream, observer);
    }

    try joinSeveredArguments(&stream.builders, gpa);
    var blocks: std.ArrayList(ai.ContentBlock) = .empty;
    errdefer {
        for (blocks.items) |*block| block.deinit(gpa);
        blocks.deinit(gpa);
    }
    var retained_calls: [tool_call_array_cap]bool = @splat(false);
    for (stream.builders.items, 0..) |*builder, i| {
        if (builder.name.items.len == 0) {
            // A builder that streamed an id or arguments but never a name is
            // a provider truncation/shape bug (the tool_call section was
            // severed mid-flight). Skipping it silently turned the turn into
            // a text-only message that looked complete — make it visible.
            if (builder.id.items.len > 0 or builder.arguments.items.len > 0) {
                log.warn(
                    "readStream.nameless_tool_call_dropped builder[{d}] id_len={d} args_len={d} model={s} — tool_call section likely truncated by the provider",
                    .{ i, builder.id.items.len, builder.arguments.items.len, stream.limits.model_label },
                );
            }
            continue;
        }
        // A named builder whose arguments never arrived as a complete JSON
        // object is the provider-truncation signature (intern-ai/internlm
        // gateway severs the tool_call section: name+id stream, the arguments
        // payload either never arrives or is cut mid-JSON). Emitting it would
        // dispatch a bare `{}` call and loop forever — drop it like the
        // nameless path and surface the count to the caller so the model can
        // be told its arguments were severed.
        if (!tool_call_args.argumentsAreExecutable(builder.arguments.items)) {
            log.warn(
                "readStream.truncated_tool_call_dropped builder[{d}] name={s} id_len={d} model={s} — tool_call section likely truncated by the provider (no arguments streamed)",
                .{ i, builder.name.items, builder.id.items.len, stream.limits.model_label },
            );
            stream.truncated += 1;
            continue;
        }
        log.info(
            "readStream.builder[{d}] name={s} id_len={d} args_len={d}",
            .{ i, builder.name.items, builder.id.items.len, builder.arguments.items.len },
        );
        retained_calls[i] = true;
    }
    for (stream.parts.items) |part| {
        switch (part) {
            .text => |range| try appendTextBlock(gpa, &blocks, .text, content.items[range.start..range.end]),
            .reasoning => |range| try appendTextBlock(gpa, &blocks, .reasoning, reasoning.items[range.start..range.end]),
            .tool_call => |index| {
                if (!retained_calls[index]) continue;
                try blocks.ensureUnusedCapacity(gpa, 1);
                blocks.appendAssumeCapacity(.{ .tool_call = try stream.builders.items[index].toToolCall(gpa, env.id_seq) });
                retained_calls[index] = false;
            },
        }
    }
    if (stream.dropped > 0) {
        log.warn("readStream.dropped dropped={d} max_calls={d} model={s}", .{ stream.dropped, stream.limits.max_parallel_calls, stream.limits.model_label });
    }
    log.info("readStream.done content_len={d} reasoning_len={d} blocks={d} finish_reason={s}", .{ content.items.len, reasoning.items.len, blocks.items.len, if (finish_reason) |f| @tagName(f) else "none" });
    return .{ .assistant = .{ .assistant = .{ .content = try blocks.toOwnedSlice(gpa) } }, .usage = usage, .finish_reason = finish_reason, .tool_calls_truncated = stream.truncated };
}

fn appendTextBlock(gpa: std.mem.Allocator, blocks: *std.ArrayList(ai.ContentBlock), kind: ai.response_policy.TextKind, bytes: []const u8) !void {
    std.debug.assert(kind != .ignore);
    if (blocks.items.len > 0) {
        const last = &blocks.items[blocks.items.len - 1];
        const target: ?*[]u8 = switch (last.*) {
            .text => if (kind == .text) &last.text.text else null,
            .reasoning => if (kind == .reasoning) &last.reasoning.text else null,
            else => null,
        };
        if (target) |text| {
            const old_len = text.*.len;
            text.* = try gpa.realloc(text.*, old_len + bytes.len);
            @memcpy(text.*[old_len..], bytes);
            return;
        }
    }
    try blocks.ensureUnusedCapacity(gpa, 1);
    const text = try gpa.dupe(u8, bytes);
    blocks.appendAssumeCapacity(switch (kind) {
        .text => .{ .text = .{ .text = text } },
        .reasoning => .{ .reasoning = .{ .text = text } },
        .ignore => unreachable,
    });
}

pub const ChunkChange = struct {
    parts_start: usize = 0,
    content_start: ?u32 = null,
    reasoning_start: ?u32 = null,
    tool_call_indexes: [tool_call_array_cap]u32 = @splat(0),
    tool_call_count: u32 = 0,
    /// Token usage when this chunk was the final usage-only chunk; otherwise
    /// null. Does not affect `empty()` — a usage chunk emits no callbacks.
    usage: ?ai.Usage = null,
    /// Terminal `finish_reason` when this chunk carried one (non-final
    /// chunks stream `"finish_reason": null`). Does not affect `empty()`,
    /// mirroring `usage`: terminal metadata emits no callbacks.
    finish_reason: ?ai.FinishReason = null,

    pub fn empty(self: *const ChunkChange) bool {
        if (self.content_start != null) return false;
        if (self.reasoning_start != null) return false;
        if (self.tool_call_count > 0) return false;
        return true;
    }

    fn recordToolCall(self: *ChunkChange, index: u32) !void {
        for (self.tool_call_indexes[0..self.tool_call_count]) |existing| {
            if (existing == index) return;
        }
        if (self.tool_call_count >= tool_call_array_cap) return error.TooManyToolCalls;
        self.tool_call_indexes[self.tool_call_count] = index;
        self.tool_call_count += 1;
    }
};

fn applyChunkCallbacks(
    change: ChunkChange,
    content: []const u8,
    reasoning: []const u8,
    stream: *const ToolCallStream,
    observer: anytype,
) !void {
    for (stream.parts.items[change.parts_start..]) |part| {
        switch (part) {
            .text => |range| try observer.on_content(observer.ctx, content[range.start..range.end]),
            .reasoning => |range| try observer.on_reasoning(observer.ctx, reasoning[range.start..range.end]),
            .tool_call => |index| {
                const builder = &stream.builders.items[index];
                try observer.on_tool_delta(observer.ctx, .{ .index = index, .name = builder.name.items, .arguments = builder.arguments.items });
            },
        }
    }
    if (change.empty()) return;
    try observer.on_delta_end(observer.ctx);
}

pub fn processStreamChunk(
    gpa: std.mem.Allocator,
    data: []const u8,
    content: *std.ArrayList(u8),
    reasoning: *std.ArrayList(u8),
    stream: *ToolCallStream,
    observer: anytype,
) !void {
    const change = try parseStreamChunk(gpa, data, content, reasoning, stream);
    try applyChunkCallbacks(change, content.items, reasoning.items, stream, observer);
}

pub fn parseStreamChunk(
    gpa: std.mem.Allocator,
    data: []const u8,
    content: *std.ArrayList(u8),
    reasoning: *std.ArrayList(u8),
    stream: *ToolCallStream,
) !ChunkChange {
    // Empty payloads carry no chunk (keep-alive lines). Return early rather than
    // feeding the scanner an empty document.
    if (data.len == 0) return .{ .parts_start = stream.parts.items.len };

    var scanner = Scanner.initCompleteInput(gpa, data);
    defer scanner.deinit();

    var change: ChunkChange = .{ .parts_start = stream.parts.items.len };
    try expectObjectBegin(&scanner);
    while (try nextObjectKey(&scanner)) |key| {
        if (std.mem.eql(u8, key, "choices")) {
            try parseChoicesArray(gpa, &scanner, content, reasoning, stream, &change);
        } else if (std.mem.eql(u8, key, "usage")) {
            try parseUsageValue(&scanner, &change.usage);
        } else {
            try skipScannerValue(&scanner);
        }
    }
    return change;
}

/// Parse the chat-completions `usage` value. Content chunks carry `usage:null`
/// (consumed and ignored); the final usage-only chunk carries the object.
fn parseUsageValue(scanner: *Scanner, usage: *?ai.Usage) !void {
    const peeked = try scanner.peekNextTokenType();
    if (peeked == .null) {
        _ = try scanner.next();
        return;
    }
    usage.* = try parseUsageObject(scanner);
}

/// Parse the chat-completions usage object. Captures the top-level totals
/// plus the optional `*_tokens_details` sub-objects (cached input tokens and
/// reasoning output tokens), mirroring the Responses API parser so both wire
/// dialects populate `ai.Usage` consistently.
fn parseUsageObject(scanner: *Scanner) !ai.Usage {
    try expectObjectBegin(scanner);
    var input_tokens: i64 = 0;
    var output_tokens: i64 = 0;
    var total_tokens: i64 = 0;
    var cached_input_tokens: i64 = 0;
    var reasoning_tokens: i64 = 0;
    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, "prompt_tokens")) {
            input_tokens = try nextInteger(scanner);
        } else if (std.mem.eql(u8, key, "completion_tokens")) {
            output_tokens = try nextInteger(scanner);
        } else if (std.mem.eql(u8, key, "total_tokens")) {
            total_tokens = try nextInteger(scanner);
        } else if (std.mem.eql(u8, key, "prompt_tokens_details")) {
            cached_input_tokens = try parseNestedInteger(scanner, "cached_tokens");
        } else if (std.mem.eql(u8, key, "completion_tokens_details")) {
            reasoning_tokens = try parseNestedInteger(scanner, "reasoning_tokens");
        } else {
            try skipScannerValue(scanner);
        }
    }
    return .{
        .input_tokens = ai.clampTokenCount(input_tokens),
        .output_tokens = ai.clampTokenCount(output_tokens),
        .total_tokens = ai.clampTokenCount(total_tokens),
        .cached_input_tokens = ai.clampTokenCount(cached_input_tokens),
        .reasoning_tokens = ai.clampTokenCount(reasoning_tokens),
    };
}

/// Parse an integer field from a nested object, skipping the rest of the
/// object. Returns 0 when the field is absent, not an integer, or the nested
/// value is not an object (some providers send `prompt_tokens_details: null`).
/// Mirrors the Responses API parser's leniency so a malformed details object
/// never fails the whole stream.
fn parseNestedInteger(scanner: *Scanner, field_name: []const u8) !i64 {
    const peeked = try scanner.peekNextTokenType();
    if (peeked != .object_begin) {
        try skipScannerValue(scanner);
        return 0;
    }
    try expectObjectBegin(scanner);
    var value: i64 = 0;
    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, field_name)) {
            value = try nextInteger(scanner);
        } else {
            try skipScannerValue(scanner);
        }
    }
    return value;
}

fn parseChoicesArray(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    content: *std.ArrayList(u8),
    reasoning: *std.ArrayList(u8),
    stream: *ToolCallStream,
    change: *ChunkChange,
) !void {
    try expectArrayBegin(scanner);
    var saw_first = false;
    while (true) {
        const peeked = try scanner.peekNextTokenType();
        if (peeked == .array_end) {
            _ = try scanner.next();
            return;
        }
        if (saw_first) {
            try skipScannerValue(scanner);
            continue;
        }
        try expectObjectBegin(scanner);
        try parseChoiceObject(gpa, scanner, content, reasoning, stream, change);
        saw_first = true;
    }
}

fn parseChoiceObject(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    content: *std.ArrayList(u8),
    reasoning: *std.ArrayList(u8),
    stream: *ToolCallStream,
    change: *ChunkChange,
) !void {
    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, "delta")) {
            try parseDeltaObject(gpa, scanner, content, reasoning, stream, change);
        } else if (std.mem.eql(u8, key, "finish_reason")) {
            try parseFinishReasonValue(gpa, scanner, change);
        } else {
            try skipScannerValue(scanner);
        }
    }
}

/// Parse a choice's `finish_reason`: `null` on every non-final chunk, a
/// short enum-like string on the last one. Garbage from a broken proxy (a
/// number/bool/object where the reason should be) is skipped wholesale — an
/// unknown or malformed reason must never kill a turn whose content already
/// streamed. Unmapped strings collapse to `.other` for the same reason.
fn parseFinishReasonValue(gpa: std.mem.Allocator, scanner: *Scanner, change: *ChunkChange) !void {
    const peeked = try scanner.peekNextTokenType();
    if (peeked != .string and peeked != .null) {
        try skipScannerValue(scanner);
        return;
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    if (try appendStringValue(scanner, gpa, &buf, .allow_null)) {
        change.finish_reason = parseFinishReason(buf.items);
    }
}

fn parseFinishReason(raw: []const u8) ai.FinishReason {
    if (std.mem.eql(u8, raw, "stop")) return .stop;
    if (std.mem.eql(u8, raw, "length")) return .length;
    if (std.mem.eql(u8, raw, "tool_calls")) return .tool_calls;
    if (std.mem.eql(u8, raw, "content_filter")) return .content_filter;
    return .other;
}

fn parseDeltaObject(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    content: *std.ArrayList(u8),
    reasoning: *std.ArrayList(u8),
    stream: *ToolCallStream,
    change: *ChunkChange,
) !void {
    try expectObjectBegin(scanner);
    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, "tool_calls")) {
            try parseToolCallsArray(gpa, scanner, stream, change);
        } else {
            switch (stream.response_policy.fieldKind(key)) {
                .text => try parseTextValue(gpa, scanner, key, .text, content, reasoning, stream, change),
                .reasoning => try parseTextValue(gpa, scanner, key, .reasoning, content, reasoning, stream, change),
                .ignore => try skipScannerValue(scanner),
            }
        }
    }
}

fn parseTextValue(gpa: std.mem.Allocator, scanner: *Scanner, field_name: []const u8, field_kind: ai.response_policy.TextKind, content: *std.ArrayList(u8), reasoning: *std.ArrayList(u8), stream: *ToolCallStream, change: *ChunkChange) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // This scanner is positioned inside a delta object. The top-level JSON
    // parser insists on end-of-document; innerParse consumes one value.
    const value = try std.json.innerParse(std.json.Value, arena.allocator(), scanner, .{ .allocate = .alloc_if_needed, .max_value_len = stream_part.bytes_max });
    const reasoning_before = reasoning.items.len;
    const parts_before = stream.parts.items.len;
    switch (value) {
        .string => |bytes| try appendSemanticText(gpa, field_kind, bytes, content, reasoning, stream, change),
        .array => |parts| {
            for (parts.items) |part| try parseTextPart(gpa, part, if (std.mem.eql(u8, field_name, "content")) null else field_kind, content, reasoning, stream, change);
        },
        .object => try parseTextPart(gpa, value, if (std.mem.eql(u8, field_name, "content")) null else field_kind, content, reasoning, stream, change),
        else => {},
    }
    // Aliases duplicate whole field payloads. Repeated parts within a field
    // are independent bytes and must survive even when their text is equal.
    if (change.reasoning_start) |start| {
        if (start < reasoning_before and std.mem.eql(u8, reasoning.items[start..reasoning_before], reasoning.items[reasoning_before..])) {
            // Providers commonly emit the same reasoning bytes under two field
            // names in one chunk. Dropping the second is the intended alias
            // collapse; keep the note at info so normal streams do not warn.
            log.info("parseTextValue.dedup reasoning alias segment bytes={d}", .{reasoning.items.len - reasoning_before});
            reasoning.shrinkRetainingCapacity(reasoning_before);
            var kept = parts_before;
            for (stream.parts.items[parts_before..]) |part| {
                if (part == .reasoning) continue;
                stream.parts.items[kept] = part;
                kept += 1;
            }
            stream.parts.shrinkRetainingCapacity(kept);
        }
    }
}

fn parseTextPart(gpa: std.mem.Allocator, part: std.json.Value, field_kind: ?ai.response_policy.TextKind, content: *std.ArrayList(u8), reasoning: *std.ArrayList(u8), stream: *ToolCallStream, change: *ChunkChange) !void {
    if (part != .object) return;
    const type_value = part.object.get("type") orelse return;
    if (type_value != .string) return;
    const explicit_kind = stream.response_policy.partKind(type_value.string);
    if (explicit_kind == .ignore) return;
    // A reasoning_details field override also applies to its structured
    // reasoning parts; ordinary content parts use their explicit type.
    const kind = if (explicit_kind == .reasoning) field_kind orelse explicit_kind else explicit_kind;
    const bytes_value = part.object.get("text") orelse part.object.get("summary") orelse part.object.get("refusal") orelse part.object.get("thinking") orelse return;
    if (bytes_value != .string) return;
    try appendSemanticText(gpa, kind, bytes_value.string, content, reasoning, stream, change);
}

fn appendSemanticText(gpa: std.mem.Allocator, kind: ai.response_policy.TextKind, bytes: []const u8, content: *std.ArrayList(u8), reasoning: *std.ArrayList(u8), stream: *ToolCallStream, change: *ChunkChange) !void {
    if (bytes.len == 0 or kind == .ignore) return;
    const buffer = if (kind == .text) content else reasoning;
    const before = buffer.items.len;
    try buffer.appendSlice(gpa, bytes);
    const range: TextRange = .{ .start = before, .end = buffer.items.len };
    switch (kind) {
        .text => {
            if (change.content_start == null) change.content_start = @intCast(before);
            try stream.parts.append(gpa, .{ .text = range });
        },
        .reasoning => {
            if (change.reasoning_start == null) change.reasoning_start = @intCast(before);
            try stream.parts.append(gpa, .{ .reasoning = range });
        },
        .ignore => unreachable,
    }
}

fn parseToolCallsArray(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    stream: *ToolCallStream,
    change: *ChunkChange,
) !void {
    // runinfra's DashScope-hosted Qwen (and OpenAI-compatible proxies) emit
    // a keep-alive delta with `"tool_calls": null` (often alongside reasoning
    // streaming). Calling expectArrayBegin on `null` aborts the whole turn
    // with UnexpectedToken, so tolerate null as "no tool deltas this chunk".
    const token = try scanner.next();
    if (token == .null) return;
    if (token != .array_begin) return error.UnexpectedToken;
    while (true) {
        const peeked = try scanner.peekNextTokenType();
        if (peeked == .array_end) {
            _ = try scanner.next();
            return;
        }
        try expectObjectBegin(scanner);
        try parseToolCallObject(gpa, scanner, stream, change);
    }
}

fn parseToolCallObject(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    stream: *ToolCallStream,
    change: *ChunkChange,
) !void {
    var pending: ToolCallBuilder = .{};
    defer pending.deinit(gpa);
    var has_pending_id = false;
    var has_pending_name = false;
    var has_pending_arguments = false;
    var resolved_index: ?u32 = null;
    var accept = true;

    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, "index")) {
            const index = try nextInteger(scanner);
            if (index < 0) return error.InvalidToolCallIndex;
            if (index >= tool_call_array_cap) return error.TooManyToolCalls;
            if (index >= stream.limits.max_parallel_calls) {
                log.warn("parseToolCall.reject index={d} exceeds max_parallel_tool_calls={d} model={s}", .{ index, stream.limits.max_parallel_calls, stream.limits.model_label });
                stream.dropped += 1;
                accept = false;
                continue;
            }
            resolved_index = @intCast(index);
        } else if (std.mem.eql(u8, key, "id")) {
            // runinfra's DashScope-hosted Qwen emits `"id": null` on every
            // tool_call delta EXCEPT the first (which carries the real id),
            // and sometimes `"name": null` too. Treat null as "not provided":
            // don't set the has_pending flag so a later real value wins, and
            // `toToolCall` falls back to a synthetic `call_{seq}` id when the
            // whole call streamed without one. `.reject_null` used to raise
            // error.UnexpectedToken here, aborting the ENTIRE turn after
            // thinking had streamed (user-visible: "agent turn failed:
            // UnexpectedToken", no final message).
            if (try appendStringValue(scanner, gpa, &pending.id, .allow_null)) {
                has_pending_id = true;
            }
        } else if (std.mem.eql(u8, key, "function")) {
            try parseToolCallFunction(gpa, scanner, &pending, &has_pending_name, &has_pending_arguments);
        } else {
            try skipScannerValue(scanner);
        }
    }

    if (!accept) return;

    // Some OpenAI-compatible providers (e.g. Google Gemini via the OpenAI
    // compatibility layer) omit the `index` field entirely. Append such calls
    // to the end so a missing index never silently drops the tool call. The
    // same cap that guards explicit indices applies here — the remap arrays
    // are sized `tool_call_array_cap`, so an unbounded append would overflow
    // them.
    //
    // Continuation routing: a delta that carries NO index, NO id AND NO name
    // is a pure arguments-continuation of the previous tool call (observed on
    // the intern-ai/internlm gateway, which streams name+id in one chunk and
    // the arguments payload in a SEPARATE index-less chunk). Appending it to a
    // fresh builder would split one call across two builders — the arguments
    // chunk then surfaces as a "nameless tool call with args" and is dropped.
    // Route it to the last builder that already has an id or name instead.
    const logical = resolved_index orelse blk: {
        if (!has_pending_id and !has_pending_name) {
            var last_filled: ?u32 = null;
            for (stream.builders.items, 0..) |*existing, i| {
                if (existing.id.items.len > 0 or existing.name.items.len > 0) {
                    const fill_idx: u32 = @intCast(i);
                    last_filled = fill_idx;
                }
            }
            if (last_filled) |idx| break :blk idx;
        }
        const next: u32 = @intCast(stream.builders.items.len);
        if (next >= tool_call_array_cap) return error.TooManyToolCalls;
        if (next >= stream.limits.max_parallel_calls) {
            log.warn("parseToolCall.reject index={d} exceeds max_parallel_tool_calls={d} model={s}", .{ next, stream.limits.max_parallel_calls, stream.limits.model_label });
            stream.dropped += 1;
            accept = false;
            break :blk 0;
        }
        break :blk next;
    };

    if (!accept) return;
    while (stream.builders.items.len <= logical) try stream.builders.append(gpa, .{});

    // Detect ID collision: same logical index but a different tool-call ID.
    // This happens when a provider reuses index 0 for parallel tool calls.
    // Fork a new physical slot and remap this logical index to it.
    //
    // Also detect ID duplication: different logical index but the same ID.
    // Some providers (Qwen/DashScope) echo the same tool-call ID across
    // multiple indices. Remap this logical index to the existing builder
    // so argument chunks accumulate in one place instead of creating an
    // empty duplicate.
    if (has_pending_id) {
        // Merge: same ID already lives in another physical slot.
        for (stream.builders.items, 0..) |*existing, i| {
            if (existing.id.items.len == 0) continue;
            if (!std.mem.eql(u8, existing.id.items, pending.id.items)) continue;
            const existing_physical: u32 = @intCast(i);
            if (existing_physical != stream.physicalSlot(logical)) {
                log.info("parseToolCall.merge logical={d} → physical={d} id={s}", .{ logical, existing_physical, pending.id.items });
                stream.remapped_slot[logical] = existing_physical;
                stream.is_remapped[logical] = true;
            }
            break;
        }
        // Fork: same logical index, different ID → new physical slot.
        const current = stream.physicalSlot(logical);
        const existing = &stream.builders.items[@as(usize, current)];
        if (existing.id.items.len > 0 and !std.mem.eql(u8, existing.id.items, pending.id.items)) {
            const new_slot: u32 = @intCast(stream.builders.items.len);
            if (new_slot >= tool_call_array_cap) return error.TooManyToolCalls;
            // The fork creates a builder just like the explicit-index and
            // index-less paths above, so it honours the same cap — otherwise a
            // provider reusing `index: 0` for many parallel calls would fork
            // past max_parallel_tool_calls while `dropped` stays 0 (the literal
            // index is always 0, so the line-`index` guard never trips) and
            // every forked builder would be emitted by the final assembly loop.
            if (new_slot >= stream.limits.max_parallel_calls) {
                log.warn("parseToolCall.fork.reject new_slot={d} exceeds max_parallel_tool_calls={d} model={s}", .{ new_slot, stream.limits.max_parallel_calls, stream.limits.model_label });
                stream.dropped += 1;
                return; // `pending` freed by the defer above; do not append or remap.
            }
            log.info("parseToolCall.fork logical={d} → new_slot={d} old_id={s} new_id={s}", .{ logical, new_slot, existing.id.items, pending.id.items });
            try stream.builders.append(gpa, .{});
            stream.remapped_slot[logical] = new_slot;
            stream.is_remapped[logical] = true;
        }
    }

    const physical = stream.physicalSlot(logical);
    const target = &stream.builders.items[@as(usize, physical)];

    // Names and IDs are atomic in streaming — first complete value wins.
    if (has_pending_id and target.id.items.len == 0) {
        try target.id.appendSlice(gpa, pending.id.items);
    }
    if (has_pending_name and target.name.items.len == 0) {
        try target.name.appendSlice(gpa, pending.name.items);
    }
    if (has_pending_arguments) try target.arguments.appendSlice(gpa, pending.arguments.items);
    const before = change.tool_call_count;
    try change.recordToolCall(physical);
    if (change.tool_call_count > before) try stream.parts.append(gpa, .{ .tool_call = physical });
}

fn parseToolCallFunction(
    gpa: std.mem.Allocator,
    scanner: *Scanner,
    pending: *ToolCallBuilder,
    has_pending_name: *bool,
    has_pending_arguments: *bool,
) !void {
    try expectObjectBegin(scanner);
    while (try nextObjectKey(scanner)) |key| {
        if (std.mem.eql(u8, key, "name")) {
            // See parseToolCallObject: providers may stream `"name": null`
            // on continuation deltas. Null must not raise or clear state;
            // only a real string marks the name as seen.
            if (try appendStringValue(scanner, gpa, &pending.name, .allow_null)) {
                has_pending_name.* = true;
            }
        } else if (std.mem.eql(u8, key, "arguments")) {
            // Same reasoning as name: only a real string contributes. Some
            // providers emit an explicit `"arguments": null` alongside the
            // id/name nulls in what is otherwise a pure bookkeeping delta.
            if (try appendStringValue(scanner, gpa, &pending.arguments, .allow_null)) {
                has_pending_arguments.* = true;
            }
        } else {
            try skipScannerValue(scanner);
        }
    }
}

/// Skip one JSON value without ever reaching `std.json.Scanner.skipValue`'s
/// `unreachable` arm. Malformed upstream bytes can leave the scanner peeking a
/// non-value token (`.object_end`, `.array_end`, `.end_of_document`) where a
/// value belongs, e.g. a `choices` array closed by `}` instead of `]`; std
/// treats that as an impossible caller error and panics. The parser's own
/// vocabulary is `error.UnexpectedToken`, so fail closed with it instead.
fn skipScannerValue(scanner: *Scanner) !void {
    const token_type = try scanner.peekNextTokenType();
    switch (token_type) {
        .object_end, .array_end, .end_of_document => return error.UnexpectedToken,
        else => {},
    }
    try scanner.skipValue();
}

fn expectObjectBegin(scanner: *Scanner) !void {
    const token = try scanner.next();
    if (token != .object_begin) return error.UnexpectedToken;
}

fn expectArrayBegin(scanner: *Scanner) !void {
    const token = try scanner.next();
    if (token != .array_begin) return error.UnexpectedToken;
}

fn nextObjectKey(scanner: *Scanner) !?[]const u8 {
    const token = try scanner.next();
    return switch (token) {
        .object_end => null,
        .string => |s| s,
        else => error.UnexpectedToken,
    };
}

fn nextInteger(scanner: *Scanner) !i64 {
    const token = try scanner.next();
    const text = switch (token) {
        .number => |s| s,
        else => return error.UnexpectedToken,
    };
    return try std.fmt.parseInt(i64, text, 10);
}

const NullStringPolicy = enum { allow_null, reject_null };

fn appendStringValue(
    scanner: *Scanner,
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    null_policy: NullStringPolicy,
) !bool {
    while (true) {
        const token = try scanner.next();
        switch (token) {
            .null => switch (null_policy) {
                .allow_null => return false,
                .reject_null => return error.UnexpectedToken,
            },
            .string => |s| {
                try list.appendSlice(gpa, s);
                return true;
            },
            .partial_string => |s| try list.appendSlice(gpa, s),
            .partial_string_escaped_1 => |bytes| try list.appendSlice(gpa, &bytes),
            .partial_string_escaped_2 => |bytes| try list.appendSlice(gpa, &bytes),
            .partial_string_escaped_3 => |bytes| try list.appendSlice(gpa, &bytes),
            .partial_string_escaped_4 => |bytes| try list.appendSlice(gpa, &bytes),
            else => return error.UnexpectedToken,
        }
    }
}

test "readStream preserves answer reasoning tool answer order in callbacks and completed turn" {
    const gpa = std.testing.allocator;
    const Seen = struct {
        kinds: [8]u8 = undefined,
        count: usize = 0,
        fn record(self: *@This(), kind: u8) void {
            self.kinds[self.count] = kind;
            self.count += 1;
        }
        fn text(ctx: *@This(), _: []const u8) anyerror!void {
            record(ctx, 'T');
        }
        fn reasoning(ctx: *@This(), _: []const u8) anyerror!void {
            record(ctx, 'R');
        }
        fn tool(ctx: *@This(), _: ai.ToolDelta) anyerror!void {
            record(ctx, 'C');
        }
        fn end(_: *@This()) anyerror!void {}
    };
    var seen: Seen = .{};
    const observer: ai.StreamObserver(Seen) = .{ .ctx = &seen, .on_content = Seen.text, .on_reasoning = Seen.reasoning, .on_tool_delta = Seen.tool, .on_delta_end = Seen.end };
    var reader: std.Io.Reader = .fixed("data: {\"choices\":[{\"delta\":{\"content\":\"First\",\"reasoning\":\"Check\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Last\"}}]}\n" ++
        "data: [DONE]\n");
    var sequence: u64 = 0;
    var turn = try readStream(gpa, &reader, observer, .{ .id_seq = &sequence });
    defer turn.deinit(gpa);
    try std.testing.expectEqualStrings("TRCT", seen.kinds[0..seen.count]);
    const blocks = turn.assistant.assistant.content;
    try std.testing.expectEqual(@as(usize, 4), blocks.len);
    try std.testing.expectEqualStrings("First", blocks[0].text.text);
    try std.testing.expectEqualStrings("Check", blocks[1].reasoning.text);
    try std.testing.expectEqualStrings("bash", blocks[2].tool_call.name);
    try std.testing.expectEqualStrings("Last", blocks[3].text.text);
}

test "parseStreamChunk preserves typed content and ignores encrypted reasoning" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);
    _ = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"content":[{"type":"text","text":"First"},{"type":"reasoning.text","text":"Check"},{"type":"reasoning.encrypted","data":"secret"},{"type":"output_text","text":"Last"}]}}]}
    , &content, &reasoning, &stream);
    try std.testing.expectEqualStrings("FirstLast", content.items);
    try std.testing.expectEqualStrings("Check", reasoning.items);
    try std.testing.expectEqual(@as(usize, 3), stream.parts.items.len);
    try std.testing.expect(stream.parts.items[0] == .text);
    try std.testing.expect(stream.parts.items[1] == .reasoning);
    try std.testing.expect(stream.parts.items[2] == .text);
}

test "parseStreamChunk handles structured reasoning aliases without duplicating them" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);
    _ = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"reasoning":"Check","reasoning_details":[{"type":"reasoning.text","text":"Check"},{"type":"reasoning.encrypted","data":"secret"}],"content":"Answer"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expectEqualStrings("Check", reasoning.items);
    try std.testing.expectEqualStrings("Answer", content.items);
    try std.testing.expectEqual(@as(usize, 2), stream.parts.items.len);
}

test "parseStreamChunk preserves repeated reasoning parts and deduplicates whole aliases" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        \\{"choices":[{"delta":{"content":[{"type":"reasoning.text","text":"ha"},{"type":"reasoning.text","text":"ha"}],"reasoning":"haha"}}]}
        ,
        \\{"choices":[{"delta":{"reasoning":"haha","reasoning_details":[{"type":"reasoning.text","text":"ha"},{"type":"reasoning.text","text":"ha"}]}}]}
    };
    for (cases) |input| {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(gpa);
        var stream: ToolCallStream = .{};
        defer stream.deinit(gpa);
        _ = try parseStreamChunk(gpa, input, &content, &reasoning, &stream);
        try std.testing.expectEqualStrings("haha", reasoning.items);
        var observed: std.ArrayList(u8) = .empty;
        defer observed.deinit(gpa);
        for (stream.parts.items) |part| {
            try observed.appendSlice(gpa, reasoning.items[part.reasoning.start..part.reasoning.end]);
        }
        try std.testing.expectEqualStrings("haha", observed.items);
    }
}

test "parseStreamChunk deduplicates aliases without losing later reasoning" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    const aliased = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"reasoning":"check","reasoning_content":"check"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expect(aliased.reasoning_start != null);
    try std.testing.expectEqualStrings("check", reasoning.items);
    try std.testing.expectEqual(@as(usize, 1), stream.parts.items.len);

    const later = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"reasoning":"more"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expectEqualStrings("checkmore", reasoning.items);
    try std.testing.expectEqual(@as(usize, 1), stream.parts.items.len - later.parts_start);
    const range = stream.parts.items[later.parts_start].reasoning;
    try std.testing.expectEqualStrings("more", reasoning.items[range.start..range.end]);
}

test "parseStreamChunk emits duplicate reasoning aliases once per chunk" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);
    const input =
        \\{"choices":[{"delta":{"reasoning":"check","reasoning_content":"check"}}]}
    ;
    _ = try parseStreamChunk(gpa, input, &content, &reasoning, &stream);
    try std.testing.expectEqualStrings("check", reasoning.items);
    _ = try parseStreamChunk(gpa, input, &content, &reasoning, &stream);
    try std.testing.expectEqualStrings("checkcheck", reasoning.items);
    try std.testing.expectEqual(@as(usize, 2), stream.parts.items.len);
}

test "parseStreamChunk handles thinking field in delta with explicit provider semantics" {
    // Ollama's /v1/chat/completions surfaces reasoning in `delta.reasoning`,
    // but its native /api/chat uses `delta.thinking`. Some OpenAI-compatible
    // proxies forward `thinking` verbatim — recognise it so reasoning content
    // is not silently dropped.
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{ .response_policy = .{ .thinking = .reasoning } };
    defer stream.deinit(gpa);

    const change = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"thinking":"let me reason about this"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expect(change.reasoning_start != null);
    try std.testing.expectEqualStrings("let me reason about this", reasoning.items);
    try std.testing.expectEqualStrings("", content.items);
}

test "parseStreamChunk classifies proxy answer fields using explicit semantics" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{ .response_policy = .{ .thinking = .text } };
    defer stream.deinit(gpa);

    const change = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"thinking":"Direct answer. ","content":"More answer.","reasoning_content":"Private reasoning."}}]}
    , &content, &reasoning, &stream);
    try std.testing.expectEqual(@as(?u32, 0), change.content_start);
    try std.testing.expectEqualStrings("Direct answer. More answer.", content.items);
    try std.testing.expectEqualStrings("Private reasoning.", reasoning.items);
}

test "parseStreamChunk ignores undeclared provider extensions without losing answers" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    const change = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"thinking":{"enabled":true},"content":"Visible answer"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expect(change.reasoning_start == null);
    try std.testing.expectEqualStrings("Visible answer", content.items);
    try std.testing.expectEqualStrings("", reasoning.items);
}

test "parseStreamChunk handles reasoning field in delta" {
    // Ollama /v1/chat/completions canonical field name for thinking content.
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    const change = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"reasoning":"step by step"}}]}
    , &content, &reasoning, &stream);
    try std.testing.expect(change.reasoning_start != null);
    try std.testing.expectEqualStrings("step by step", reasoning.items);
}

test "parse streaming tool call with no index appends to the end" {
    // Some OpenAI-compatible providers (Google Gemini via the OpenAI compat
    // layer) omit the `index` field. A missing index must not silently drop
    // the tool call.
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    _ = try parseStreamChunk(gpa,
        \\{"choices":[{"delta":{"tool_calls":[{"id":"call_1","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}}]}
    , &content, &reasoning, &stream);

    try std.testing.expectEqual(@as(usize, 1), stream.builders.items.len);
    try std.testing.expectEqualStrings("call_1", stream.builders.items[0].id.items);
    try std.testing.expectEqualStrings("bash", stream.builders.items[0].name.items);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", stream.builders.items[0].arguments.items);
}

test "readStream drops tool calls whose index exceeds max_calls" {
    // Regression guard for the L3 model-attribution change: the new `model`
    // param is accepted and never changes the over-cap drop behaviour.
    // (The logger line itself isn't captured by tests; this asserts the
    // observable contract — the call at index 1 is dropped and the turn
    // returns successfully with zero accepted builders.)
    const gpa = std.testing.allocator;
    // max_calls = 1, but the delta claims index 1 → drop.
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_x\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 1, .model_label = "ling-3.0-flash" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), turn.assistant.assistant.content.len);
}

test "readStream drops index-less tool calls beyond max_calls" {
    // The index-less fallback appends to the end; it must respect the same
    // max_parallel_tool_calls cap so the remap arrays can't overflow.
    const gpa = std.testing.allocator;
    // max_calls = 1, but two index-less tool calls arrive → the second append
    // would land at index 1, which exceeds the cap → drop. The first call
    // survives and becomes a content block.
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_2\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 1, .model_label = "ling-3.0-flash" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expect(turn.assistant.assistant.content[0] == .tool_call);
    try std.testing.expectEqualStrings("bash", turn.assistant.assistant.content[0].tool_call.name);
    try std.testing.expectEqualStrings("call_1", turn.assistant.assistant.content[0].tool_call.call_id.slice());
}

test "readStream drops forked tool calls beyond max_calls (provider reuses index 0)" {
    // A provider that reuses `index: 0` for parallel calls forks each new ID
    // into a fresh physical slot. The fork path must honour
    // max_parallel_tool_calls just like the explicit-index and index-less
    // paths — otherwise the literal index (always 0) never trips the per-index
    // guard and the cap is silently bypassed. max_calls = 1: the first call
    // survives; the second (different ID, same index 0) would fork to slot 1
    // and is dropped.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_b\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 1, .model_label = "ling-3.0-flash" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expect(turn.assistant.assistant.content[0] == .tool_call);
    try std.testing.expectEqualStrings("bash", turn.assistant.assistant.content[0].tool_call.name);
    try std.testing.expectEqualStrings("call_a", turn.assistant.assistant.content[0].tool_call.call_id.slice());
}

test "readStream surfaces finish_reason from the final chunk" {
    // Non-final chunks stream `"finish_reason": null`; the terminal chunk
    // carries the reason. It must reach the Turn so the agent can react to a
    // `length` cut (output token cap severing the tool_call section).
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"finish_reason\":null,\"delta\":{\"role\":\"assistant\",\"content\":\"Plan 85'e ekliyorum:\"}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"length\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "deepseek-v4-flash" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(ai.FinishReason.length, turn.finish_reason.?);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expect(turn.assistant.assistant.content[0] == .text);
}

test "readStream finish_reason accumulates last-wins across chunks" {
    // Later non-null values win (mirroring usage); nulls after a value don't
    // clobber it. Unknown strings collapse to `.other` instead of erroring.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{\"content\":\"a\"}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"length\",\"delta\":{\"content\":\"b\"}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":null,\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(ai.FinishReason.length, turn.finish_reason.?);

    const unknown =
        "data: {\"choices\":[{\"finish_reason\":\"server_overloaded\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var unknown_reader: std.Io.Reader = .fixed(unknown);
    var unknown_turn = try readStream(gpa, &unknown_reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer unknown_turn.deinit(gpa);
    try std.testing.expectEqual(ai.FinishReason.other, unknown_turn.finish_reason.?);

    const none =
        "data: {\"choices\":[{\"finish_reason\":null,\"delta\":{\"content\":\"x\"}}]}\n" ++
        "data: [DONE]\n";
    var none_reader: std.Io.Reader = .fixed(none);
    var none_turn = try readStream(gpa, &none_reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer none_turn.deinit(gpa);
    try std.testing.expectEqual(@as(?ai.FinishReason, null), none_turn.finish_reason);
}

test "readStream drops a nameless tool call that streamed arguments" {
    // H3 signature: the tool_call section was severed after the arguments
    // started but before the name arrived. The call must not surface as a
    // block (the warn log is the visibility channel); the turn still
    // completes, now carrying finish_reason so the agent can flag it.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_x\",\"function\":{\"name\":null,\"arguments\":\"{\\\"command\\\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(ai.FinishReason.tool_calls, turn.finish_reason.?);
}

test "readStream drops a name-only tool call whose arguments never streamed" {
    // The intern-ai/internlm gateway signature: id + name arrive, the
    // arguments payload is severed (output-token cap / gateway bug). The call
    // must NOT surface as a block (executing {} would dispatch a bare
    // no-arg call and loop forever); the truncated count rides the Turn so
    // the agent can tell the model its arguments were dropped.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chatcmpl-tool-abc\",\"function\":{\"name\":\"pwsh\",\"arguments\":\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(@as(u32, 1), turn.tool_calls_truncated);
    try std.testing.expectEqual(ai.FinishReason.tool_calls, turn.finish_reason.?);
}

test "readStream keeps a deliberate empty-object arguments call" {
    // {} streamed as two real bytes is an intentional no-argument call
    // (e.g. `lane list`), NOT a truncation — it must dispatch.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"lane\",\"arguments\":\"{}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(@as(u32, 0), turn.tool_calls_truncated);
}
test "readStream routes index-less continuation arguments to the last named call" {
    // intern-ai/internlm gateway shape: the name+id chunk streams first, then
    // the arguments payload arrives in a SEPARATE delta with NO index, NO id,
    // NO name. Appending that to a fresh builder split one call across two
    // builders (the args chunk surfaced as "nameless tool call with args" and
    // was dropped). It must route to the last filled builder instead.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chatcmpl-tool-abc\",\"function\":{\"name\":\"pwsh\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(@as(u32, 0), turn.tool_calls_truncated);
    const call = &turn.assistant.assistant.content[0].tool_call;
    try std.testing.expectEqualStrings("pwsh", call.name);
    try std.testing.expectEqualStrings("{\"command\":\"echo hi\"}", call.arguments);
}

test "readStream drops a named call whose arguments JSON is cut mid-stream" {
    // The provider streamed partial arguments (`{"comm`) then closed with
    // finish_reason=tool_calls. tool_call_args.sanitizeToolArguments would collapse this to
    // `{}`; the call must be treated as truncated, not dispatched as a bare
    // no-arg call.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chatcmpl-tool-abc\",\"function\":{\"name\":\"pwsh\",\"arguments\":\"{\\\"comm\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(@as(u32, 1), turn.tool_calls_truncated);
}
test "readStream joins severed name+id and index-misaligned bare-arguments entries" {
    // intern-ai/internlm gateway shape #2: name+id streams at `index:0` with
    // NO arguments, then the full arguments payload arrives under a DIFFERENT
    // index (`index:2`) in a bare entry (no name, no id). The parser must
    // rejoin them at assembly time — the arguments belong to the named call,
    // not to an unnamed builder that would be dropped.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chatcmpl-tool-abc\",\"function\":{\"name\":\"pwsh\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":2,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.assistant.content.len);
    try std.testing.expectEqual(@as(u32, 0), turn.tool_calls_truncated);
    const call = &turn.assistant.assistant.content[0].tool_call;
    try std.testing.expectEqualStrings("pwsh", call.name);
    try std.testing.expectEqualStrings("{\"command\":\"echo hi\"}", call.arguments);
}
test "readStream tolerates non-string finish_reason garbage from a proxy" {
    // A number/bool/object where the reason should be must be skipped, not
    // abort the stream — the prose already streamed would otherwise be lost.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"finish_reason\":7,\"delta\":{\"content\":\"partial\"}}]}\n" ++
        "data: {\"choices\":[{\"finish_reason\":{},\"delta\":{}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "test-model" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);
    try std.testing.expectEqual(@as(?ai.FinishReason, null), turn.finish_reason);
    try std.testing.expectEqualStrings("partial", turn.assistant.assistant.content[0].text.text);
}

const TestObserverCtx = struct {
    allocator: std.mem.Allocator,
    content: std.ArrayList(u8),
    reasoning: std.ArrayList(u8),
    tool_calls: std.ArrayList(ai.ToolDelta),
    delta_ends: usize = 0,
};

const TestObserver = struct {
    fn onContent(ctx: *TestObserverCtx, bytes: []const u8) !void {
        try ctx.content.appendSlice(ctx.allocator, bytes);
    }

    fn onReasoning(ctx: *TestObserverCtx, bytes: []const u8) !void {
        try ctx.reasoning.appendSlice(ctx.allocator, bytes);
    }

    fn onToolDelta(ctx: *TestObserverCtx, delta: ai.ToolDelta) !void {
        // We have to dupe since the delta strings belong to the stream builder
        const name_duped = try ctx.allocator.dupe(u8, delta.name);
        const args_duped = try ctx.allocator.dupe(u8, delta.arguments);
        try ctx.tool_calls.append(ctx.allocator, .{
            .index = delta.index,
            .name = name_duped,
            .arguments = args_duped,
        });
    }

    fn onDeltaEnd(ctx: *TestObserverCtx) !void {
        ctx.delta_ends += 1;
    }
};

fn createTestObserver(ctx: *TestObserverCtx) ai.StreamObserver(TestObserverCtx) {
    return .{
        .ctx = ctx,
        .on_content = TestObserver.onContent,
        .on_reasoning = TestObserver.onReasoning,
        .on_tool_delta = TestObserver.onToolDelta,
        .on_delta_end = TestObserver.onDeltaEnd,
    };
}

test "processStreamChunk handles content and reasoning correctly" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    var observer_ctx = TestObserverCtx{
        .content = .empty,
        .reasoning = .empty,
        .tool_calls = .empty,
        .allocator = gpa,
    };
    defer {
        observer_ctx.content.deinit(gpa);
        observer_ctx.reasoning.deinit(gpa);
        for (observer_ctx.tool_calls.items) |delta| {
            gpa.free(delta.name);
            gpa.free(delta.arguments);
        }
        observer_ctx.tool_calls.deinit(gpa);
    }
    const observer = createTestObserver(&observer_ctx);

    const chunk = "{\"choices\":[{\"delta\":{\"content\":\"hello\", \"reasoning\":\"thinking\"}}]}";

    try processStreamChunk(gpa, chunk, &content, &reasoning, &stream, observer);

    try std.testing.expectEqualStrings("hello", observer_ctx.content.items);
    try std.testing.expectEqualStrings("thinking", observer_ctx.reasoning.items);
    try std.testing.expectEqual(@as(usize, 0), observer_ctx.tool_calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), observer_ctx.delta_ends);
}

test "processStreamChunk calls observer for tool deltas" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    var observer_ctx = TestObserverCtx{
        .allocator = gpa,
        .content = .empty,
        .reasoning = .empty,
        .tool_calls = .empty,
    };
    defer {
        observer_ctx.content.deinit(gpa);
        observer_ctx.reasoning.deinit(gpa);
        for (observer_ctx.tool_calls.items) |delta| {
            gpa.free(delta.name);
            gpa.free(delta.arguments);
        }
        observer_ctx.tool_calls.deinit(gpa);
    }
    const observer = createTestObserver(&observer_ctx);

    const chunk1 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]}}]}";
    const chunk2 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}";

    try processStreamChunk(gpa, chunk1, &content, &reasoning, &stream, observer);
    try processStreamChunk(gpa, chunk2, &content, &reasoning, &stream, observer);

    try std.testing.expectEqualStrings("", observer_ctx.content.items);
    try std.testing.expectEqualStrings("", observer_ctx.reasoning.items);
    try std.testing.expectEqual(@as(usize, 2), observer_ctx.tool_calls.items.len);
    try std.testing.expectEqualStrings("bash", observer_ctx.tool_calls.items[0].name);
    try std.testing.expectEqualStrings("", observer_ctx.tool_calls.items[0].arguments);
    try std.testing.expectEqualStrings("bash", observer_ctx.tool_calls.items[1].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", observer_ctx.tool_calls.items[1].arguments);
    try std.testing.expectEqual(@as(usize, 2), observer_ctx.delta_ends);
}

test "readStream tolerates DashScope null id/name on tool-call continuation deltas" {
    // Live wire format from runinfra's DashScope-hosted Qwen3 with
    // `enable_thinking:true`: the FIRST tool_calls chunk carries the real
    // `id`, every subsequent delta echoes `"id": null` (and often
    // `"name": null`) while streaming `arguments`. The parser used
    // `.reject_null` for id/name/arguments, so any continuation delta
    // aborted the WHOLE turn with error.UnexpectedToken after thinking had
    // streamed — user-visible as "agent turn failed: UnexpectedToken" with
    // no final message. Regression: the full turn must survive with one
    // assembled tool call (first real value wins, args concatenated).
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking about it\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_82d42ab2797b4205b00c8509\",\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":null,\"index\":0,\"type\":\"function\",\"function\":{\"name\":null,\"arguments\":\"{\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":null,\"index\":0,\"type\":\"function\",\"function\":{\"arguments\":\"\\\"command\\\":\\\"echo 6\\\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":null,\"index\":0,\"type\":\"function\",\"function\":{\"arguments\":\"}\"}}]}}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "qwen3-8-27b" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);

    // Reasoning must have streamed into the turn.
    try std.testing.expectEqual(@as(usize, 2), turn.assistant.assistant.content.len);
    try std.testing.expect(turn.assistant.assistant.content[0] == .reasoning);
    try std.testing.expect(turn.assistant.assistant.content[1] == .tool_call);
    const call = turn.assistant.assistant.content[1].tool_call;
    try std.testing.expectEqualStrings("bash", call.name);
    try std.testing.expectEqualStrings("call_82d42ab2797b4205b00c8509", call.call_id.slice());
    try std.testing.expectEqualStrings("{\"command\":\"echo 6\"}", call.arguments);
}

test "readStream tolerates null tool_calls in keep-alive deltas alongside reasoning" {
    // runinfra's DashScope-hosted Qwen streams reasoning chunks that carry
    // `"tool_calls": null` (and the final finish chunk does too). The parser
    // previously called expectArrayBegin on `null`, aborting the turn with
    // error.UnexpectedToken mid-reasoning — "agent turn failed" with no
    // tool call ever assembled. Regression: the turn survives, the tool
    // call assembles, and reasoning lands in the turn.
    const gpa = std.testing.allocator;
    const stream =
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":null,\"reasoning_content\":null}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":null,\"reasoning_content\":\"thinking\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":null,\"type\":\"function\",\"function\":{\"name\":null,\"arguments\":\"{\\\"command\\\":\\\"echo 6\\\"}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":null,\"reasoning_content\":null},\"finish_reason\":\"tool_calls\"}]}\n" ++
        "data: [DONE]\n";
    var reader: std.Io.Reader = .fixed(stream);
    var tool_call_seq: u64 = 0;
    var turn = try readStream(gpa, &reader, ai.streamNoop(), .{ .limits = .{ .max_parallel_calls = 16, .model_label = "qwen3-8-27b" }, .id_seq = &tool_call_seq });
    defer turn.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), turn.assistant.assistant.content.len);
    try std.testing.expect(turn.assistant.assistant.content[0] == .reasoning);
    try std.testing.expect(turn.assistant.assistant.content[1] == .tool_call);
    const call = turn.assistant.assistant.content[1].tool_call;
    try std.testing.expectEqualStrings("bash", call.name);
    try std.testing.expectEqualStrings("call_a1", call.call_id.slice());
    try std.testing.expectEqualStrings("{\"command\":\"echo 6\"}", call.arguments);
}

test "processStreamChunk does not call on_delta_end for empty chunks" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    var observer_ctx = TestObserverCtx{
        .allocator = gpa,
        .content = .empty,
        .reasoning = .empty,
        .tool_calls = .empty,
    };
    defer {
        observer_ctx.content.deinit(gpa);
        observer_ctx.reasoning.deinit(gpa);
        for (observer_ctx.tool_calls.items) |delta| {
            gpa.free(delta.name);
            gpa.free(delta.arguments);
        }
        observer_ctx.tool_calls.deinit(gpa);
    }
    const observer = createTestObserver(&observer_ctx);

    // Empty payload (keep-alive)
    const chunk = "";

    try processStreamChunk(gpa, chunk, &content, &reasoning, &stream, observer);

    try std.testing.expectEqualStrings("", observer_ctx.content.items);
    try std.testing.expectEqualStrings("", observer_ctx.reasoning.items);
    try std.testing.expectEqual(@as(usize, 0), observer_ctx.tool_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), observer_ctx.delta_ends);
}

test "parseStreamChunk rejects >64 collided tool-call IDs instead of panicking" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);

    var stream: ToolCallStream = .{
        .limits = .{ .max_parallel_calls = 128, .model_label = "test-model" },
    };
    defer stream.deinit(gpa);

    var i: usize = 0;
    while (i < tool_call_array_cap) : (i += 1) {
        const chunk = try std.fmt.allocPrint(
            gpa,
            "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_{d}\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}}}]}}}}]}}",
            .{i},
        );
        defer gpa.free(chunk);
        _ = try parseStreamChunk(gpa, chunk, &content, &reasoning, &stream);
    }

    const overflow_chunk = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_overflow\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}";
    try std.testing.expectError(
        error.TooManyToolCalls,
        parseStreamChunk(gpa, overflow_chunk, &content, &reasoning, &stream),
    );
}

test "parseStreamChunk rejects a choices array closed by a brace instead of panicking in skipValue" {
    const gpa = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var reasoning: std.ArrayList(u8) = .empty;
    defer reasoning.deinit(gpa);
    var stream: ToolCallStream = .{};
    defer stream.deinit(gpa);

    // The array is still open when `}` closes the outer object. The scanner
    // peeks `.object_end` at the next value slot; skipValue rejects non-value
    // tokens in std.json instead of reaching its `unreachable` arm.
    try std.testing.expectError(
        error.UnexpectedToken,
        parseStreamChunk(gpa, "{\"choices\":[{}}", &content, &reasoning, &stream),
    );
}

test "readStream rejects the fuzz crash input without panicking" {
    const gpa = std.testing.allocator;
    // The crashing frame is pinned in tests/fuzz/corpus/stream_parser/ as the
    // minimal text form (replayed by the fuzz target): a malformed `choices`
    // array closed by `}` instead of `]`. The fuzzer reached the panic
    // through readStream → parseStreamChunk → parseChoicesArray → skipValue
    // on these SSE bytes.
    var reader: std.Io.Reader = .fixed("data: {\"choices\":[{}}\n\n");
    var sequence: u64 = 0;
    try std.testing.expectError(
        error.UnexpectedToken,
        readStream(gpa, &reader, ai.streamNoop(), .{ .id_seq = &sequence }),
    );
}

test "parseStreamChunk keeps valid choices and neighbouring malformed shapes panic-free" {
    const gpa = std.testing.allocator;
    const valid = [_][]const u8{
        "{\"choices\":[{}]}",
        "{\"choices\":[{\"delta\":{}},{}]}",
        "{\"choices\":[{\"delta\":{\"content\":\"x\"}},42]}",
    };
    for (valid) |input| {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(gpa);
        var stream: ToolCallStream = .{};
        defer stream.deinit(gpa);
        _ = try parseStreamChunk(gpa, input, &content, &reasoning, &stream);
    }

    const malformed = [_][]const u8{
        "{\"choices\":[{}}",
        "{\"choices\":[{\"delta\":{}}",
        "{\"choices\":[{\"delta\":{}}]}",
        "{\"choices\":[{\"x\":{}}]",
    };
    for (malformed) |input| {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(gpa);
        var stream: ToolCallStream = .{};
        defer stream.deinit(gpa);
        _ = parseStreamChunk(gpa, input, &content, &reasoning, &stream) catch |err| {
            try std.testing.expect(err != error.OutOfMemory);
            continue;
        };
    }
}
