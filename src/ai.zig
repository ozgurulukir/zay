const std = @import("std");
const tools_common = @import("tools/common.zig");

pub const codex_responses = @import("ai/codex_responses.zig");
pub const responses_core = @import("ai/responses_core.zig");
pub const scripted_client = @import("ai/scripted_client.zig");
pub const tool_schema = @import("ai/tool_schema.zig");
pub const websocket = @import("websocket");
pub const openai_compatible = @import("ai/openai_compatible.zig");
pub const provider_headers = @import("ai/provider_headers.zig");
pub const text_tool_call = @import("ai/text_tool_call.zig");
pub const response_policy = @import("ai/response_policy.zig");

pub const Tool = tools_common.Tool;

/// Schema-only representation of an MCP tool, used for serialization into
/// the provider's `tools` JSON array. MCP tools lack the `run`/`display`
/// function pointers that `Tool` requires — they are dispatched through the
/// MCP transport instead.
pub const McpToolSchema = struct {
    name: []const u8,
    description: []const u8,
    schema: tools_common.Schema,
    /// The server's original `inputSchema` as raw JSON (lossless). Borrowed
    /// from the client's `McpTool` — the manager must outlive the slice, the
    /// same contract as `name` and `description`. Null when the server sent
    /// no object-typed `inputSchema`.
    raw_input_schema: ?[]const u8 = null,
};

/// Reasoning-effort levels live in their own leaf module
/// (`ai/reasoning_effort.zig`) so config imports the vocabulary without
/// pulling in the wire stack. The schema enums are cross-checked by that
/// module's tests.
pub const ReasoningEffort = @import("ai/reasoning_effort.zig").ReasoningEffort;

pub const ReasoningSummary = enum {
    auto,
    concise,
    detailed,

    pub fn label(self: ReasoningSummary) []const u8 {
        return @tagName(self);
    }
};

pub const Reasoning = struct {
    effort: ?ReasoningEffort = .medium,
    summary: ?ReasoningSummary = .auto,
};

/// Wire-format dialect: which vendor-specific request fields a provider
/// accepts beyond the baseline OpenAI Chat Completions schema. Providers
/// not explicitly mapped fall through to `.minimal`, which sends only
/// universally-safe fields (`reasoning_effort` for reasoning control).
pub const WireDialect = enum {
    /// OpenAI native: `prompt_cache_key` ✓, `reasoning_effort` ✓.
    openai,
    /// OpenRouter: top-level `cache_control` (auto breakpoint) ✓,
    /// native `session_id` (sticky routing) ✓, `reasoning` object with
    /// `effort`+`summary` ✓, `reasoning_effort` shorthand ✓.
    openrouter,
    /// Qwen / DashScope: top-level `enable_thinking` ✓,
    /// `reasoning_effort` ✓.
    dashscope,
    /// Safe default for Ollama, Groq, vLLM, Together, DeepSeek, and
    /// any unknown provider. Only `reasoning_effort` is emitted; all
    /// vendor-specific cache/thinking fields are suppressed.
    minimal,

    /// Resolve the wire dialect from available provider identity.
    /// First match wins: builtin enum → dynamic id string → base URL
    /// heuristic → `.minimal` fallback.
    pub fn resolve(
        builtin: ?@import("config/provider.zig").Provider,
        provider_id: []const u8,
        base_url: []const u8,
    ) WireDialect {
        // 1. Builtin provider enum.
        if (builtin) |p| {
            return switch (p) {
                .openai => .openai,
                .openrouter => .openrouter,
                .alibaba => .dashscope,
                else => .minimal,
            };
        }
        // 2. Dynamic provider id (models.dev registry key).
        const id_lower = provider_id;
        if (std.mem.eql(u8, id_lower, "openrouter")) return .openrouter;
        if (std.mem.eql(u8, id_lower, "openai")) return .openai;
        if (std.mem.eql(u8, id_lower, "dashscope") or
            std.mem.eql(u8, id_lower, "qwen") or
            std.mem.eql(u8, id_lower, "tongyi") or
            std.mem.eql(u8, id_lower, "alibaba")) return .dashscope;
        // 3. Base URL heuristic (covers user-defined providers).
        if (std.mem.indexOf(u8, base_url, "openrouter.ai") != null) return .openrouter;
        if (std.mem.indexOf(u8, base_url, "api.openai.com") != null) return .openai;
        // DashScope / Qwen-compatible gateways serve Alibaba Qwen models and
        // require the `enable_thinking` field instead of `reasoning_effort`
        // (the latter returns HTTP 400). Match both the official endpoint and
        // known third-party gateways that proxy Qwen (runinfra.ai).
        if (std.mem.indexOf(u8, base_url, "dashscope.aliyuncs.com") != null or
            std.mem.indexOf(u8, base_url, "aliyuncs.com") != null or
            std.mem.indexOf(u8, base_url, "runinfra.ai") != null) return .dashscope;
        // 4. Safe fallback.
        return .minimal;
    }

    /// Whether top-level `cache_control` (automatic breakpoint) should be
    /// emitted. OpenRouter applies the cache directive at the request level,
    /// auto-marking the last cacheable block; this supersedes the old
    /// message-level (system-only) approach.
    pub fn allowsTopLevelCacheControl(self: WireDialect) bool {
        return self == .openrouter;
    }

    /// Whether the native top-level `session_id` (sticky provider routing +
    /// cache grouping) should be emitted instead of OpenAI's
    /// `prompt_cache_key`. OpenRouter's `session_id` doubles as a cache key
    /// and an observability/routing key.
    pub fn usesNativeSessionId(self: WireDialect) bool {
        return self == .openrouter;
    }

    /// Whether top-level `prompt_cache_key` should be emitted. Used by the
    /// OpenAI-native dialect only — OpenRouter uses `session_id` instead.
    pub fn allowsPromptCacheKey(self: WireDialect) bool {
        return self == .openai;
    }

    /// Whether top-level `enable_thinking` (DashScope-style) should be
    /// used instead of the standard `reasoning_effort` field.
    pub fn usesEnableThinking(self: WireDialect) bool {
        return self == .dashscope;
    }
};

