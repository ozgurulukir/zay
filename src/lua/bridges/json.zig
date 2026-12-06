//! Lua JSON bridge module — extracted from `plugin_api.zig`.
//!
//! Provides `zay.json_decode` and `zay.json_encode` bridge functions,
//! plus bidirectional conversion between `std.json.Value` and Lua stack values.

const std = @import("std");
const c = @import("c");
const State = @import("../state.zig").State;
const bridge = @import("../bridge.zig");
const execution = @import("../execution.zig");

/// ── zay.json_decode(string) ─────────────────────────────────────────
///
/// Parses a JSON string into a native Lua value (table/string/number/boolean/
/// nil). Returns the value on success, or nil + error message on failure.
pub fn jsonDecode(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const gpa = std.heap.page_allocator;

    const json = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("json_decode: string argument is required");
        return 2;
    };

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch |err| {
        state.pushNil();
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "json_decode: {s}", .{@errorName(err)}) catch "json_decode: parse error";
        state.pushString(msg);
        return 2;
    };
    defer parsed.deinit();

    pushJsonValue(L_ptr, gpa, parsed.value) catch {
        state.pushNil();
        state.pushString("json_decode: failed to push value");
        return 2;
    };
    return 1;
}

/// ── zay.json_encode(value, opts?) ───────────────────────────────────
///
/// Converts a Lua value to a JSON string. `opts` is an optional table with:
///   pretty (bool) — emit indented (indent_2) output for human editing.
/// Returns the JSON string on success, or nil + error message on failure.
pub fn jsonEncode(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const gpa = std.heap.page_allocator;

    // Optional opts table at index 2: { pretty: bool }.
    var pretty: bool = false;
    if (c.lua_gettop(L_ptr) >= 2 and c.lua_istable(L_ptr, 2)) {
        pretty = bridge.getTableBoolean(&state, 2, "pretty") orelse false;
    }

    const out = luaValueToJsonString(gpa, L_ptr, 1, pretty, 0) catch |err| {
        state.pushNil();
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "json_encode: {s}", .{@errorName(err)}) catch "json_encode: failed";
        state.pushString(msg);
        return 2;
    };
    defer gpa.free(out);

    state.pushString(out);
    return 1;
}

/// Maximum recursion depth allowed when encoding Lua values to JSON.
/// Prevents stack overflow on circular tables or deeply nested structures.
pub const max_json_depth: usize = 32;

/// Recursively serialize the Lua value at `index` into a JSON string.
pub fn luaValueToJsonString(
    gpa: std.mem.Allocator,
    L: *c.lua_State,
    index: c_int,
    pretty: bool,
    depth: usize,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try writeLuaValueJson(&aw.writer, L, index, pretty, depth);
    return aw.toOwnedSlice();
}

/// Write one Lua value (at `index`) as JSON into `writer`.
const JsonWriteError = std.Io.Writer.Error || error{PluginExecutionStopped};

/// Honor the dispatch budget while the C-side encode walk runs. The Lua
/// instruction hook never ticks here, so a wide or repetitious table could
/// otherwise allocate output without bound (#772). Memory accounting lives in
/// `execution.checkMemoryLimit` so the instruction hook and this walk share
/// the "0 means unlimited" and finalizer handling (#791).
fn checkpointDispatch(L: *c.lua_State) JsonWriteError!void {
    execution.check(L);
    execution.checkMemoryLimit(L);
    if (execution.stopped(L)) return error.PluginExecutionStopped;
}

fn writeLuaValueJson(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    index: c_int,
    pretty: bool,
    depth: usize,
) JsonWriteError!void {
    try checkpointDispatch(L);
    if (depth >= max_json_depth) {
        try writer.writeAll("null");
        return;
    }

    switch (c.lua_type(L, index)) {
        c.LUA_TNIL => try writer.writeAll("null"),
        c.LUA_TBOOLEAN => try writer.writeAll(if (c.lua_toboolean(L, index) != 0) "true" else "false"),
        c.LUA_TNUMBER => {
            if (c.lua_isinteger(L, index) == 0) {
                const num = c.lua_tonumberx(L, index, null);
                if (!std.math.isFinite(num)) {
                    try writer.writeAll("null");
                    return;
                }
            }
            var len: usize = 0;
            const ptr = c.lua_tolstring(L, index, &len);
            if (ptr) |p| try writer.writeAll(p[0..len]) else try writer.writeAll("0");
        },
        c.LUA_TSTRING => {
            var len: usize = 0;
            const ptr = c.lua_tolstring(L, index, &len) orelse {
                try writer.writeAll("\"\"");
                return;
            };
            try writeJsonString(writer, ptr[0..len]);
        },
        c.LUA_TTABLE => try writeTableJson(writer, L, index, pretty, depth),
        else => try writer.writeAll("null"),
    }
}

