//! Direct Cloudflare D1 HTTP client for Zay.
//!
//! Connects to Cloudflare D1 databases using the Cloudflare v4 REST API
//! endpoint (`POST https://api.cloudflare.com/client/v4/accounts/{account_id}/d1/database/{database_id}/query`).
//!
//! Features:
//! - Direct, single-binary HTTPS client without local daemons or proxies.
//! - URL normalization: supports full REST URL or `d1://{account_id}/{database_id}`.
//! - Atomic batch execution: batches multiple statements in a single HTTP roundtrip.
//! - Schema introspection (`sqlite_master` and `PRAGMA table_info`).
//! - Shared request deadline and bounded response bodies.
//! - TigerStyle safety: bounded allocations, explicit allocators, error handling.

const std = @import("std");
const http = @import("../http.zig");
const db = @import("../db.zig");
const mock_http_server = @import("../ai/mock_http_server.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.d1);

const remote_http = @import("http_transport.zig");
const service = @import("service.zig");

pub const Error = service.Error;
pub const BatchStatement = service.BatchStatement;
pub const QueryResult = service.QueryResult;
pub const ExecResult = service.ExecResult;
pub const BatchResult = service.BatchResult;
pub const ColumnType = db.ColumnType;
pub const HealthStatus = service.HealthStatus;
pub const ColumnSchema = service.ColumnSchema;
pub const TableSchema = service.SchemaResult.TableSchema;
pub const SchemaResult = service.SchemaResult;

pub const Client = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    auth_token: ?[]const u8 = null,
    timeout_seconds: u32 = remote_http.timeout_seconds_default,
    response_max_bytes: usize = service.response_max_bytes,

    pub fn init(allocator: std.mem.Allocator, endpoint: []const u8, auth_token: ?[]const u8) Client {
        assert(endpoint.len > 0);
        return .{
            .allocator = allocator,
            .endpoint = endpoint,
            .auth_token = auth_token,
        };
    }

    pub fn health(self: *const Client, io: std.Io) !HealthStatus {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var res = try self.query(io, "SELECT sqlite_version() AS version", &.{});
        defer res.deinit();

        var version_str: []const u8 = "3.45.0";
        if (res.rows.len > 0 and res.rows[0].len > 0) {
            version_str = switch (res.rows[0][0]) {
                .text => |t| t,
                else => "3.45.0",
            };
        }

        return HealthStatus{
            .status = try aa.dupe(u8, "ok"),
            .backend = try aa.dupe(u8, "cloudflare d1 (sqlite)"),
            .version = try aa.dupe(u8, version_str),
            .auth_required = (self.auth_token != null),
            .arena = arena,
        };
    }

    pub fn exec(self: *const Client, io: std.Io, sql: []const u8, params: []const db.Value) !ExecResult {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const stmts = [_]BatchStatement{.{ .sql = sql, .params = params }};
        const payload = try serializeD1Payload(aa, &stmts);
        const response_bytes = try self.fetch(aa, io, payload);

        const parsed = std.json.parseFromSlice(std.json.Value, aa, response_bytes, .{}) catch return error.InvalidResponse;
        const results = try requireResultItems(parsed.value, 1);
        const first_result = try requireSuccessfulResult(parsed.value, results[0]);

        var changes: i32 = 0;
        var last_id: ?i64 = null;
        if (first_result.object.get("meta")) |meta| {
            if (meta != .object) return error.InvalidResponse;
            if (meta.object.get("changes")) |value| {
                if (value != .integer) return error.InvalidResponse;
                changes = std.math.cast(i32, value.integer) orelse return error.InvalidResponse;
            }
            if (meta.object.get("last_row_id")) |value| {
                if (value == .integer) {
                    last_id = value.integer;
                } else if (value != .null) {
                    return error.InvalidResponse;
                }
            }
        }

        return ExecResult{
            .success = true,
            .changes = changes,
            .last_insert_rowid = last_id,
        };
    }

    pub fn query(self: *const Client, io: std.Io, sql: []const u8, params: []const db.Value) !QueryResult {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        const stmts = [_]BatchStatement{.{ .sql = sql, .params = params }};
        const payload = try serializeD1Payload(aa, &stmts);
        const response_bytes = try self.fetch(aa, io, payload);

        const parsed = std.json.parseFromSlice(std.json.Value, aa, response_bytes, .{}) catch return error.InvalidResponse;
        const results = try requireResultItems(parsed.value, 1);
        const first_result = try requireSuccessfulResult(parsed.value, results[0]);

        const rows_val = first_result.object.get("results") orelse return error.InvalidResponse;
        if (rows_val != .array) return error.InvalidResponse;

        var columns_list: std.ArrayList([]const u8) = .empty;
        defer columns_list.deinit(self.allocator);

        var types_list: std.ArrayList(ColumnType) = .empty;
        defer types_list.deinit(self.allocator);

        var rows_list: std.ArrayList([]db.Value) = .empty;
        defer rows_list.deinit(self.allocator);

        if (rows_val.array.items.len > 0) {
            // Union of keys across ALL rows, in first-seen order. D1 omits
            // object keys for NULL cells, so a column absent from the first
            // row but present in a later row must still be returned (#657).
            var seen: std.StringHashMap(void) = .init(aa);
            defer seen.deinit();
            for (rows_val.array.items) |row_val| {
                if (row_val != .object) return error.InvalidResponse;
                for (row_val.object.keys()) |key| {
                    if (seen.contains(key)) continue;
                    const owned_key = try aa.dupe(u8, key);
                    try seen.put(owned_key, {});
                    try columns_list.append(self.allocator, owned_key);
                    try types_list.append(self.allocator, .null);
                }
            }

            for (rows_val.array.items) |row_val| {
                if (row_val != .object) return error.InvalidResponse;
                var cells = try aa.alloc(db.Value, columns_list.items.len);
                for (columns_list.items, 0..) |col_name, col_idx| {
                    if (row_val.object.get(col_name)) |cell_val| {
                        cells[col_idx] = try parseD1JsonValue(aa, cell_val);
                        if (types_list.items[col_idx] == .null) {
                            types_list.items[col_idx] = inferColumnType(cells[col_idx]);
                        }
                    } else {
                        cells[col_idx] = .null;
                    }
                }
                try rows_list.append(self.allocator, cells);
            }

            for (types_list.items) |*column_type| {
                if (column_type.* == .null) column_type.* = .text;
            }
        }

        const columns_slice = try aa.alloc([]const u8, columns_list.items.len);
        @memcpy(columns_slice, columns_list.items);

        const types_slice = try aa.alloc(ColumnType, types_list.items.len);
        @memcpy(types_slice, types_list.items);

        const rows_slice = try aa.alloc([]db.Value, rows_list.items.len);
        @memcpy(rows_slice, rows_list.items);

        return QueryResult{
            .arena = arena,
            .columns = columns_slice,
            .types = types_slice,
            .rows = rows_slice,
            .count = rows_slice.len,
        };
    }

    pub fn batch(self: *const Client, io: std.Io, statements: []const BatchStatement) !BatchResult {
        if (statements.len == 0) return BatchResult{ .success = true, .results_count = 0 };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const payload = try serializeD1Payload(aa, statements);
        const response_bytes = try self.fetch(aa, io, payload);

        const parsed = std.json.parseFromSlice(std.json.Value, aa, response_bytes, .{}) catch return error.InvalidResponse;
        const results = try requireResultItems(parsed.value, statements.len);
        for (results) |result| _ = try requireSuccessfulResult(parsed.value, result);

        return BatchResult{
            .success = true,
            .results_count = results.len,
        };
    }

    pub fn schema(self: *const Client, io: std.Io, table_filter: ?[]const u8) !SchemaResult {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        const sql = if (table_filter) |_|
            "SELECT m.name AS table_name, p.cid, p.name AS column_name, p.type, p.\"notnull\", p.dflt_value, p.pk FROM sqlite_master m JOIN pragma_table_info(m.name) p WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%' AND m.name NOT LIKE '_cf_%' AND m.name = ? ORDER BY m.name, p.cid"
        else
            "SELECT m.name AS table_name, p.cid, p.name AS column_name, p.type, p.\"notnull\", p.dflt_value, p.pk FROM sqlite_master m JOIN pragma_table_info(m.name) p WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%' AND m.name NOT LIKE '_cf_%' ORDER BY m.name, p.cid";

        const params = if (table_filter) |tbl|
            &[_]db.Value{.{ .text = tbl }}
        else
            &[_]db.Value{};

        var schema_res = try self.query(io, sql, params);
        defer schema_res.deinit();

        var tables_list: std.ArrayList(TableSchema) = .empty;
        defer tables_list.deinit(self.allocator);

        var current_table_name: ?[]const u8 = null;
        var cols_list: std.ArrayList(ColumnSchema) = .empty;
        defer cols_list.deinit(self.allocator);

        for (schema_res.rows) |row| {
            if (row.len < 7) continue;
            const table_name = switch (row[0]) {
                .text => |t| t,
                else => continue,
            };

            if (current_table_name) |curr| {
                if (!std.mem.eql(u8, curr, table_name)) {
                    const cols_slice = try aa.alloc(ColumnSchema, cols_list.items.len);
                    @memcpy(cols_slice, cols_list.items);
                    try tables_list.append(self.allocator, .{
                        .name = try aa.dupe(u8, curr),
                        .columns = cols_slice,
                    });
                    cols_list.clearRetainingCapacity();
                    current_table_name = table_name;
                }
            } else {
                current_table_name = table_name;
            }

            const col_name = switch (row[2]) {
                .text => |t| t,
                else => continue,
            };
            const col_type = switch (row[3]) {
                .text => |t| t,
                else => "TEXT",
            };
            const not_null = switch (row[4]) {
                .int => |v| v != 0,
                else => false,
            };
            const pk = switch (row[6]) {
                .int => |v| v != 0,
                else => false,
            };

            try cols_list.append(self.allocator, .{
                .name = try aa.dupe(u8, col_name),
                .type_name = try aa.dupe(u8, col_type),
                .nullable = !not_null,
                .primary_key = pk,
            });
        }

        if (current_table_name) |curr| {
            const cols_slice = try aa.alloc(ColumnSchema, cols_list.items.len);
            @memcpy(cols_slice, cols_list.items);
            try tables_list.append(self.allocator, .{
                .name = try aa.dupe(u8, curr),
                .columns = cols_slice,
            });
        }

        const tables_slice = try aa.alloc(TableSchema, tables_list.items.len);
        @memcpy(tables_slice, tables_list.items);

        return SchemaResult{
            .tables = tables_slice,
            .arena = arena,
        };
    }

    fn fetch(
        self: *const Client,
        allocator: std.mem.Allocator,
        io: std.Io,
        payload: []const u8,
    ) ![]const u8 {
        const url = try normalizeD1Url(allocator, self.endpoint);
        defer allocator.free(url);

        const options: remote_http.Options = .{
            .method = .POST,
            .url = url,
            .payload = payload,
            .auth_token = self.auth_token,
            .timeout_seconds = self.timeout_seconds,
            .response_max_bytes = self.response_max_bytes,
        };
        const response = try remote_http.fetch(allocator, io, &options);
        errdefer allocator.free(response.body);

        if (response.status == 401 or response.status == 403) return error.Unauthorized;
        if (response.status == 429) return error.HttpRateLimited;
        if (!http.isSuccess(response.status)) {
            log.warn("d1 HTTP {d} error response: {s}", .{ response.status, http.logBytesHead(response.body) });
            return error.HttpError;
        }

        return response.body;
    }
};