/// Mirrored defaults for `Config` fields that `runtime.zig` re-supplies via
/// `orelse` fallbacks — one source so the fallbacks can never drift from the
/// field defaults below.
pub const default_request_timeout_seconds: u32 = 300;
pub const default_max_parallel_tool_calls: u32 = 16;
/// Default retry budget for transient HTTP head errors (429 rate limits and
/// 5xx server failures). Two retries handle brief cloud-provider hiccups in
/// interactive coding sessions without stalling the turn for minutes.
pub const default_max_retries: u32 = 2;
/// Default initial backoff delay in milliseconds for transient HTTP retries.
/// Doubles per attempt up to `http.retry_max_delay_ms` (8000 ms).
pub const default_retry_base_delay_ms: u64 = 500;
/// The wire-level system prompt when a caller supplies none. Chat clients
/// leave this in place (the agent prompt lives in history); the runtime's
/// attach plan overrides it for adapters that carry the agent prompt on the
/// wire.
pub const default_system_prompt: []const u8 = "You are a helpful assistant.";

pub const Config = struct {
    /// Explicit inbound field semantics for a provider/model or proxy quirk.
    /// Null resolves from provider identity, independently of WireDialect.
    response_policy: ?@import("ai/response_policy.zig").Policy = null,
    /// Provider key (auth-key id for openai_compatible, config key for a
    /// builtin) of the connection this config describes. Borrowed through
    /// client initialization; clients that retain the config copy it. This
    /// display hint lets the TUI show the actual provider after resume, when
    /// cached_config may lag. Empty means "derive from config".
    provider_name: []const u8 = "",
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    tools: []const Tool = &.{},
    mcp_tools: []const McpToolSchema = &.{},
    reasoning: ?Reasoning = .{},
    /// Maximum tokens per generation turn. Sent as `max_tokens` in the
    /// request body when non-null. Sourced from per-model config
    /// (`providers.<name>.models.<id>.maxOutputTokens`) or global
    /// `context.maxOutputTokens`.
    max_output_tokens: ?u32 = null,
    /// Upper bound on parallel tool calls the stream parser will accept.
    /// Providers that exceed this get a logged error instead of silent
    /// truncation. Hard array capacity is 64; this is the runtime gate.
    max_parallel_tool_calls: u32 = default_max_parallel_tool_calls,
    /// Socket-level read timeout in seconds for streaming responses.
    /// Prevents indefinite hangs when the server stops mid-stream.
    request_timeout_seconds: u32 = default_request_timeout_seconds,
    /// Structured-outputs mode. `true` only works against the OpenAI API;
    /// gateways (OpenRouter/Ollama/vLLM/Together) reject or silently break
    /// strict schemas, which disables function-calling — the model then
    /// emits tool calls as plain text instead of `tool_calls` deltas.
    /// Default `false` keeps tool-calling working everywhere.
    strict: bool = false,
    /// Wire-format dialect: gates vendor-specific request fields
    /// (`cache_control`, `prompt_cache_key`, `enable_thinking`).
    /// Resolved at client-attach time from provider identity.
    /// Default `.minimal` is safe for all providers.
    wire_dialect: WireDialect = .minimal,
    /// Whether the active model is a reasoning model (o-series, gpt-5, etc.),
    /// from the runtime models.dev registry. Reasoning models ignore the
    /// legacy `max_tokens` field, so the OpenAI-native dialect emits
    /// `max_completion_tokens` instead. Default `false` — the safe direction.
    is_reasoning_model: bool = false,
    /// Disable provider prompt-caching fields entirely (C1). When true,
    /// neither top-level `cache_control` nor native `session_id` (OpenRouter)
    /// nor `prompt_cache_key` (OpenAI) is emitted, in BOTH wire clients
    /// (chat-completions and Responses API), regardless of dialect. Use for
    /// OpenRouter models that reject these fields with HTTP 400 (some `:free`
    /// / gateway-fronted models). The flag is the durable
    /// escape hatch; C2's downgrade retry auto-recovers for users who
    /// haven't set it.
    disable_prompt_cache: bool = false,
    /// Maximum number of retries for transient HTTP errors (429 + 5xx).
    /// 0 disables retries entirely (single attempt — the legacy behavior).
    /// Only head-phase statuses are retried; once the response body streams,
    /// an error is never retried (partial deltas may already be visible).
    max_retries: u32 = default_max_retries,
    /// Base delay for exponential retry backoff, in milliseconds. The actual
    /// delay is `base * 2^attempt`, capped; a server-sent `Retry-After` header
    /// (integer seconds) takes precedence over the backoff.
    retry_base_delay_ms: u64 = default_retry_base_delay_ms,
    account_id: []const u8 = "",
    session_id: []const u8 = "",
    /// Resolved provider headers for this client: provider-required auto
    /// headers (OpenCode Zen routing, OpenRouter attribution) merged with
    /// the user's `providers.<name>.headers`, user winning on name
    /// collision (`provider_headers.build`, called once at attach time —
    /// `{env:VAR}` placeholders are already expanded by then). BORROWED at
    /// init: each client deep-dupes what it keeps via
    /// `provider_headers.cloneHeaders`.
    headers: []const provider_headers.Header = &.{},
    system_prompt: []const u8 = default_system_prompt,
};