/// Quote and escape a byte slice as a JSON string literal.
fn writeJsonString(writer: *std.Io.Writer, s: []const u8) JsonWriteError!void {
    try writer.writeByte('"');
    for (s) |b| switch (b) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0x08 => try writer.writeAll("\\b"),
        0x0c => try writer.writeAll("\\f"),
        else => {
            if (b < 0x20) {
                var hex_buf: [6]u8 = undefined;
                const hex = std.fmt.bufPrint(&hex_buf, "\\u{x:0>4}", .{b}) catch unreachable;
                try writer.writeAll(hex);
            } else {
                try writer.writeByte(b);
            }
        },
    };
    try writer.writeByte('"');
}

/// Serialize a Lua table, inferring array vs object from its key shape.
///
/// The output form must be chosen before any bytes are written, and `lua_next`
/// yields keys in arbitrary order, so a table that mixes array and
/// non-integer keys can only be classified after counting every pair. A fully
/// single-pass encoder is therefore impossible for mixed tables; the counting
/// walk below is the classification. Two cases avoid the extra walk entirely:
/// an empty table (no pairs to classify) and a table with `lua_rawlen == 0`
/// (it cannot be an array, so it must be an object or empty) - the common
/// whole-store round-trip of an object map (#772 item 4).
fn writeTableJson(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    index: c_int,
    pretty: bool,
    depth: usize,
) JsonWriteError!void {
    if (depth >= max_json_depth or c.lua_checkstack(L, 8) == 0) {
        try writer.writeAll("null");
        return;
    }
    const abs_idx = c.lua_absindex(L, index);
    const array_len = c.lua_rawlen(L, abs_idx);

    if (array_len == 0) {
        // No array part: the table can only be an empty array or an object.
        // One `lua_next` peek settles the form without a counting pass; the
        // object writer then continues from that first pair, so the table is
        // walked exactly once.
        c.lua_pushnil(L);
        if (c.lua_next(L, abs_idx) == 0) {
            try writer.writeAll("[]");
            return;
        }
        try writeTableAsObjectPending(writer, L, abs_idx, pretty, depth);
        return;
    }

    // Count every pair: equal to the array length means contiguous integer
    // keys 1..len, so the table is an array; anything else is an object.
    // `array_len > 0` above guarantees at least one pair, so the count cannot
    // come out zero here.
    var total: usize = 0;
    c.lua_pushnil(L);
    while (c.lua_next(L, abs_idx) != 0) {
        c.lua_pop(L, 1);
        total += 1;
        // The instruction hook never ticks during this C walk, so a huge
        // table could otherwise pin the host. Checking every 256 entries
        // keeps `lua_gc` off the per-entry path while still bounding the
        // work between cancellation points (#791).
        if (total % 256 == 0) {
            checkpointDispatch(L) catch |err| {
                c.lua_pop(L, 1); // drop the pending key so the stack stays balanced
                return err;
            };
        }
    }
    std.debug.assert(total > 0);

    if (array_len == total) {
        try writeTableAsArray(writer, L, abs_idx, pretty, depth, @intCast(array_len));
    } else {
        try writeTableAsObject(writer, L, abs_idx, pretty, depth);
    }
}