fn requireResultItems(root: std.json.Value, expected_count: usize) ![]std.json.Value {
    if (root != .object) return error.InvalidResponse;

    const success = root.object.get("success") orelse return error.InvalidResponse;
    if (success != .bool) return error.InvalidResponse;
    if (!success.bool) {
        logErrors(root);
        return error.QueryFailed;
    }

    const result = root.object.get("result") orelse return error.InvalidResponse;
    if (result != .array or result.array.items.len != expected_count) {
        return error.InvalidResponse;
    }
    return result.array.items;
}

fn requireSuccessfulResult(root: std.json.Value, result: std.json.Value) !std.json.Value {
    if (result != .object) return error.InvalidResponse;

    const success = result.object.get("success") orelse return error.InvalidResponse;
    if (success != .bool) return error.InvalidResponse;
    if (!success.bool) {
        logErrors(root);
        if (result.object.get("error")) |message| {
            if (message == .string) log.warn("d1 query error: {s}", .{message.string});
        }
        return error.QueryFailed;
    }
    return result;
}

fn logErrors(val: std.json.Value) void {
    if (val != .object) return;
    if (val.object.get("errors")) |errs| {
        if (errs == .array) {
            for (errs.array.items) |e| {
                if (e == .object) {
                    if (e.object.get("message")) |m| {
                        if (m == .string) log.warn("d1 api error: {s}", .{m.string});
                    }
                }
            }
        }
    }
}