pub const Role = enum {
    system,
    user,
    assistant,
    tool,

    pub fn label(self: Role) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(role: []const u8) !Role {
        if (std.mem.eql(u8, role, "system")) return .system;
        if (std.mem.eql(u8, role, "user")) return .user;
        if (std.mem.eql(u8, role, "assistant")) return .assistant;
        if (std.mem.eql(u8, role, "tool")) return .tool;
        return error.InvalidRole;
    }
};

pub const TextBlock = struct {
    text: []u8,
    responses_item_id: ?[]u8 = null,
    responses_phase: ?[]u8 = null,

    pub fn deinit(self: *TextBlock, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        if (self.responses_item_id) |id| gpa.free(id);
        if (self.responses_phase) |phase| gpa.free(phase);
        self.* = undefined;
    }
};

pub const ImageBlock = struct {
    mime_type: []u8,
    data_base64: []u8,

    pub fn deinit(self: *ImageBlock, gpa: std.mem.Allocator) void {
        gpa.free(self.mime_type);
        gpa.free(self.data_base64);
        self.* = undefined;
    }
};

pub const ReasoningBlock = struct {
    text: []u8,
    responses_item_json: ?[]u8 = null,

    pub fn deinit(self: *ReasoningBlock, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        if (self.responses_item_json) |json| gpa.free(json);
        self.* = undefined;
    }
};

/// Branded wrapper for an LLM-generated tool call identifier. Carries an
/// owned `[]u8` slice. The brand prevents accidental cross-wiring with
/// other `[]u8` id fields (e.g. `model_id`, `account_id`) at call sites
/// across module boundaries. Use `.slice()` to bridge to `[]const u8`
/// parameters; use `.value` for direct `gpa.free` / `gpa.dupe`.
pub const CallId = struct {
    value: []u8,

    pub fn slice(self: *const CallId) []const u8 {
        return self.value;
    }
};

pub const ToolCall = struct {
    call_id: CallId,
    responses_item_id: ?[]u8 = null,
    name: []u8,
    arguments: []u8,

    pub fn deinit(self: *ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(self.call_id.value);
        if (self.responses_item_id) |id| gpa.free(id);
        gpa.free(self.name);
        gpa.free(self.arguments);
        self.* = undefined;
    }
};

