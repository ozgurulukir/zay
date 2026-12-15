//! Fuzz targets for externally supplied bytes.
//!
//! Each `test "fuzz: <target>"` drives one decoder through `std.testing.fuzz`.
//! Under a normal `zig build test` the runner executes only the embedded
//! corpus (plus one empty input), so this file stays fast and deterministic.
//! `zig build fuzz` re-runs the matching test with the compiler's
//! `--fuzz=<budget>` mode (see `scripts/fuzz.py`).
//!
//! The contract every target enforces: arbitrary bytes must produce an error
//! or a decoded value, never a panic, hang, or unbounded allocation.
//!
//! Corpus files are raw, human-readable seeds. `encodeSeed` adds the 4-byte
//! little-endian length prefix `std.testing.Smith.slice` expects when it replays
//! the corpus in a non-fuzz test.

const std = @import("std");

const BoundedAllocator = @import("bounded_allocator.zig").BoundedAllocator;
const zay = @import("zay");

const stream_parser = zay.ai_stream_parser;
const responses_events = zay.ai_responses_events;
const tool_call_args = zay.ai_tool_call_args;
const config_parse = zay.config_parse;
const mcp_transport = zay.mcp_transport;
const plugin_package = zay.plugin_package;
const manifest = zay.lua_manifest;
const skill = zay.skill;
const session_serialize = zay.session_serialize;
const ai = zay.ai;

/// Upper bound on a single generated input. Keeps one fuzz iteration cheap and
/// bounds the parsers' work on pathological input.
const input_bytes_max = 16 * 1024;
/// Upper bound on live heap bytes per fuzz iteration. Exceeding this surfaces
/// as `error.OutOfMemory` and fails the fuzz target.
const alloc_bytes_max = 2 * 1024 * 1024;

fn encodeSeed(comptime raw: []const u8) [4 + raw.len]u8 {
    var out: [4 + raw.len]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], @intCast(raw.len), .little);
    @memcpy(out[4..], raw);
    return out;
}

// Each seed is a top-level array so the corpus slice points at a real global,
// not at a comptime temporary.
const stream_parser_seed = encodeSeed(@embedFile("corpus/stream_parser/seed.txt"));
const stream_parser_chunk_seed = encodeSeed(@embedFile("corpus/stream_parser/chunk.json"));
// Regression seed from the scheduled fuzz crash (issue 844): a choices array
// closed by `}` instead of `]` reached std.json.Scanner.skipValue's unreachable.
const stream_parser_crash_seed = encodeSeed(@embedFile("corpus/stream_parser/crash_object_end.txt"));
const responses_events_seed = encodeSeed(@embedFile("corpus/responses_events/seed.txt"));
const responses_events_name_seed = encodeSeed(@embedFile("corpus/responses_events/event_name.txt"));
const responses_events_usage_seed = encodeSeed(@embedFile("corpus/responses_events/usage_event.json"));
const tool_call_args_seed = encodeSeed(@embedFile("corpus/tool_call_args/seed.txt"));
const config_parse_seed = encodeSeed(@embedFile("corpus/config_parse/seed.json"));
const mcp_transport_seed = encodeSeed(@embedFile("corpus/mcp_transport/seed.json"));
const plugin_package_manifest_seed = encodeSeed(@embedFile("corpus/plugin_package/manifest.lua"));
const plugin_package_receipt_seed = encodeSeed(@embedFile("corpus/plugin_package/receipt.json"));
const skill_frontmatter_seed = encodeSeed(@embedFile("corpus/skill_frontmatter/SKILL.md"));
const session_serialize_seed = encodeSeed(@embedFile("corpus/session_serialize/message.json"));
const session_serialize_blocks_seed = encodeSeed(@embedFile("corpus/session_serialize/content_blocks.json"));

const stream_parser_corpus = [_][]const u8{
    &stream_parser_seed,
    &stream_parser_chunk_seed,
    &stream_parser_crash_seed,
};
const responses_events_corpus = [_][]const u8{
    &responses_events_seed,
    &responses_events_name_seed,
    &responses_events_usage_seed,
};
const tool_call_args_corpus = [_][]const u8{&tool_call_args_seed};
const config_parse_corpus = [_][]const u8{&config_parse_seed};
const mcp_transport_corpus = [_][]const u8{&mcp_transport_seed};
const plugin_package_corpus = [_][]const u8{
    &plugin_package_manifest_seed,
    &plugin_package_receipt_seed,
};
const skill_frontmatter_corpus = [_][]const u8{&skill_frontmatter_seed};
const session_serialize_corpus = [_][]const u8{
    &session_serialize_seed,
    &session_serialize_blocks_seed,
};

fn sliceInput(buf: []u8, smith: *std.testing.Smith) []const u8 {
    return buf[0..smith.slice(buf)];
}

fn failOnOom(err: anyerror) anyerror!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
}