fn inferColumnType(val: db.Value) ColumnType {
    return switch (val) {
        .null => .null,
        .text => .text,
        .int => .int,
        .float => .float,
        .blob => .blob,
    };
}

fn parseD1JsonValue(allocator: std.mem.Allocator, val: std.json.Value) !db.Value {
    return db.valueFromJson(allocator, val);
}

pub fn serializeD1Value(writer: anytype, allocator: std.mem.Allocator, val: db.Value) !void {
    _ = allocator;
    switch (val) {
        .null => try writer.writeAll("null"),
        .int => |i| try writer.print("{d}", .{i}),
        .float => |f| {
            // NaN/Infinity are not representable in JSON — reject them before
            // they can produce an invalid payload the provider would refuse
            // with a confusing error (#162, #445).
            if (!std.math.isFinite(f)) return error.InvalidParameter;
            try writer.print("{d}", .{f});
        },
        .text => |t| try std.json.Stringify.value(t, .{}, writer),
        // The public D1 REST API has no tagged binary parameter encoding.
        // Sending base64 here would silently store TEXT instead of a BLOB.
        .blob => return error.UnsupportedValue,
    }
}

pub fn serializeD1Statement(writer: anytype, allocator: std.mem.Allocator, sql: []const u8, params: []const db.Value) !void {
    try writer.writeAll("{\"sql\":");
    try std.json.Stringify.value(sql, .{}, writer);
    try writer.writeAll(",\"params\":[");
    for (params, 0..) |p, i| {
        if (i > 0) try writer.writeByte(',');
        try serializeD1Value(writer, allocator, p);
    }
    try writer.writeAll("]}");
}