pub const ContentBlock = union(enum) {
    text: TextBlock,
    refusal: TextBlock,
    image: ImageBlock,
    reasoning: ReasoningBlock,
    tool_call: ToolCall,

    pub fn deinit(self: *ContentBlock, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .text, .refusal => |*block| block.deinit(gpa),
            .image => |*block| block.deinit(gpa),
            .reasoning => |*block| block.deinit(gpa),
            .tool_call => |*block| block.deinit(gpa),
        }
        self.* = undefined;
    }

    /// Error set for decoding a block from Zay's persistence JSON.
    pub const DecodeError = error{CorruptPayload} || std.mem.Allocator.Error;

    /// Encode and decode for Zay's canonical *persistence* JSON — the form the
    /// session store keeps on disk. This is NOT a provider's wire format;
    /// adapters in `ai/` own those. The two directions live together so a new
    /// variant cannot be added to one without the other (a round-trip test in
    /// session.zig guards the symmetry). If versioned/migrated payloads ever
    /// arrive, introduce a codec module that wraps these rather than spreading
    /// the version envelope across both halves.
    pub fn writeJson(self: ContentBlock, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .text, .refusal => |text| {
                try writer.writeAll(if (self == .refusal) "{\"type\":\"refusal\",\"text\":" else "{\"type\":\"text\",\"text\":");
                try std.json.Stringify.value(@as([]const u8, text.text), .{}, writer);
                if (text.responses_item_id) |id| {
                    try writer.writeAll(",\"responses_item_id\":");
                    try std.json.Stringify.value(id, .{}, writer);
                }
                if (text.responses_phase) |phase| {
                    try writer.writeAll(",\"responses_phase\":");
                    try std.json.Stringify.value(phase, .{}, writer);
                }
                try writer.writeByte('}');
            },
            .image => |image| {
                try writer.writeAll("{\"type\":\"image\",\"mime_type\":");
                try std.json.Stringify.value(image.mime_type, .{}, writer);
                try writer.writeAll(",\"data_base64\":");
                try std.json.Stringify.value(image.data_base64, .{}, writer);
                try writer.writeByte('}');
            },
            .reasoning => |reasoning| {
                try writer.writeAll("{\"type\":\"reasoning\",\"text\":");
                try std.json.Stringify.value(@as([]const u8, reasoning.text), .{}, writer);
                if (reasoning.responses_item_json) |json| {
                    try writer.writeAll(",\"responses_item_json\":");
                    try std.json.Stringify.value(json, .{}, writer);
                }
                try writer.writeByte('}');
            },
            .tool_call => |call| {
                try writer.writeAll("{\"type\":\"tool_call\",\"call_id\":");
                try std.json.Stringify.value(call.call_id.slice(), .{}, writer);
                if (call.responses_item_id) |id| {
                    try writer.writeAll(",\"responses_item_id\":");
                    try std.json.Stringify.value(id, .{}, writer);
                }
                try writer.writeAll(",\"name\":");
                try std.json.Stringify.value(call.name, .{}, writer);
                try writer.writeAll(",\"arguments\":");
                try std.json.Stringify.value(call.arguments, .{}, writer);
                try writer.writeByte('}');
            },
        }
    }

    pub fn fromJson(gpa: std.mem.Allocator, value: std.json.Value) DecodeError!ContentBlock {
        if (value != .object) return error.CorruptPayload;
        const kind = value.object.get("type") orelse return error.CorruptPayload;
        if (kind != .string) return error.CorruptPayload;
        if (std.mem.eql(u8, kind.string, "text") or std.mem.eql(u8, kind.string, "refusal")) {
            const text = value.object.get("text") orelse return error.CorruptPayload;
            const text_str = if (text == .string)
                try gpa.dupe(u8, text.string)
            else if (text == .array)
                try jsonByteArrayToString(gpa, text.array.items)
            else
                return error.CorruptPayload;
            errdefer gpa.free(text_str);

            const responses_item_id = try jsonOptionalString(gpa, value, "responses_item_id");
            errdefer if (responses_item_id) |id| gpa.free(id);

            const responses_phase = try jsonOptionalString(gpa, value, "responses_phase");

            const block: TextBlock = .{
                .text = text_str,
                .responses_item_id = responses_item_id,
                .responses_phase = responses_phase,
            };
            return if (std.mem.eql(u8, kind.string, "refusal")) .{ .refusal = block } else .{ .text = block };
        }
        if (std.mem.eql(u8, kind.string, "image")) {
            const mime = value.object.get("mime_type") orelse return error.CorruptPayload;
            const data = value.object.get("data_base64") orelse return error.CorruptPayload;
            if (mime != .string) return error.CorruptPayload;
            if (data != .string) return error.CorruptPayload;
            const mime_type = try gpa.dupe(u8, mime.string);
            errdefer gpa.free(mime_type);
            const data_base64 = try gpa.dupe(u8, data.string);
            return .{ .image = .{ .mime_type = mime_type, .data_base64 = data_base64 } };
        }
        if (std.mem.eql(u8, kind.string, "reasoning")) {
            const text = value.object.get("text") orelse return error.CorruptPayload;
            const text_str = if (text == .string)
                try gpa.dupe(u8, text.string)
            else if (text == .array)
                try jsonByteArrayToString(gpa, text.array.items)
            else
                return error.CorruptPayload;
            errdefer gpa.free(text_str);

            const responses_item_json = try jsonOptionalString(gpa, value, "responses_item_json");
            return .{ .reasoning = .{ .text = text_str, .responses_item_json = responses_item_json } };
        }
        if (std.mem.eql(u8, kind.string, "tool_call")) {
            const call_id = value.object.get("call_id") orelse return error.CorruptPayload;
            const name = value.object.get("name") orelse return error.CorruptPayload;
            const arguments = value.object.get("arguments") orelse return error.CorruptPayload;
            if (call_id != .string) return error.CorruptPayload;
            if (name != .string) return error.CorruptPayload;
            if (arguments != .string) return error.CorruptPayload;
            const call_id_str = try gpa.dupe(u8, call_id.string);
            errdefer gpa.free(call_id_str);
            const responses_item_id = try jsonOptionalString(gpa, value, "responses_item_id");
            errdefer if (responses_item_id) |id| gpa.free(id);
            const name_str = try gpa.dupe(u8, name.string);
            errdefer gpa.free(name_str);
            const arguments_str = try gpa.dupe(u8, arguments.string);
            return .{ .tool_call = .{
                .call_id = .{ .value = call_id_str },
                .responses_item_id = responses_item_id,
                .name = name_str,
                .arguments = arguments_str,
            } };
        }
        return error.CorruptPayload;
    }
};

/// Dupe an optional string field from a JSON object. Returns null when absent,
/// `error.CorruptPayload` when present but not a string.
fn jsonOptionalString(gpa: std.mem.Allocator, value: std.json.Value, name: []const u8) ContentBlock.DecodeError!?[]u8 {
    const field = value.object.get(name) orelse return null;
    if (field != .string) return error.CorruptPayload;
    return try gpa.dupe(u8, field.string);
}

fn jsonByteArrayToString(gpa: std.mem.Allocator, items: []const std.json.Value) ContentBlock.DecodeError![]u8 {
    var buf = try gpa.alloc(u8, items.len);
    errdefer gpa.free(buf);
    for (items, 0..) |item, i| {
        if (item != .integer or item.integer < 0 or item.integer > 255) return error.CorruptPayload;
        buf[i] = @intCast(item.integer);
    }
    return buf;
}

fn reencode(gpa: std.mem.Allocator, block: ContentBlock) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try block.writeJson(&out.writer);
    return out.toOwnedSlice();
}

test "ContentBlock JSON round-trips every variant" {
    const gpa = std.testing.allocator;
    var blocks = [_]ContentBlock{
        .{ .text = .{ .text = try gpa.dupe(u8, "hello"), .responses_item_id = try gpa.dupe(u8, "id1"), .responses_phase = try gpa.dupe(u8, "final") } },
        .{ .refusal = .{ .text = try gpa.dupe(u8, "declined"), .responses_item_id = try gpa.dupe(u8, "id2") } },
        .{ .image = .{ .mime_type = try gpa.dupe(u8, "image/png"), .data_base64 = try gpa.dupe(u8, "AAAA") } },
        .{ .reasoning = .{ .text = try gpa.dupe(u8, "thinking"), .responses_item_json = try gpa.dupe(u8, "{}") } },
        .{ .tool_call = .{ .call_id = .{ .value = try gpa.dupe(u8, "c1") }, .name = try gpa.dupe(u8, "bash"), .arguments = try gpa.dupe(u8, "{}") } },
    };
    defer for (&blocks) |*block| block.deinit(gpa);

    for (blocks) |block| {
        const json = try reencode(gpa, block);
        defer gpa.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
        defer parsed.deinit();
        var decoded = try ContentBlock.fromJson(gpa, parsed.value);
        defer decoded.deinit(gpa);
        // Decoding then re-encoding must reproduce the bytes exactly — proving
        // the two halves stay symmetric.
        const round_tripped = try reencode(gpa, decoded);
        defer gpa.free(round_tripped);
        try std.testing.expectEqualStrings(json, round_tripped);
    }
}