/// Serialize a table known to have contiguous integer keys 1..len as a JSON array.
fn writeTableAsArray(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    index: c_int,
    pretty: bool,
    depth: usize,
    len: c_int,
) JsonWriteError!void {
    const abs_idx = c.lua_absindex(L, index);
    try writer.writeByte('[');
    var i: c_int = 1;
    while (i <= len) : (i += 1) {
        if (i > 1) try writer.writeByte(',');
        if (pretty) try writeIndent(writer, depth + 1);
        _ = c.lua_rawgeti(L, abs_idx, i);
        try writeLuaValueJson(writer, L, c.lua_gettop(L), pretty, depth + 1);
        c.lua_pop(L, 1);
    }
    if (pretty and len > 0) try writeIndent(writer, depth);
    try writer.writeByte(']');
}

/// Serialize a table as a JSON object, iterating all key/value pairs from
/// scratch.
fn writeTableAsObject(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    index: c_int,
    pretty: bool,
    depth: usize,
) JsonWriteError!void {
    const abs_idx = c.lua_absindex(L, index);
    try writer.writeByte('{');
    var first = true;
    c.lua_pushnil(L);
    while (c.lua_next(L, abs_idx) != 0) {
        try writeObjectPair(writer, L, pretty, depth, &first);
    }
    if (pretty and !first) try writeIndent(writer, depth);
    try writer.writeByte('}');
}

/// Finish an object walk whose first key/value pair is already on the stack
/// (key at -2, value at -1), as left by the `lua_next` peek in
/// `writeTableJson`. Owns the opening brace, so the caller has written
/// nothing yet.
fn writeTableAsObjectPending(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    abs_idx: c_int,
    pretty: bool,
    depth: usize,
) JsonWriteError!void {
    try writer.writeByte('{');
    var first = true;
    try writeObjectPair(writer, L, pretty, depth, &first);
    while (c.lua_next(L, abs_idx) != 0) {
        try writeObjectPair(writer, L, pretty, depth, &first);
    }
    if (pretty and !first) try writeIndent(writer, depth);
    try writer.writeByte('}');
}

/// Emit the pair currently on top of the stack (key at -2, value at -1) as
/// one object member, then pop the value so the key stays for `lua_next`.
fn writeObjectPair(
    writer: *std.Io.Writer,
    L: *c.lua_State,
    pretty: bool,
    depth: usize,
    first: *bool,
) JsonWriteError!void {
    const key_type = c.lua_type(L, -2);
    var num_buf: [64]u8 = undefined;
    var key_buf: ?[]const u8 = null;

    switch (key_type) {
        c.LUA_TSTRING => {
            var klen: usize = 0;
            const kptr = c.lua_tolstring(L, -2, &klen);
            if (kptr) |p| key_buf = p[0..klen];
        },
        c.LUA_TNUMBER => {
            // Do NOT call lua_tolstring directly on key at -2: Lua mutates
            // the key in-place to string on the stack, which corrupts subsequent
            // lua_next calls. Push a temporary copy to convert, copy bytes,
            // and pop the copy immediately.
            c.lua_pushvalue(L, -2);
            var klen: usize = 0;
            const kptr = c.lua_tolstring(L, -1, &klen);
            if (kptr) |p| {
                const slice = p[0..klen];
                if (slice.len <= num_buf.len) {
                    @memcpy(num_buf[0..slice.len], slice);
                    key_buf = num_buf[0..slice.len];
                }
            }
            c.lua_pop(L, 1);
        },
        c.LUA_TBOOLEAN => {
            key_buf = if (c.lua_toboolean(L, -2) != 0) "true" else "false";
        },
        else => {},
    }

    const valid_key = key_buf orelse {
        // Unserializable key: pop value so key remains at top for next lua_next.
        c.lua_pop(L, 1);
        return;
    };

    if (!first.*) try writer.writeByte(',');
    first.* = false;
    if (pretty) try writeIndent(writer, depth + 1);

    try writeJsonString(writer, valid_key);
    if (pretty) try writer.writeAll(": ") else try writer.writeByte(':');
    try writeLuaValueJson(writer, L, c.lua_gettop(L), pretty, depth + 1);
    c.lua_pop(L, 1);
}

/// Write `depth` levels of 2-space indentation (the indent_2 convention).
fn writeIndent(writer: *std.Io.Writer, depth: usize) JsonWriteError!void {
    try writer.writeByte('\n');
    var i: usize = 0;
    while (i < depth) : (i += 1) try writer.writeAll("  ");
}