pub fn serializeD1Payload(allocator: std.mem.Allocator, statements: []const BatchStatement) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    if (statements.len == 1) {
        try serializeD1Statement(&out.writer, allocator, statements[0].sql, statements[0].params);
    } else {
        try out.writer.writeAll("{\"batch\":[");
        for (statements, 0..) |stmt, i| {
            if (i > 0) try out.writer.writeByte(',');
            try serializeD1Statement(&out.writer, allocator, stmt.sql, stmt.params);
        }
        try out.writer.writeAll("]}");
    }

    return out.toOwnedSlice();
}

pub fn normalizeD1Url(allocator: std.mem.Allocator, input_url: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, input_url, " \t\r\n");

    if (std.mem.startsWith(u8, trimmed, "d1://")) {
        const rest = trimmed[5..];
        const separator = std.mem.indexOfAny(u8, rest, "/:") orelse return error.InvalidUrl;
        const account_id = rest[0..separator];
        const database_id = rest[separator + 1 ..];
        if (account_id.len == 0 or database_id.len == 0 or
            std.mem.indexOfAny(u8, database_id, "/:") != null)
        {
            return error.InvalidUrl;
        }
        return std.fmt.allocPrint(allocator, "https://api.cloudflare.com/client/v4/accounts/{s}/d1/database/{s}/query", .{ account_id, database_id });
    }

    if (std.mem.startsWith(u8, trimmed, "https://") or std.mem.startsWith(u8, trimmed, "http://")) {
        const without_slash = std.mem.trimEnd(u8, trimmed, "/");
        // Validation happens here, BEFORE any network activity (#445): every
        // D1 request carries the API token as a bearer header, so an
        // unparseable endpoint or embedded credentials fail with InvalidUrl,
        // and plain http is only accepted for loopback endpoints (the same
        // gate turso.pipelineUrl applies; loopback keeps local mock/dev
        // servers working).
        const uri = std.Uri.parse(without_slash) catch return error.InvalidUrl;
        if (uri.user != null or uri.password != null) return error.InvalidUrl;
        const host_component = uri.host orelse return error.InvalidUrl;
        if (host_component.isEmpty()) return error.InvalidUrl;
        var host_buffer: [256]u8 = undefined;
        const host = host_component.toRaw(&host_buffer) catch return error.InvalidUrl;
        if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
            // Always accepted.
        } else if (!remote_http.isLoopbackHost(host)) {
            return error.UnsupportedScheme;
        }
        if (std.mem.endsWith(u8, without_slash, "/query")) {
            return allocator.dupe(u8, without_slash);
        }
        return std.fmt.allocPrint(allocator, "{s}/query", .{without_slash});
    }

    return error.InvalidUrl;
}