test "ContentBlock.fromJson rejects malformed payloads" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "\"not an object\"",
        "{}",
        "{\"type\":\"text\"}",
        "{\"type\":\"bogus\"}",
        "{\"type\":\"text\",\"text\":5}",
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, case, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.CorruptPayload, ContentBlock.fromJson(gpa, parsed.value));
    }
}

/// One entry in the conversation projection. Variants make illegal
/// combinations unrepresentable: a `.user` message cannot have a
/// `call_id`, a `.tool` message must have one. `text()` and `deinit()`
/// are the only cross-variant accessors; everything else touches a
/// specific variant via a tag switch.
pub const ChatMessage = union(enum) {
    system: struct {
        content: []ContentBlock,
    },
    user: struct {
        content: []ContentBlock,
    },
    assistant: struct {
        content: []ContentBlock,
    },
    tool: struct {
        call_id: CallId,
        content: []ContentBlock,
        display_label: ?[]u8 = null,
        failed: bool = false,
    },

    /// The first text or refusal block in the message's content. Returns "" when
    /// the message is non-text (e.g. all tool calls or images).
    pub fn text(self: ChatMessage) []const u8 {
        const content: []const ContentBlock = switch (self) {
            inline .system, .user, .assistant => |m| m.content,
            .tool => |t| t.content,
        };
        for (content) |block| switch (block) {
            .text, .refusal => |part| return part.text,
            else => {},
        };
        return "";
    }

    /// The Role corresponding to this variant. Useful for serialization
    /// and for the few call sites that need to switch on role without
    /// caring about the variant payload.
    pub fn role(self: ChatMessage) Role {
        return switch (self) {
            .system => .system,
            .user => .user,
            .assistant => .assistant,
            .tool => .tool,
        };
    }

    /// Free every owned buffer. Safe to call on undefined memory
    /// after — `self.* = undefined` poisons the slot for use-after-free
    /// detection.
    pub fn deinit(self: *ChatMessage, gpa: std.mem.Allocator) void {
        switch (self.*) {
            inline .system, .user, .assistant => |*m| freeBlocks(gpa, m.content),
            .tool => |*t| {
                gpa.free(t.call_id.value);
                if (t.display_label) |label| gpa.free(label);
                freeBlocks(gpa, t.content);
            },
        }
        self.* = undefined;
    }

    fn freeBlocks(gpa: std.mem.Allocator, blocks: []ContentBlock) void {
        for (blocks) |*block| block.deinit(gpa);
        gpa.free(blocks);
    }
};

test "ChatMessage text reads refusal payload and preserves first text order" {
    const gpa = std.testing.allocator;
    const blocks = try gpa.alloc(ContentBlock, 2);
    blocks[0] = .{ .refusal = .{ .text = try gpa.dupe(u8, "Declined") } };
    blocks[1] = .{ .text = .{ .text = try gpa.dupe(u8, "Alternative") } };
    var message: ChatMessage = .{ .assistant = .{ .content = blocks } };
    defer message.deinit(gpa);
    try std.testing.expectEqualStrings("Declined", message.text());
    std.mem.swap(ContentBlock, &blocks[0], &blocks[1]);
    try std.testing.expectEqualStrings("Alternative", message.text());
}

/// A read-only view of one message destined for the model request.
///
/// Unchanged messages are BORROWED straight from the ContextManager — no byte
/// copy, so base64 images are never duplicated per turn. Only pruned
/// historical tool messages (older than the keep-recent cutoff) are OWNED
/// copies produced by `context_assembly.pruneHistoricalToolResultsViews`.
/// `freePrunedViews` releases only the `.owned` variants.
///
/// Borrowed pointers are valid for the duration of the synchronous
/// `client.prompt` call: the manager appends messages only AFTER the call
/// returns (`takeAssistantMessage`/`takeToolResults`), never mid-call.
pub const MessageView = union(enum) {
    /// Points into the ContextManager's live message list; we do not own it.
    borrowed: *const ChatMessage,
    /// A pruned historical tool message; we own it and free it.
    owned: ChatMessage,

    /// The message this view refers to. `.borrowed` aliases the live message;
    /// `.owned` is the pruned copy stored in the view.
    pub fn message(self: *const MessageView) *const ChatMessage {
        return switch (self.*) {
            .borrowed => |m| m,
            .owned => |*m| m,
        };
    }
};

/// Token accounting for one model response, normalized across provider
/// dialects. Chat Completions reports `prompt_tokens`/`completion_tokens`;
/// the Responses API reports `input_tokens`/`output_tokens`. We store the
/// neutral `input`/`output` naming and parse each dialect at its adapter
/// boundary (see `boundary-discipline`).
///
/// `cached_input_tokens` is a *subset* of `input_tokens` (already counted in
/// it) and is informational only: a cached prompt is still re-sent in full,
/// so it never reduces the size used for context-overflow math.
pub const Usage = struct {
    input_tokens: u32,
    output_tokens: u32,
    total_tokens: u32,
    cached_input_tokens: u32 = 0,
    reasoning_tokens: u32 = 0,
};