fn fuzzStreamParser(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    // The incremental chunk decoder, on a fresh accumulator.
    {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(gpa);
        var stream: stream_parser.ToolCallStream = .{};
        defer stream.deinit(gpa);
        _ = stream_parser.parseStreamChunk(gpa, input, &content, &reasoning, &stream) catch |err| try failOnOom(err);
    }
    // The same decoder through its observer-emitting wrapper.
    {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(gpa);
        var stream: stream_parser.ToolCallStream = .{};
        defer stream.deinit(gpa);
        stream_parser.processStreamChunk(gpa, input, &content, &reasoning, &stream, ai.streamNoop()) catch |err| try failOnOom(err);
    }
    // The full SSE reader, which frames the byte stream before decoding.
    {
        var seq: u64 = 0;
        var reader: std.Io.Reader = .fixed(input);
        if (stream_parser.readStream(gpa, &reader, ai.streamNoop(), .{ .id_seq = &seq })) |turn_value| {
            var turn = turn_value;
            turn.deinit(gpa);
        } else |err| try failOnOom(err);
    }
}

fn fuzzResponsesEvents(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    {
        var seq: u64 = 0;
        var reader: std.Io.Reader = .fixed(input);
        if (responses_events.run(gpa, &reader, ai.streamNoop(), .{ .id_seq = &seq })) |turn_value| {
            var turn = turn_value;
            turn.deinit(gpa);
        } else |err| try failOnOom(err);
    }

    _ = responses_events.responseEventFromString(input);

    if (std.json.parseFromSlice(std.json.Value, gpa, input, .{})) |parsed| {
        defer parsed.deinit();
        // `parseResponseUsage` requires a JSON object (its contract is a
        // decoded event, not raw bytes).
        if (parsed.value == .object) _ = responses_events.parseResponseUsage(parsed.value);
    } else |err| try failOnOom(err);
}

fn fuzzToolCallArgs(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    _ = tool_call_args.sanitizeToolArguments(input);
    _ = tool_call_args.argumentsAreExecutable(input);
}

fn fuzzConfigParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    if (config_parse.parseConfigBytes(gpa, input)) |config_value| {
        var config = config_value;
        config.deinit(gpa);
    } else |err| try failOnOom(err);
}

fn fuzzMcpTransport(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    if (mcp_transport.parseMessage(gpa, input)) |parsed| {
        var value = parsed;
        value.deinit();
    } else |err| try failOnOom(err);
}

fn fuzzPluginPackage(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    // Manifest bytes are Lua, evaluated in the bounded metadata sandbox.
    if (manifest.evaluate(gpa, input)) |manifest_value| {
        var value = manifest_value;
        value.deinit(gpa);
    } else |err| try failOnOom(err);

    // Receipt bytes are JSON.
    if (plugin_package.parseReceipt(gpa, input)) |parsed| {
        var value = parsed;
        value.deinit();
    } else |err| try failOnOom(err);
}

fn fuzzSkillFrontmatter(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var path_buf: [256]u8 = undefined;
    const raw_path = sliceInput(&path_buf, smith);
    const path = if (raw_path.len == 0) "demo-skill/SKILL.md" else raw_path;
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    if (skill.parseSkillContent(gpa, path, input)) |skill_value| {
        var value = skill_value;
        value.deinit(gpa);
    } else |err| try failOnOom(err);
}

fn fuzzSessionSerialize(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [input_bytes_max]u8 = undefined;
    const input = sliceInput(&buf, smith);
    var bounded: BoundedAllocator = .init(std.testing.allocator, alloc_bytes_max);
    const gpa = bounded.allocator();

    if (session_serialize.jsonToMessage(gpa, input)) |message_value| {
        var message = message_value;
        message.deinit(gpa);
    } else |err| try failOnOom(err);

    if (std.json.parseFromSlice(std.json.Value, gpa, input, .{})) |parsed| {
        defer parsed.deinit();
        if (session_serialize.parseContentBlocks(gpa, parsed.value)) |blocks| {
            session_serialize.freeContentBlocks(gpa, blocks);
        } else |err| try failOnOom(err);
        // `parseToolCalls` requires an object; its absent-key path returns a
        // static empty slice, which `Allocator.free` treats as a no-op.
        if (parsed.value == .object) {
            if (session_serialize.parseToolCalls(gpa, parsed.value)) |calls| {
                for (calls) |call| {
                    var owned = call;
                    owned.deinit(gpa);
                }
                gpa.free(calls);
            } else |err| try failOnOom(err);
        }
    } else |err| try failOnOom(err);
}

test "fuzz: stream_parser" {
    try std.testing.fuzz({}, fuzzStreamParser, .{ .corpus = &stream_parser_corpus });
}

test "fuzz: responses_events" {
    try std.testing.fuzz({}, fuzzResponsesEvents, .{ .corpus = &responses_events_corpus });
}

test "fuzz: tool_call_args" {
    try std.testing.fuzz({}, fuzzToolCallArgs, .{ .corpus = &tool_call_args_corpus });
}

test "fuzz: config_parse" {
    try std.testing.fuzz({}, fuzzConfigParse, .{ .corpus = &config_parse_corpus });
}

test "fuzz: mcp_transport" {
    try std.testing.fuzz({}, fuzzMcpTransport, .{ .corpus = &mcp_transport_corpus });
}

test "fuzz: plugin_package" {
    try std.testing.fuzz({}, fuzzPluginPackage, .{ .corpus = &plugin_package_corpus });
}

test "fuzz: skill_frontmatter" {
    try std.testing.fuzz({}, fuzzSkillFrontmatter, .{ .corpus = &skill_frontmatter_corpus });
}

test "fuzz: session_serialize" {
    try std.testing.fuzz({}, fuzzSessionSerialize, .{ .corpus = &session_serialize_corpus });
}