test "normalizeD1Url normalizes d1 protocol and https endpoints" {
    const gpa = std.testing.allocator;

    const url1 = try normalizeD1Url(gpa, "d1://my-account/my-db");
    defer gpa.free(url1);
    try std.testing.expectEqualStrings("https://api.cloudflare.com/client/v4/accounts/my-account/d1/database/my-db/query", url1);

    const url2 = try normalizeD1Url(gpa, "d1://my-account:my-db");
    defer gpa.free(url2);
    try std.testing.expectEqualStrings("https://api.cloudflare.com/client/v4/accounts/my-account/d1/database/my-db/query", url2);

    const url3 = try normalizeD1Url(gpa, "https://api.cloudflare.com/client/v4/accounts/acc123/d1/database/db456");
    defer gpa.free(url3);
    try std.testing.expectEqualStrings("https://api.cloudflare.com/client/v4/accounts/acc123/d1/database/db456/query", url3);

    const url4 = try normalizeD1Url(gpa, "https://api.cloudflare.com/client/v4/accounts/acc123/d1/database/db456/query");
    defer gpa.free(url4);
    try std.testing.expectEqualStrings("https://api.cloudflare.com/client/v4/accounts/acc123/d1/database/db456/query", url4);

    try std.testing.expectError(error.InvalidUrl, normalizeD1Url(gpa, "d1://account/database/extra"));
    try std.testing.expectError(error.InvalidUrl, normalizeD1Url(gpa, "ftp://account/database"));
}

// #445: the REST endpoint carries the API token as a bearer header, so plain
// http is only accepted for loopback endpoints (matching turso.pipelineUrl's
// gate); https is always accepted.
test "normalizeD1Url gates plain http on loopback endpoints" {
    const gpa = std.testing.allocator;

    // Loopback plain http stays accepted (local dev/mock servers).
    const loopback = try normalizeD1Url(gpa, "http://127.0.0.1:8787/query");
    defer gpa.free(loopback);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/query", loopback);

    const localhost = try normalizeD1Url(gpa, "http://localhost:8787");
    defer gpa.free(localhost);
    try std.testing.expectEqualStrings("http://localhost:8787/query", localhost);

    // Non-loopback plain http is rejected before any network activity.
    try std.testing.expectError(error.UnsupportedScheme, normalizeD1Url(gpa, "http://db.example.com/query"));
    try std.testing.expectError(error.UnsupportedScheme, normalizeD1Url(gpa, "http://127.evil.com/query"));

    // Embedded credentials are almost certainly a mis-pasted URL.
    try std.testing.expectError(error.InvalidUrl, normalizeD1Url(gpa, "https://user:pass@api.cloudflare.com/client/v4/accounts/a/d1/database/b/query"));
}

test "serializeD1Payload serializes single statement and batch envelope" {
    const gpa = std.testing.allocator;

    const p1 = [_]db.Value{ .{ .int = 42 }, .{ .text = "hello" }, .{ .null = {} } };
    const single_stmt = [_]BatchStatement{.{ .sql = "SELECT * FROM t WHERE a = ? AND b = ? AND c = ?", .params = &p1 }};

    const payload1 = try serializeD1Payload(gpa, &single_stmt);
    defer gpa.free(payload1);

    try std.testing.expect(std.mem.startsWith(u8, payload1, "{\"sql\":\"SELECT"));
    try std.testing.expect(std.mem.indexOf(u8, payload1, "\"params\":[42,\"hello\",null]") != null);

    const p2 = [_]db.Value{.{ .text = "world" }};
    const batch_stmts = [_]BatchStatement{
        .{ .sql = "INSERT INTO t (b) VALUES (?)", .params = &p2 },
        .{ .sql = "UPDATE t SET a = 1", .params = &.{} },
    };

    const payload2 = try serializeD1Payload(gpa, &batch_stmts);
    defer gpa.free(payload2);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, payload2, .{});
    defer parsed.deinit();
    const batch = parsed.value.object.get("batch") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), batch.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, payload2, "UPDATE t SET a = 1") != null);
}