/// Clamp a provider-reported token count (an arbitrary JSON integer parsed at
/// an adapter boundary) into the `u32` domain `Usage` uses. Negative or absurd
/// values collapse to the nearest representable bound rather than wrapping.
pub fn clampTokenCount(value: i64) u32 {
    if (value < 0) return 0;
    if (value > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(value);
}

/// Terminal `finish_reason` from a chat-completions choice (the last
/// non-null value in the stream wins). `null` means the provider never sent
/// one (older gateways, keep-alive-only streams). `.length` — the response
/// was severed by the output token cap — is the actionable one: for
/// tool-calling models the cut usually lands after the prose and before the
/// tool_call section, ending the turn as a text-only message that looks
/// complete. `.tool_calls` is the normal end for a tool-calling response.
pub const FinishReason = enum { stop, length, tool_calls, content_filter, other };

pub const Turn = struct {
    assistant: ChatMessage,
    /// Token usage for this turn, when the provider reported it. `null` means
    /// the provider omitted usage (e.g. a streaming OpenAI-compatible endpoint
    /// without `stream_options.include_usage`); the budget falls back to a
    /// size estimate in that case.
    usage: ?Usage = null,
    /// Terminal reason reported by the provider, when any. Rides the Turn
    /// (like `usage`) rather than the stream observer: it arrives on the
    /// final chunk and has no per-delta semantics. Both wire clients
    /// populate it: chat-completions parses `finish_reason`; the Responses
    /// API maps `response.incomplete`'s `incomplete_details.reason`
    /// (`max_output_tokens` → `.length`).
    finish_reason: ?FinishReason = null,
    /// Number of tool calls the parser dropped because their arguments payload
    /// was severed by the provider (name+id arrived, no argument bytes
    /// streamed). Zero when the turn carried no truncation. The agent uses
    /// this to break the dispatch-loop signature: the model keeps re-emitting
    /// {} calls because it never learns its arguments were dropped.
    tool_calls_truncated: u32 = 0,

    pub fn deinit(self: *Turn, gpa: std.mem.Allocator) void {
        self.assistant.deinit(gpa);
        self.* = undefined;
    }
};

pub const ToolDelta = struct {
    index: u32,
    name: []const u8,
    arguments: []const u8,
};

pub const NoopCtx = struct {};

/// Typed stream observer — generic over the consumer's context type.
/// Replaces the old `*anyopaque` + `@ptrCast` vtable. Callers pass their
/// own ctx type; the callbacks receive it typed.
pub fn StreamObserver(comptime Ctx: type) type {
    return struct {
        ctx: *Ctx,
        on_content: *const fn (*Ctx, []const u8) anyerror!void,
        on_reasoning: *const fn (*Ctx, []const u8) anyerror!void,
        on_tool_delta: *const fn (*Ctx, ToolDelta) anyerror!void,
        on_delta_end: *const fn (*Ctx) anyerror!void,
    };
}

var noop_ctx: NoopCtx = .{};

/// Noop callbacks typed over any context — the fillers behind `noopObserver`
/// (and `streamNoop`). Test fixtures with one or two real handlers build on
/// `noopObserver` and override only the slots they observe.
fn NoopFns(comptime Ctx: type) type {
    return struct {
        fn noopBytes(_: *Ctx, _: []const u8) anyerror!void {}
        fn noopToolDelta(_: *Ctx, _: ToolDelta) anyerror!void {}
        fn noopVoid(_: *Ctx) anyerror!void {}
    };
}

/// A `StreamObserver(Ctx)` whose four slots are noops. The production
/// fire-and-forget path is `streamNoop()`; test fixtures with a real
/// handler override individual slots on the returned value.
pub fn noopObserver(comptime Ctx: type, ctx: *Ctx) StreamObserver(Ctx) {
    const Fns = NoopFns(Ctx);
    return .{
        .ctx = ctx,
        .on_content = Fns.noopBytes,
        .on_reasoning = Fns.noopBytes,
        .on_tool_delta = Fns.noopToolDelta,
        .on_delta_end = Fns.noopVoid,
    };
}

/// Noop stream observer for fire-and-forget prompts. Use `streamNoop()`.
pub fn streamNoop() StreamObserver(NoopCtx) {
    return noopObserver(NoopCtx, &noop_ctx);
}

/// Whether `T` (or `*T`) is structurally a `StreamObserver(Ctx)` for the
/// `Ctx` its `ctx` field points at: `ctx` is a pointer and every callback
/// slot has the exact fn-pointer type that `Ctx` implies. The pure
/// predicate behind `validateStreamObserver`; also the runnable negative
/// test's subject, since a `@compileError` path cannot be asserted from a
/// test in-process.
pub fn conformsStreamObserver(comptime T0: type) bool {
    const T = if (@typeInfo(T0) == .pointer) @typeInfo(T0).pointer.child else T0;
    if (@typeInfo(T) != .@"struct") return false;
    comptime var ctx_type: ?type = null;
    inline for (@typeInfo(T).@"struct".fields) |field| {
        comptime if (std.mem.eql(u8, field.name, "ctx")) {
            ctx_type = field.type;
        };
    }
    const ct = ctx_type orelse return false;
    if (@typeInfo(ct) != .pointer) return false;
    const Ctx = @typeInfo(ct).pointer.child;
    inline for (@typeInfo(StreamObserver(Ctx)).@"struct".fields) |expected_field| {
        var slot_ok = false;
        inline for (@typeInfo(T).@"struct".fields) |field| {
            if (std.mem.eql(u8, field.name, expected_field.name) and field.type == expected_field.type) {
                slot_ok = true;
            }
        }
        if (!slot_ok) return false;
    }
    return true;
}

/// Named compile-time contract for the stream-observer seam, mirroring
/// `shell.validateBackend`: a mistyped or incomplete observer fails at the
/// stream-adapter root (`responses_events.processJson`,
/// `stream_parser.readStream`) with this message instead of a deep
/// template error inside a delta handler. Internal helpers stay `anytype`
/// because the concrete observer type is fixed once at the root.
pub fn validateStreamObserver(comptime T: type) void {
    if (!conformsStreamObserver(T)) {
        @compileError("stream observer must be a StreamObserver(Ctx): declare `ctx: *Ctx` plus `on_content`, `on_reasoning`, `on_tool_delta`, and `on_delta_end` fn-pointer slots matching StreamObserver(Ctx)'s field types");
    }
}
pub const LanguageModel = union(enum) {
    none,
    codex_responses: *codex_responses.Client,
    openai_compatible: *openai_compatible.Client,
    responses: *responses_core.Client,
    /// In-memory scripted adapter — the test seam (see `scripted_client`).
    /// Never attached in production; agent-level tests use it instead of
    /// real sockets.
    scripted: *scripted_client.Client,

    /// The uniform three-method client contract: `prompt`, `errorDetail`,
    /// `updateTools`. `inline else` makes the contract structural — a new tag
    /// without the methods fails to compile here instead of at runtime.
    pub fn prompt(
        self: LanguageModel,
        messages: []const MessageView,
        observer: anytype,
    ) !Turn {
        return switch (self) {
            .none => error.NoProviderConnected,
            inline else => |c| c.prompt(messages, observer),
        };
    }

    pub fn lastErrorDetail(self: LanguageModel) ?[]const u8 {
        return switch (self) {
            .none => null,
            inline else => |c| c.errorDetail(),
        };
    }

    /// Count the current wire catalog, including plugin and MCP definitions.
    /// This is the same bytes/4 fallback used for message contents, not a
    /// tokenizer measurement. Provider usage already includes this cost.
    pub fn estimateToolTokens(self: LanguageModel) u32 {
        const json = switch (self) {
            .none, .scripted => return 0,
            .openai_compatible => |c| c.tools_json,
            .responses => |c| c.tools_json,
            .codex_responses => |c| c.core_client.tools_json,
        };
        if (std.mem.eql(u8, json, "[]")) return 0;
        return @intCast(@min(std.math.maxInt(u32), json.len / 4 + @intFromBool(json.len % 4 != 0)));
    }

    /// Push the final, already-deduped tool list into the client. No-op when
    /// no client is connected.
    pub fn updateTools(self: LanguageModel, specs: []const tool_schema.ToolSpec) !void {
        return switch (self) {
            .none => {},
            inline else => |c| c.updateTools(specs),
        };
    }

    /// Refresh wire-level system instructions between requests. Chat history
    /// carries its prompt as a system message; Responses clients own config.
    pub fn updateSystemPrompt(self: LanguageModel, prompt_text: []const u8) !void {
        return switch (self) {
            .none, .openai_compatible, .scripted => {},
            .codex_responses => |c| c.updateSystemPrompt(prompt_text),
            .responses => |c| c.updateSystemPrompt(prompt_text),
        };
    }
};
test "clampTokenCount clamps negative values to zero" {
    try std.testing.expectEqual(@as(u32, 0), clampTokenCount(-1));
    try std.testing.expectEqual(@as(u32, 0), clampTokenCount(-100));
    try std.testing.expectEqual(@as(u32, 0), clampTokenCount(std.math.minInt(i64)));
}

test "clampTokenCount clamps oversized values to max_u32" {
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), clampTokenCount(std.math.maxInt(u32) + 1));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), clampTokenCount(std.math.maxInt(i64)));
}