/// Recursively push a `std.json.Value` onto the Lua stack.
pub fn pushJsonValue(L: *c.lua_State, gpa: std.mem.Allocator, value: std.json.Value) !void {
    const top = c.lua_gettop(L);
    errdefer c.lua_settop(L, top);
    return pushJsonValueDepth(L, gpa, value, 0);
}

fn pushJsonValueDepth(L: *c.lua_State, gpa: std.mem.Allocator, value: std.json.Value, depth: usize) !void {
    if (depth >= max_json_depth) return error.JsonTooDeep;
    if (c.lua_checkstack(L, 4) == 0) return error.LuaStackOverflow;
    switch (value) {
        .null => c.lua_pushnil(L),
        .bool => |b| c.lua_pushboolean(L, if (b) 1 else 0),
        .integer => |i| c.lua_pushinteger(L, i),
        .float => |f| c.lua_pushnumber(L, f),
        .number_string => |s| {
            const num = std.fmt.parseFloat(f64, s) catch {
                _ = c.lua_pushlstring(L, s.ptr, s.len);
                return;
            };
            c.lua_pushnumber(L, num);
        },
        .string => |s| {
            _ = c.lua_pushlstring(L, s.ptr, s.len);
        },
        .array => |items| {
            c.lua_createtable(L, @intCast(items.items.len), 0);
            for (items.items, 0..) |item, i| {
                try pushJsonValueDepth(L, gpa, item, depth + 1);
                c.lua_rawseti(L, -2, @intCast(i + 1));
            }
        },
        .object => |obj| {
            c.lua_createtable(L, 0, @intCast(obj.count()));
            var iter = obj.iterator();
            while (iter.next()) |entry| {
                _ = c.lua_pushlstring(L, entry.key_ptr.ptr, entry.key_ptr.len);
                try pushJsonValueDepth(L, gpa, entry.value_ptr.*, depth + 1);
                _ = c.lua_settable(L, -3);
            }
        },
    }
}

/// Parse a JSON string and push the result onto the Lua stack as a Lua value.
pub fn pushJsonToLua(L: *c.lua_State, gpa: std.mem.Allocator, json: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch return error.InvalidJson;
    defer parsed.deinit();
    try pushJsonValue(L, gpa, parsed.value);
}

// ── Tests ────────────────────────────────────────────────────────────

fn expectLuaOk(L: *State, chunk: [:0]const u8) !void {
    const ok = L.doString(chunk);
    if (!ok) {
        const err = L.getErrorMessage();
        std.debug.print("Lua error: {s}\n", .{err orelse "unknown"});
        L.pop(1);
        try std.testing.expect(ok);
    }
    var len: usize = 0;
    const ptr = c.lua_tolstring(L.handle, -1, &len);
    const got = if (ptr) |p| p[0..len] else "";
    defer c.lua_pop(L.handle, 1);
    try std.testing.expectEqualStrings("OK", got);
}

test "bridges.json: object becomes Lua table" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local t = zay.json_decode('{"a": 1, "b": "hi"}')
        \\assert(type(t) == "table", "expected table")
        \\assert(t.a == 1, "a should be 1")
        \\assert(t.b == "hi", "b should be hi")
        \\return "OK"
    );
}

test "bridges.json: array becomes 1-indexed table" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local arr = zay.json_decode('[10, 20, 30]')
        \\assert(arr[1] == 10, "arr[1] should be 10")
        \\assert(arr[2] == 20, "arr[2] should be 20")
        \\assert(arr[3] == 30, "arr[3] should be 30")
        \\return "OK"
    );
}

test "bridges.json: round-trip preserves structure" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local original = '{"id": 7, "steps": [{"text": "a", "done": true}]}'
        \\local decoded = zay.json_decode(original)
        \\local encoded = zay.json_encode(decoded)
        \\local redecoded = zay.json_decode(encoded)
        \\assert(redecoded.id == 7, "top-level scalar preserved")
        \\assert(redecoded.steps[1].text == "a", "nested object.text preserved")
        \\assert(redecoded.steps[1].done == true, "nested object.done preserved")
        \\return "OK"
    );
}