test "serializeD1Value rejects blobs instead of storing base64 text" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    try std.testing.expectError(
        error.UnsupportedValue,
        serializeD1Value(&out.writer, gpa, .{ .blob = "binary" }),
    );
}

// #445: NaN and infinities are not representable in JSON; they must be
// rejected at serialization time with a dedicated invalid-parameter error.
test "serializeD1Value rejects non-finite floats" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    try std.testing.expectError(
        error.InvalidParameter,
        serializeD1Value(&out.writer, gpa, .{ .float = std.math.nan(f64) }),
    );
    try std.testing.expectError(
        error.InvalidParameter,
        serializeD1Value(&out.writer, gpa, .{ .float = std.math.inf(f64) }),
    );
    // A finite float still serializes.
    try serializeD1Value(&out.writer, gpa, .{ .float = 1.5 });
}

test "D1 response validation rejects failed and incomplete batches" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const failed_json =
        \\{"success":true,"result":[{"success":false,"error":"constraint failed"}]}
    ;
    const failed = try std.json.parseFromSlice(std.json.Value, aa, failed_json, .{});
    const failed_items = try requireResultItems(failed.value, 1);
    try std.testing.expectError(
        error.QueryFailed,
        requireSuccessfulResult(failed.value, failed_items[0]),
    );

    const incomplete_json =
        \\{"success":true,"result":[{"success":true}]}
    ;
    const incomplete = try std.json.parseFromSlice(std.json.Value, aa, incomplete_json, .{});
    try std.testing.expectError(error.InvalidResponse, requireResultItems(incomplete.value, 2));
}

test "parseD1JsonValue correctly converts booleans, integers, strings and nulls" {
    const gpa = std.testing.allocator;

    const v_null = try parseD1JsonValue(gpa, .null);
    try std.testing.expectEqual(db.Value.null, v_null);

    const v_bool_t = try parseD1JsonValue(gpa, .{ .bool = true });
    try std.testing.expectEqual(@as(i64, 1), v_bool_t.int);

    const v_int = try parseD1JsonValue(gpa, .{ .integer = 999 });
    try std.testing.expectEqual(@as(i64, 999), v_int.int);

    const v_str = try parseD1JsonValue(gpa, .{ .string = "test-session" });
    defer gpa.free(v_str.text);
    try std.testing.expectEqualStrings("test-session", v_str.text);
}

test "D1 responses use the shared body cap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const responses = [_]mock_http_server.Response{
        .{ .status = .ok, .body = "0123456789abcdefghij" },
    };
    var server = try mock_http_server.MockHttpServer.init(io, &responses);
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, mock_http_server.MockHttpServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/query", .{server.port()});
    defer gpa.free(endpoint);
    var client = Client.init(gpa, endpoint, null);
    client.response_max_bytes = 16;

    try std.testing.expectError(error.ResponseTooLarge, client.query(io, "SELECT 1", &.{}));
}

test "D1 responses use the shared deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const responses = [_]mock_http_server.Response{
        .{ .status = .ok, .body = "{}", .body_delay_ms = 3000 },
    };
    var server = try mock_http_server.MockHttpServer.init(io, &responses);
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, mock_http_server.MockHttpServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/query", .{server.port()});
    defer gpa.free(endpoint);
    var client = Client.init(gpa, endpoint, null);
    client.timeout_seconds = 1;

    try std.testing.expectError(error.ServerTimeout, client.query(io, "SELECT 1", &.{}));
}