test "clampTokenCount passes through valid values" {
    try std.testing.expectEqual(@as(u32, 0), clampTokenCount(0));
    try std.testing.expectEqual(@as(u32, 100), clampTokenCount(100));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), clampTokenCount(std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 1_000_000), clampTokenCount(1_000_000));
}

test "WireDialect.resolve maps builtin providers correctly" {
    const provider_mod = @import("config/provider.zig");
    // Builtin enum takes priority.
    try std.testing.expectEqual(WireDialect.openai, WireDialect.resolve(.openai, "", ""));
    try std.testing.expectEqual(WireDialect.openrouter, WireDialect.resolve(.openrouter, "", ""));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(.alibaba, "", ""));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(.ollama, "", ""));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(.ollama_cloud, "", ""));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(.cerebras, "", ""));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(.anthropic, "", ""));
    _ = provider_mod.Provider.openai; // ensure import is used
}

test "WireDialect.resolve maps dynamic provider ids" {
    // No builtin → falls through to id string matching.
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "dashscope", ""));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "qwen", ""));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "tongyi", ""));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "alibaba", ""));
    try std.testing.expectEqual(WireDialect.openrouter, WireDialect.resolve(null, "openrouter", ""));
    try std.testing.expectEqual(WireDialect.openai, WireDialect.resolve(null, "openai", ""));
    // DeepSeek and unknown → minimal.
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(null, "deepseek", ""));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(null, "some-random-provider", ""));
}