test "bridges.json: table with numeric and mixed keys does not corrupt lua_next" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local t = { [10] = "ten", [20] = "twenty", foo = "bar" }
        \\local encoded = zay.json_encode(t)
        \\local decoded = zay.json_decode(encoded)
        \\assert(decoded["10"] == "ten", "numeric key 10 should be encoded as string key")
        \\assert(decoded["20"] == "twenty", "numeric key 20 should be encoded as string key")
        \\assert(decoded["foo"] == "bar", "string key foo should be encoded")
        \\return "OK"
    );
}

test "bridges.json: non-finite floats serialize as null (#630)" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\assert(zay.json_encode(math.huge) == "null", "inf must encode as null")
        \\assert(zay.json_encode(-math.huge) == "null", "-inf must encode as null")
        \\assert(zay.json_encode(0/0) == "null", "nan must encode as null")
        \\return "OK"
    );
}

test "bridges.json: pushJsonValue rejects deeply nested JSON (#630)" {
    const gpa = std.testing.allocator;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..max_json_depth + 2) |_| try buf.append(gpa, '[');
    for (0..max_json_depth + 2) |_| try buf.append(gpa, ']');

    const top_before = c.lua_gettop(L.handle);
    try std.testing.expectError(error.JsonTooDeep, pushJsonToLua(L.handle, gpa, buf.items));
    try std.testing.expectEqual(top_before, c.lua_gettop(L.handle));
}

test "bridges.json: circular table bounds recursion without host crash" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local t = { name = "node" }
        \\t.self = t
        \\local encoded = zay.json_encode(t)
        \\assert(type(encoded) == "string", "should encode to a string")
        \\assert(string.find(encoded, "null"), "circular reference should terminate with null")
        \\return "OK"
    );
}

test "bridges.json: empty table encodes as an empty array (#772)" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\assert(zay.json_encode({}) == "[]", "empty table must encode as []")
        \\local decoded = zay.json_decode(zay.json_encode({}))
        \\assert(type(decoded) == "table", "[] must decode back to a table")
        \\assert(next(decoded) == nil, "[] must decode back to an empty table")
        \\return "OK"
    );
}

test "bridges.json: pure array round-trips through the counted classification (#772)" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local original = { "a", 2, true, { nested = 3 } }
        \\local encoded = zay.json_encode(original)
        \\assert(string.sub(encoded, 1, 1) == "[", "array must encode with [ : " .. encoded)
        \\local decoded = zay.json_decode(encoded)
        \\assert(decoded[1] == "a" and decoded[2] == 2 and decoded[3] == true)
        \\assert(decoded[4].nested == 3, "nested object preserved")
        \\assert(#decoded == 4, "array length preserved")
        \\return "OK"
    );
}

test "bridges.json: mixed array and object keys encode as an object with every pair (#772)" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local t = { 10, 20, key = "v" }
        \\local encoded = zay.json_encode(t)
        \\assert(string.sub(encoded, 1, 1) == "{", "mixed table must encode as an object: " .. encoded)
        \\local decoded = zay.json_decode(encoded)
        \\assert(decoded["1"] == 10, "integer key 1 must survive as a string key")
        \\assert(decoded["2"] == 20, "integer key 2 must survive as a string key")
        \\assert(decoded.key == "v", "string key must survive")
        \\local count = 0
        \\for _ in pairs(decoded) do count = count + 1 end
        \\assert(count == 3, "every pair must be present, got " .. count)
        \\return "OK"
    );
}

test "bridges.json: object with 10k keys encodes without the array counting pass (#772)" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try expectLuaOk(&L,
        \\local t = {}
        \\for i = 1, 10000 do t["k" .. i] = i end
        \\local encoded = zay.json_encode(t)
        \\assert(string.sub(encoded, 1, 1) == "{", "object must encode with {")
        \\local decoded = zay.json_decode(encoded)
        \\assert(decoded.k1 == 1 and decoded.k10000 == 10000, "bounds must round-trip")
        \\local count = 0
        \\for _ in pairs(decoded) do count = count + 1 end
        \\assert(count == 10000, "every key must round-trip, got " .. count)
        \\return "OK"
    );
}