test "D1 response-head stalls use the shared deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const responses = [_]mock_http_server.Response{
        .{ .status = .ok, .body = "{}", .head_delay_ms = 3000 },
    };
    var server = try mock_http_server.MockHttpServer.init(io, &responses);
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, mock_http_server.MockHttpServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/query", .{server.port()});
    defer gpa.free(endpoint);
    var client = Client.init(gpa, endpoint, null);
    client.timeout_seconds = 1;

    try std.testing.expectError(error.ServerTimeout, client.query(io, "SELECT 1", &.{}));
}

test "D1 schema query fetches tables and columns in a single roundtrip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const schema_json =
        \\{"success":true,"result":[{"success":true,"results":[
        \\  {"table_name":"users","cid":0,"column_name":"id","type":"INTEGER","notnull":1,"dflt_value":null,"pk":1},
        \\  {"table_name":"users","cid":1,"column_name":"email","type":"TEXT","notnull":1,"dflt_value":null,"pk":0},
        \\  {"table_name":"posts","cid":0,"column_name":"id","type":"INTEGER","notnull":1,"dflt_value":null,"pk":1},
        \\  {"table_name":"posts","cid":1,"column_name":"title","type":"TEXT","notnull":0,"dflt_value":null,"pk":0}
        \\]}]}
    ;

    const responses = [_]mock_http_server.Response{
        .{ .status = .ok, .body = schema_json },
    };
    var server = try mock_http_server.MockHttpServer.initCapturing(gpa, io, &responses);
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, mock_http_server.MockHttpServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/query", .{server.port()});
    defer gpa.free(endpoint);
    const client = Client.init(gpa, endpoint, null);

    var res = try client.schema(io, null);
    defer res.deinit();

    try std.testing.expectEqual(@as(u32, 1), server.connection_count.load(.monotonic));
    const request = server.captured[0] orelse return error.TestUnexpectedResult;
    // D1 object rows must retain both names from the joined schema query.
    try std.testing.expect(std.mem.indexOf(u8, request, "m.name AS table_name") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "p.name AS column_name") != null);

    try std.testing.expectEqual(@as(usize, 2), res.tables.len);

    try std.testing.expectEqualStrings("users", res.tables[0].name);
    try std.testing.expectEqual(@as(usize, 2), res.tables[0].columns.len);
    try std.testing.expectEqualStrings("id", res.tables[0].columns[0].name);
    try std.testing.expectEqualStrings("INTEGER", res.tables[0].columns[0].type_name);
    try std.testing.expectEqual(false, res.tables[0].columns[0].nullable);
    try std.testing.expectEqual(true, res.tables[0].columns[0].primary_key);

    try std.testing.expectEqualStrings("email", res.tables[0].columns[1].name);
    try std.testing.expectEqualStrings("TEXT", res.tables[0].columns[1].type_name);
    try std.testing.expectEqual(false, res.tables[0].columns[1].nullable);
    try std.testing.expectEqual(false, res.tables[0].columns[1].primary_key);

    try std.testing.expectEqualStrings("posts", res.tables[1].name);
    try std.testing.expectEqual(@as(usize, 2), res.tables[1].columns.len);
    try std.testing.expectEqualStrings("id", res.tables[1].columns[0].name);
    try std.testing.expectEqualStrings("title", res.tables[1].columns[1].name);
    try std.testing.expectEqual(true, res.tables[1].columns[1].nullable);
}

test "D1 query unions columns across rows when the first row omits a key" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // D1 omits object keys for NULL cells: "extra" is absent from row 0 but
    // present in row 1. It must still be returned as a column (#657).
    const body =
        \\{"success":true,"result":[{"success":true,"results":[
        \\  {"id":1},
        \\  {"id":2,"extra":"x"}
        \\]}]}
    ;
    const responses = [_]mock_http_server.Response{.{ .status = .ok, .body = body }};
    var server = try mock_http_server.MockHttpServer.init(io, &responses);
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, mock_http_server.MockHttpServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/query", .{server.port()});
    defer gpa.free(endpoint);
    const client = Client.init(gpa, endpoint, null);

    var res = try client.query(io, "SELECT 1", &.{});
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 2), res.columns.len);
    try std.testing.expectEqualStrings("id", res.columns[0]);
    try std.testing.expectEqualStrings("extra", res.columns[1]);
    try std.testing.expect(res.rows[0][1] == .null);
    try std.testing.expectEqualStrings("x", res.rows[1][1].text);
}