test "WireDialect.resolve falls back to base URL heuristic" {
    try std.testing.expectEqual(WireDialect.openrouter, WireDialect.resolve(null, "", "https://openrouter.ai/api/v1"));
    try std.testing.expectEqual(WireDialect.openai, WireDialect.resolve(null, "", "https://api.openai.com/v1"));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "", "https://dashscope.aliyuncs.com/compatible-mode/v1"));
    // Third-party Qwen/DashScope gateways proxy Alibaba Qwen and reject the
    // standard `reasoning_effort` field (HTTP 400) — they must resolve to the
    // `enable_thinking` dialect too. Regression: runinfra.ai returned minimal,
    // so the request failed and the stream parser threw UnexpectedToken.
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "", "https://api.runinfra.ai/v1"));
    try std.testing.expectEqual(WireDialect.dashscope, WireDialect.resolve(null, "", "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"));
    // Unknown URL → minimal.
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(null, "", "https://api.deepseek.com"));
    try std.testing.expectEqual(WireDialect.minimal, WireDialect.resolve(null, "", "http://localhost:11434"));
}

test "WireDialect capability gates" {
    // top-level cache_control: only openrouter
    try std.testing.expect(WireDialect.openrouter.allowsTopLevelCacheControl());
    try std.testing.expect(!WireDialect.openai.allowsTopLevelCacheControl());
    try std.testing.expect(!WireDialect.dashscope.allowsTopLevelCacheControl());
    try std.testing.expect(!WireDialect.minimal.allowsTopLevelCacheControl());
    // native session_id: only openrouter
    try std.testing.expect(WireDialect.openrouter.usesNativeSessionId());
    try std.testing.expect(!WireDialect.openai.usesNativeSessionId());
    try std.testing.expect(!WireDialect.dashscope.usesNativeSessionId());
    try std.testing.expect(!WireDialect.minimal.usesNativeSessionId());
    // prompt_cache_key: openai only (openrouter uses native session_id)
    try std.testing.expect(WireDialect.openai.allowsPromptCacheKey());
    try std.testing.expect(!WireDialect.openrouter.allowsPromptCacheKey());
    try std.testing.expect(!WireDialect.dashscope.allowsPromptCacheKey());
    try std.testing.expect(!WireDialect.minimal.allowsPromptCacheKey());
    // enable_thinking: only dashscope
    try std.testing.expect(WireDialect.dashscope.usesEnableThinking());
    try std.testing.expect(!WireDialect.openai.usesEnableThinking());
    try std.testing.expect(!WireDialect.openrouter.usesEnableThinking());
    try std.testing.expect(!WireDialect.minimal.usesEnableThinking());
}

test "noopObserver fills every slot and overrides compose" {
    const Seen = struct {
        content_count: u32 = 0,

        fn onContent(ctx: *@This(), _: []const u8) anyerror!void {
            ctx.content_count += 1;
        }
    };
    var seen: Seen = .{};
    var observer = noopObserver(Seen, &seen);
    try observer.on_reasoning(observer.ctx, "ignored");
    try observer.on_tool_delta(observer.ctx, .{ .index = 0, .name = "bash", .arguments = "{}" });
    try observer.on_delta_end(observer.ctx);
    try std.testing.expectEqual(@as(u32, 0), seen.content_count);
    observer.on_content = Seen.onContent;
    try observer.on_content(observer.ctx, "counted");
    try std.testing.expectEqual(@as(u32, 1), seen.content_count);
}

test "ContentBlock.fromJson frees partial allocations on corrupt optional fields" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"type\":\"text\",\"text\":\"hello\",\"responses_item_id\":123}",
        "{\"type\":\"text\",\"text\":\"hello\",\"responses_item_id\":\"item_1\",\"responses_phase\":123}",
        "{\"type\":\"reasoning\",\"text\":\"think\",\"responses_item_json\":123}",
        "{\"type\":\"tool_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\",\"responses_item_id\":123}",
    };
    for (cases) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.CorruptPayload, ContentBlock.fromJson(gpa, parsed.value));
    }
}

test "conformsStreamObserver accepts StreamObserver and rejects malformed shapes" {
    const SeenCtx = struct { count: u32 = 0 };
    const MissingDeltaEnd = struct {
        ctx: *SeenCtx,
        on_content: *const fn (*SeenCtx, []const u8) anyerror!void,
        on_reasoning: *const fn (*SeenCtx, []const u8) anyerror!void,
        on_tool_delta: *const fn (*SeenCtx, ToolDelta) anyerror!void,
    };
    const NonPointerCtx = struct {
        ctx: SeenCtx,
        on_content: *const fn (*SeenCtx, []const u8) anyerror!void,
        on_reasoning: *const fn (*SeenCtx, []const u8) anyerror!void,
        on_tool_delta: *const fn (*SeenCtx, ToolDelta) anyerror!void,
        on_delta_end: *const fn (*SeenCtx) anyerror!void,
    };
    const MistypedSlot = struct {
        ctx: *SeenCtx,
        on_content: *const fn (*SeenCtx, []const u8) void,
        on_reasoning: *const fn (*SeenCtx, []const u8) anyerror!void,
        on_tool_delta: *const fn (*SeenCtx, ToolDelta) anyerror!void,
        on_delta_end: *const fn (*SeenCtx) anyerror!void,
    };
    try std.testing.expect(conformsStreamObserver(StreamObserver(SeenCtx)));
    try std.testing.expect(conformsStreamObserver(*StreamObserver(SeenCtx)));
    try std.testing.expect(conformsStreamObserver(@TypeOf(streamNoop())));
    try std.testing.expect(conformsStreamObserver(@TypeOf(noopObserver(SeenCtx, undefined))));
    try std.testing.expect(!conformsStreamObserver(MissingDeltaEnd));
    try std.testing.expect(!conformsStreamObserver(NonPointerCtx));
    try std.testing.expect(!conformsStreamObserver(MistypedSlot));
    try std.testing.expect(!conformsStreamObserver(u32));
    try std.testing.expect(!conformsStreamObserver(struct {}));
    comptime validateStreamObserver(StreamObserver(SeenCtx));
}
