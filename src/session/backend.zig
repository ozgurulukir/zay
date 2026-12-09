//! Storage backend abstraction for Zay's internal session persistence.
//!
//! Provides a drop-in storage abstraction supporting both local embedded SQLite
//! and remote database services (HTTP/REST via `db.Service`) for roaming users.

const std = @import("std");

const log = std.log.scoped(.session);
const db = @import("../db.zig");
const session_type = @import("types.zig");
const database_backend = @import("../config/database_backend.zig");

/// Store-side backend tags. The string vocabulary (env var, config.json,
/// schema enum) lives in the config leaf; these tags stay distinct because
/// the store speaks in concrete storage engines while config speaks in user
/// selections. The remap switches below are compiler-exhaustive: a new leaf
/// tag fails to compile here instead of silently falling through the
/// config→store boundary.
/// Hard cap on rows materialized by a local query. Remote backends are
/// bounded by the response byte budget; the local path needs its own bound so
/// a long-lived session cannot fully materialize an unbounded result (#774).
pub const local_query_max_rows: usize = 100_000;

pub const BackendKind = enum {
    local_sqlite,
    remote_service,
    turso_http,
    d1_http,
    postgres_native,

    pub fn fromString(str: []const u8) ?BackendKind {
        const leaf = database_backend.DatabaseBackendKind.fromString(str) orelse return null;
        return fromLeaf(leaf);
    }

    pub fn asString(self: BackendKind) []const u8 {
        return toLeaf(self).asString();
    }

    /// Map a config-leaf backend tag to this store-side vocabulary.
    pub fn fromLeaf(kind: database_backend.DatabaseBackendKind) BackendKind {
        return switch (kind) {
            .local => .local_sqlite,
            .zay_service => .remote_service,
            .turso_http => .turso_http,
            .d1_http => .d1_http,
            .postgres_native => .postgres_native,
        };
    }

    fn toLeaf(self: BackendKind) database_backend.DatabaseBackendKind {
        return switch (self) {
            .local_sqlite => .local,
            .remote_service => .zay_service,
            .turso_http => .turso_http,
            .d1_http => .d1_http,
            .postgres_native => .postgres_native,
        };
    }
};

/// SQL dialect of a remote store. `.remote_service` can front either dialect
/// (the companion service reports it from its health probe), so read SQL must
/// select its ordering column from this field, not from the backend tag alone.
pub const Dialect = enum { sqlite, postgres };

pub const SqlParam = db.Value;
pub const QueryResult = db.service.QueryResult;
pub const Value = db.Value;
pub const ColumnType = db.ColumnType;

pub const SessionBackend = struct {
    gpa: std.mem.Allocator,
    kind: BackendKind,
    local: ?db.Connection = null,
    local_path: ?[]u8 = null,
    remote: ?db.Service = null,
    remote_url: ?[]const u8 = null,
    remote_token: ?[]const u8 = null,
    turso: ?db.Turso = null,
    d1: ?db.D1 = null,
    host_id: []const u8,
    /// Set by `migrateBackend` after the service health probe. Local SQLite and
    /// the Turso/D1 HTTP backends initialize to `.sqlite`; `remote_service`
    /// starts as `null` until `migrateBackend` probes it and sets `.sqlite` or
    /// `.postgres`.
    dialect: ?Dialect = null,
    /// Nesting depth of explicit local transactions. `storeAt` consults this so
    /// it never opens a second BEGIN inside a caller-managed transaction.
    transaction_depth: u32 = 0,

    pub fn openLocal(gpa: std.mem.Allocator, conn: db.Connection, host_id: []const u8, path: []const u8) !SessionBackend {
        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);
        return .{
            .gpa = gpa,
            .kind = .local_sqlite,
            .local = conn,
            .local_path = owned_path,
            .remote = null,
            .turso = null,
            .d1 = null,
            .host_id = try gpa.dupe(u8, host_id),
            .dialect = .sqlite,
        };
    }

    pub fn openRemote(gpa: std.mem.Allocator, url: []const u8, auth_token: ?[]const u8, host_id: []const u8) !SessionBackend {
        const owned_url = try gpa.dupe(u8, url);
        errdefer gpa.free(owned_url);
        const owned_token = if (auth_token) |t| try gpa.dupe(u8, t) else null;
        errdefer if (owned_token) |t| gpa.free(t);

        const client = db.Service.init(gpa, owned_url, owned_token);
        return .{
            .gpa = gpa,
            .kind = .remote_service,
            .local = null,
            .remote = client,
            .remote_url = owned_url,
            .remote_token = owned_token,
            .turso = null,
            .d1 = null,
            .host_id = try gpa.dupe(u8, host_id),
            // Left null until `migrateBackend` probes the service; a read
            // before the probe must fail loudly, not silently send SQLite SQL.
        };
    }

    pub fn openTurso(gpa: std.mem.Allocator, url: []const u8, auth_token: ?[]const u8, host_id: []const u8) !SessionBackend {
        const owned_url = try gpa.dupe(u8, url);
        errdefer gpa.free(owned_url);
        const owned_token = if (auth_token) |t| try gpa.dupe(u8, t) else null;
        errdefer if (owned_token) |t| gpa.free(t);

        const client = db.Turso.init(gpa, owned_url, owned_token);
        return .{
            .gpa = gpa,
            .kind = .turso_http,
            .local = null,
            .local_path = null,
            .remote = null,
            .remote_url = owned_url,
            .remote_token = owned_token,
            .turso = client,
            .d1 = null,
            .host_id = try gpa.dupe(u8, host_id),
            .dialect = .sqlite,
        };
    }

    pub fn openD1(gpa: std.mem.Allocator, url: []const u8, auth_token: ?[]const u8, host_id: []const u8) !SessionBackend {
        const owned_url = try gpa.dupe(u8, url);
        errdefer gpa.free(owned_url);
        const owned_token = if (auth_token) |t| try gpa.dupe(u8, t) else null;
        errdefer if (owned_token) |t| gpa.free(t);

        const client = db.D1.init(gpa, owned_url, owned_token);
        return .{
            .gpa = gpa,
            .kind = .d1_http,
            .local = null,
            .local_path = null,
            .remote = null,
            .remote_url = owned_url,
            .remote_token = owned_token,
            .turso = null,
            .d1 = client,
            .host_id = try gpa.dupe(u8, host_id),
            .dialect = .sqlite,
        };
    }

    pub fn setTimeoutSeconds(self: *SessionBackend, timeout_seconds: u32) void {
        std.debug.assert(timeout_seconds > 0);
        if (self.remote) |*client| client.timeout_seconds = timeout_seconds;
        if (self.turso) |*client| client.timeout_seconds = timeout_seconds;
        if (self.d1) |*client| client.timeout_seconds = timeout_seconds;
    }

    pub fn deinit(self: *SessionBackend) void {
        self.gpa.free(self.host_id);
        if (self.local_path) |path| self.gpa.free(path);
        if (self.remote_url) |u| self.gpa.free(u);
        if (self.remote_token) |t| self.gpa.free(t);
        switch (self.kind) {
            .local_sqlite => {
                if (self.local) |*conn| conn.close();
            },
            .remote_service, .turso_http, .d1_http, .postgres_native => {},
        }
        self.* = undefined;
    }

    pub fn exec(self: *SessionBackend, io: std.Io, sql: []const u8, params: []const SqlParam) !void {
        switch (self.kind) {
            .local_sqlite => {
                var conn = self.local orelse return error.MissingConnection;
                var stmt = try conn.prepare(sql);
                defer stmt.finalize();
                for (params, 0..) |p, idx| {
                    const col_idx: i32 = @intCast(idx + 1);
                    try stmt.bindValue(col_idx, p);
                }
                while (true) {
                    if (try stmt.step()) |_| {} else break;
                }
            },
            .remote_service => {
                const svc = self.remote orelse return error.MissingConnection;
                const result = try svc.exec(io, sql, params);
                if (!result.success) return error.QueryFailed;
            },
            .turso_http => {
                const client = self.turso orelse return error.MissingConnection;
                const result = try client.exec(io, sql, params);
                if (!result.success) return error.QueryFailed;
            },
            .d1_http => {
                const client = self.d1 orelse return error.MissingConnection;
                const result = try client.exec(io, sql, params);
                if (!result.success) return error.QueryFailed;
            },
            .postgres_native => return error.BackendNotImplemented,
        }
    }

    pub fn execBatch(self: *SessionBackend, io: std.Io, statements: []const db.service.BatchStatement) !void {
        switch (self.kind) {
            .local_sqlite => return error.UnsupportedTransaction,
            .remote_service => {
                const svc = self.remote orelse return error.MissingConnection;
                const result = try svc.batch(io, statements);
                if (!result.success or result.results_count != statements.len) return error.QueryFailed;
            },
            .turso_http => {
                const client = self.turso orelse return error.MissingConnection;
                const result = try client.batch(io, statements);
                if (!result.success or result.results_count != statements.len) return error.QueryFailed;
            },
            .d1_http => {
                const client = self.d1 orelse return error.MissingConnection;
                const result = try client.batch(io, statements);
                if (!result.success or result.results_count != statements.len) return error.QueryFailed;
            },
            .postgres_native => return error.BackendNotImplemented,
        }
    }

    pub fn query(self: *SessionBackend, io: std.Io, sql: []const u8, params: []const SqlParam) !QueryResult {
        switch (self.kind) {
            .local_sqlite => {
                var conn = self.local orelse return error.MissingConnection;
                var stmt = try conn.prepare(sql);
                defer stmt.finalize();
                if (!stmt.isReadOnly()) return error.ReadOnlyQueryRequired;
                for (params, 0..) |p, idx| {
                    const col_idx: i32 = @intCast(idx + 1);
                    try stmt.bindValue(col_idx, p);
                }

                var arena = std.heap.ArenaAllocator.init(self.gpa);
                errdefer arena.deinit();
                const aa = arena.allocator();

                var rows_list: std.ArrayList([]Value) = .empty;
                defer rows_list.deinit(self.gpa);

                var columns_list: std.ArrayList([]const u8) = .empty;
                defer columns_list.deinit(self.gpa);
                var types_list: std.ArrayList(ColumnType) = .empty;
                defer types_list.deinit(self.gpa);

                const num_cols: usize = @intCast(stmt.columnCount());
                for (0..num_cols) |i| {
                    try columns_list.append(self.gpa, try aa.dupe(u8, stmt.columnName(@intCast(i))));
                    // Infer from the first NON-NULL cell, mirroring Turso/D1;
                    // a leading NULL must not report the column as `.null` (#774).
                    try types_list.append(self.gpa, .null);
                }

                while (try stmt.step()) |row| {
                    if (rows_list.items.len >= local_query_max_rows) return error.QueryTooManyRows;
                    var cells = try aa.alloc(Value, num_cols);
                    for (0..num_cols) |i| {
                        const col_i: i32 = @intCast(i);
                        cells[i] = switch (row.columnType(col_i)) {
                            .null => .null,
                            .int => .{ .int = row.int(col_i) },
                            .float => .{ .float = row.float(col_i) },
                            .text => .{ .text = try aa.dupe(u8, row.text(col_i)) },
                            .blob => .{ .blob = try aa.dupe(u8, row.blob(col_i)) },
                        };
                        if (types_list.items[i] == .null) {
                            types_list.items[i] = switch (cells[i]) {
                                .null => .null,
                                .int => .int,
                                .float => .float,
                                .text => .text,
                                .blob => .blob,
                            };
                        }
                    }
                    try rows_list.append(self.gpa, cells);
                }
                for (types_list.items) |*column_type| {
                    if (column_type.* == .null) column_type.* = .text;
                }

                const columns_slice = try aa.alloc([]const u8, columns_list.items.len);
                @memcpy(columns_slice, columns_list.items);
                const types_slice = try aa.alloc(ColumnType, types_list.items.len);
                @memcpy(types_slice, types_list.items);
                const rows_slice = try aa.alloc([]Value, rows_list.items.len);
                @memcpy(rows_slice, rows_list.items);

                return QueryResult{
                    .arena = arena,
                    .columns = columns_slice,
                    .types = types_slice,
                    .rows = rows_slice,
                    .count = rows_list.items.len,
                };
            },
            .remote_service => {
                const svc = self.remote orelse return error.MissingConnection;
                return try svc.query(io, sql, params);
            },
            .turso_http => {
                const client = self.turso orelse return error.MissingConnection;
                return try client.query(io, sql, params);
            },
            .d1_http => {
                const client = self.d1 orelse return error.MissingConnection;
                return try client.query(io, sql, params);
            },
            .postgres_native => return error.BackendNotImplemented,
        }
    }

    pub fn beginTransaction(self: *SessionBackend, io: std.Io) !void {
        if (self.kind != .local_sqlite) return error.UnsupportedTransaction;
        try self.exec(io, "BEGIN", &.{});
        self.transaction_depth += 1;
    }

    pub fn commitTransaction(self: *SessionBackend, io: std.Io) !void {
        if (self.kind != .local_sqlite) return error.UnsupportedTransaction;
        // Release the depth even if COMMIT fails: storeAt consults it to
        // avoid nested BEGINs, so a leaked increment would permanently
        // disable transactional local stores on this backend.
        defer {
            if (self.transaction_depth > 0) self.transaction_depth -= 1;
        }
        try self.exec(io, "COMMIT", &.{});
    }

    pub fn rollbackTransaction(self: *SessionBackend, io: std.Io) !void {
        if (self.kind != .local_sqlite) return error.UnsupportedTransaction;
        defer {
            if (self.transaction_depth > 0) self.transaction_depth -= 1;
        }
        try self.exec(io, "ROLLBACK", &.{});
    }
};

/// Resolve a persistent host/machine identifier for roaming session grouping.
/// Prefer an explicit env override, then the hostname, then the OS machine id.
/// A shared "default-host" silently merges unrelated machines, so it is the
/// last resort and is logged (#774).
pub fn resolveHostId(gpa: std.mem.Allocator, io: std.Io, env_map: ?*const std.process.Environ.Map) ![]u8 {
    if (env_map) |em| {
        if (em.get("ZAY_HOST_ID")) |h| {
            if (h.len > 0) return try gpa.dupe(u8, h);
        }
    }
    // Hostname first: existing roaming sessions are keyed by it, and the
    // machine id is only a fallback for launches with no env (services, bare
    // containers) where the old code collapsed every machine into
    // "default-host" (#774).
    if (env_map) |em| {
        if (em.get("COMPUTERNAME")) |c| {
            if (c.len > 0) return try gpa.dupe(u8, c);
        }
        if (em.get("HOSTNAME")) |h| {
            if (h.len > 0) return try gpa.dupe(u8, h);
        }
    }
    if (machineId(gpa, io)) |id| return id;
    log.warn("session.host_id: no machine id or hostname; using shared 'default-host' (set ZAY_HOST_ID to disambiguate)", .{});
    return try gpa.dupe(u8, "default-host");
}

/// The legacy pre-#774 identity. Shared by every machine that launched Zay
/// without an env map, so a one-time local-store migration folds only the
/// unambiguous legacy bindings into the current host (#817).
pub const default_host_id: []const u8 = "default-host";

/// Bounded set of owned identities that may describe this physical machine.
/// Alias reads never include `default-host`: that bucket can contain several
/// machines, so only the bounded local migration may promote it.
pub fn hostAliases(
    aliases: *std.ArrayList([]u8),
    gpa: std.mem.Allocator,
    io: std.Io,
    host_id: []const u8,
    env_map: ?*const std.process.Environ.Map,
) !void {
    errdefer deinitHostAliases(gpa, aliases);
    try appendUniqueOwned(aliases, gpa, host_id);
    if (env_map) |em| {
        const env_keys = [_][]const u8{ "ZAY_HOST_ID", "COMPUTERNAME", "HOSTNAME" };
        for (env_keys) |key| {
            const value = em.get(key) orelse continue;
            try appendUniqueOwned(aliases, gpa, value);
        }
    }
    if (machineId(gpa, io)) |id| {
        defer gpa.free(id);
        try appendUniqueOwned(aliases, gpa, id);
    }
}

/// Release every owned slice in `aliases` and the backing list itself.
pub fn deinitHostAliases(gpa: std.mem.Allocator, aliases: *std.ArrayList([]u8)) void {
    for (aliases.items) |alias| gpa.free(alias);
    aliases.deinit(gpa);
}

/// Append a cloned alias only when `value` is non-empty and not already present
/// by exact bytes. Exact deduplication keeps distinct case variants in SQL
/// `IN (...)` predicates, which are case-sensitive in SQLite and PostgreSQL.
fn appendUniqueOwned(aliases: *std.ArrayList([]u8), gpa: std.mem.Allocator, value: []const u8) !void {
    if (value.len == 0) return;
    for (aliases.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    const owned = try gpa.dupe(u8, value);
    errdefer gpa.free(owned);
    try aliases.append(gpa, owned);
}

/// True when `candidate` belongs to the same-machine alias set. Case-insensitive
/// because hostnames and Windows machine names are case-insensitive in
/// practice; exact matches are the common path.
pub fn isHostAlias(candidate: []const u8, aliases: anytype) bool {
    for (aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(candidate, alias)) return true;
    }
    return false;
}

/// Read the OS machine id (`/etc/machine-id`, then `/var/lib/dbus/machine-id`).
/// Returns null on platforms without one or on read failure. Caller owns the
/// result.
pub fn machineId(gpa: std.mem.Allocator, io: std.Io) ?[]u8 {
    const candidates = [_][]const u8{ "/etc/machine-id", "/var/lib/dbus/machine-id" };
    for (candidates) |path| {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch continue;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            gpa.free(raw);
            continue;
        }
        const owned = std.fmt.allocPrint(gpa, "machine:{s}", .{trimmed}) catch {
            gpa.free(raw);
            return null;
        };
        gpa.free(raw);
        return owned;
    }
    return null;
}

test "BackendKind correctly identifies turso_http" {
    try std.testing.expectEqual(BackendKind.turso_http, BackendKind.fromString("turso_http").?);
    try std.testing.expectEqual(BackendKind.turso_http, BackendKind.fromString("turso").?);
    try std.testing.expectEqual(BackendKind.turso_http, BackendKind.fromString("libsql").?);
    try std.testing.expectEqualStrings("turso_http", BackendKind.turso_http.asString());
}

test "BackendKind correctly identifies d1_http" {
    try std.testing.expectEqual(BackendKind.d1_http, BackendKind.fromString("d1_http").?);
    try std.testing.expectEqual(BackendKind.d1_http, BackendKind.fromString("d1").?);
    try std.testing.expectEqual(BackendKind.d1_http, BackendKind.fromString("cloudflare_d1").?);
    try std.testing.expectEqual(BackendKind.d1_http, BackendKind.fromString("cloudflare").?);
    try std.testing.expectEqualStrings("d1_http", BackendKind.d1_http.asString());
}

test "SessionBackend openTurso initializes and deinits cleanly without leaks" {
    const gpa = std.testing.allocator;
    var backend = try SessionBackend.openTurso(gpa, "https://my-db.turso.io", "secret-token", "test-host");
    defer backend.deinit();

    try std.testing.expectEqual(BackendKind.turso_http, backend.kind);
    try std.testing.expectEqualStrings("https://my-db.turso.io", backend.remote_url.?);
    try std.testing.expectEqualStrings("secret-token", backend.remote_token.?);
    try std.testing.expectEqualStrings("test-host", backend.host_id);
    try std.testing.expect(backend.turso != null);
}

test "SessionBackend openD1 initializes and deinits cleanly without leaks" {
    const gpa = std.testing.allocator;
    var backend = try SessionBackend.openD1(gpa, "d1://my-account/my-db", "secret-token", "test-host");
    defer backend.deinit();

    try std.testing.expectEqual(BackendKind.d1_http, backend.kind);
    try std.testing.expectEqualStrings("d1://my-account/my-db", backend.remote_url.?);
    try std.testing.expectEqualStrings("secret-token", backend.remote_token.?);
    try std.testing.expectEqualStrings("test-host", backend.host_id);
    try std.testing.expect(backend.d1 != null);
}

test "BackendKind vocabulary stays byte-identical to the config leaf" {
    inline for (std.meta.fields(database_backend.DatabaseBackendKind)) |field| {
        const leaf_tag: database_backend.DatabaseBackendKind = @field(database_backend.DatabaseBackendKind, field.name);
        const store_tag = BackendKind.fromLeaf(leaf_tag);
        try std.testing.expectEqualStrings(leaf_tag.asString(), store_tag.asString());
        try std.testing.expectEqual(leaf_tag, store_tag.toLeaf());
    }
    try std.testing.expectEqual(@as(?BackendKind, null), BackendKind.fromString("bogus_backend"));
}

test "SessionBackend setTimeoutSeconds updates remote client timeouts" {
    const gpa = std.testing.allocator;
    var turso_backend = try SessionBackend.openTurso(gpa, "https://my-db.turso.io", "secret-token", "test-host");
    defer turso_backend.deinit();
    try std.testing.expectEqual(@as(u32, 30), turso_backend.turso.?.timeout_seconds);
    turso_backend.setTimeoutSeconds(120);
    try std.testing.expectEqual(@as(u32, 120), turso_backend.turso.?.timeout_seconds);

    var d1_backend = try SessionBackend.openD1(gpa, "d1://my-account/my-db", "secret-token", "test-host");
    defer d1_backend.deinit();
    try std.testing.expectEqual(@as(u32, 30), d1_backend.d1.?.timeout_seconds);
    d1_backend.setTimeoutSeconds(45);
    try std.testing.expectEqual(@as(u32, 45), d1_backend.d1.?.timeout_seconds);
}

// #790: pin the host-id precedence so roaming sessions never silently merge
// two machines. The machine-id branch is compared against the live probe
// result instead of assuming the host has /etc/machine-id.
test "resolveHostId prefers explicit override, then hostname, then machine id" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();

    // Empty values are skipped, never used as an identity.
    try env.put("ZAY_HOST_ID", "");
    try env.put("COMPUTERNAME", "");
    try env.put("HOSTNAME", "");
    const fallback = try resolveHostId(gpa, io, &env);
    defer gpa.free(fallback);
    if (machineId(gpa, io)) |id| {
        defer gpa.free(id);
        try std.testing.expectEqualStrings(id, fallback);
    } else {
        try std.testing.expectEqualStrings("default-host", fallback);
    }

    try env.put("HOSTNAME", "host-name");
    const from_hostname = try resolveHostId(gpa, io, &env);
    defer gpa.free(from_hostname);
    try std.testing.expectEqualStrings("host-name", from_hostname);

    try env.put("COMPUTERNAME", "computer-name");
    const from_computername = try resolveHostId(gpa, io, &env);
    defer gpa.free(from_computername);
    try std.testing.expectEqualStrings("computer-name", from_computername);

    try env.put("ZAY_HOST_ID", "explicit-id");
    const from_override = try resolveHostId(gpa, io, &env);
    defer gpa.free(from_override);
    try std.testing.expectEqualStrings("explicit-id", from_override);

    // An empty override falls back to the OS identity instead of winning.
    try env.put("ZAY_HOST_ID", "");
    const after_empty_override = try resolveHostId(gpa, io, &env);
    defer gpa.free(after_empty_override);
    try std.testing.expectEqualStrings("computer-name", after_empty_override);

    // A null env map skips every env branch and lands on the machine id.
    const without_env = try resolveHostId(gpa, io, null);
    defer gpa.free(without_env);
    if (machineId(gpa, io)) |id| {
        defer gpa.free(id);
        try std.testing.expectEqualStrings(id, without_env);
    } else {
        try std.testing.expectEqualStrings("default-host", without_env);
    }
}

// #790: the local query path materializes rows eagerly, so it needs its own
// ceiling; a remote response is bounded by its byte budget instead. The CTE
// generates rows without touching a table, keeping the test cheap.
test "local query rejects results above the row ceiling and still serves small ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const connection = try db.Connection.open(":memory:", .{});
    var backend = try SessionBackend.openLocal(gpa, connection, "test-host", ":memory:");
    defer backend.deinit();

    const oversized =
        "WITH RECURSIVE c(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM c WHERE x < 100001) SELECT x FROM c";
    try std.testing.expectError(error.QueryTooManyRows, backend.query(io, oversized, &.{}));

    // The connection is still usable after the refusal: the query is aborted
    // mid-materialization, not left half-consumed.
    var small = try backend.query(io, "select 7 as value", &.{});
    defer small.deinit();
    try std.testing.expectEqual(@as(usize, 1), small.rows.len);
    try std.testing.expectEqual(@as(i64, 7), small.rows[0][0].int);

    const at_limit =
        "WITH RECURSIVE c(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM c WHERE x < 100000) SELECT x FROM c";
    var boundary = try backend.query(io, at_limit, &.{});
    defer boundary.deinit();
    try std.testing.expectEqual(local_query_max_rows, boundary.rows.len);
}

// #790: mirror the Turso/D1 rule — the first NON-NULL cell decides the
// reported column type, so a leading NULL must not surface as `.null`.
test "local query infers column type from the first non-NULL row" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const connection = try db.Connection.open(":memory:", .{});
    var backend = try SessionBackend.openLocal(gpa, connection, "test-host", ":memory:");
    defer backend.deinit();

    // No column affinity so the second row keeps its integer type (a TEXT
    // column would coerce 42 to '42' and the test could not tell the two
    // implementations apart).
    try backend.exec(io, "create table probe(id integer primary key, value)", &.{});
    try backend.exec(io, "insert into probe(id, value) values (1, null)", &.{});
    try backend.exec(io, "insert into probe(id, value) values (2, 42)", &.{});

    var result = try backend.query(io, "select value from probe order by id", &.{});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.rows.len);
    try std.testing.expect(result.rows[0][0] == .null);
    try std.testing.expectEqual(@as(i64, 42), result.rows[1][0].int);
    // First non-NULL cell is the integer 42: a first-cell-only implementation
    // would see NULL and fall back to the `.null -> .text` coercion instead.
    try std.testing.expectEqual(ColumnType.int, result.types[0]);

    // All-NULL columns have no better answer than text, matching Turso/D1.
    var all_null = try backend.query(io, "select null as empty", &.{});
    defer all_null.deinit();
    try std.testing.expectEqual(ColumnType.text, all_null.types[0]);
}

test "hostAliases collects owned unique aliases without default-host and handles OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("ZAY_HOST_ID", "Debian");
    try env.put("COMPUTERNAME", "");
    try env.put("HOSTNAME", "debian");

    var aliases: std.ArrayList([]u8) = .empty;
    defer deinitHostAliases(gpa, &aliases);
    try hostAliases(&aliases, gpa, io, "Debian", &env);

    // Exact deduplication keeps both "Debian" and "debian" for case-sensitive
    // SQL `IN (...)` predicates, while never including `default_host_id`.
    try std.testing.expect(aliases.items.len >= 2);
    try std.testing.expectEqualStrings("Debian", aliases.items[0]);
    try std.testing.expectEqualStrings("debian", aliases.items[1]);
    try std.testing.expect(!isHostAlias(default_host_id, aliases.items));
    try std.testing.expect(isHostAlias("DEBIAN", aliases.items));

    if (machineId(gpa, io)) |id| {
        defer gpa.free(id);
        // Must still be valid owned memory after `hostAliases` returns.
        try std.testing.expectEqualStrings(id, aliases.items[aliases.items.len - 1]);
    }

    // OOM at any point in `hostAliases` must unwind cleanly without leaking.
    var fail_index: usize = 0;
    while (fail_index < 12) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var oom_aliases: std.ArrayList([]u8) = .empty;
        hostAliases(&oom_aliases, fa.allocator(), io, "Debian", &env) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        deinitHostAliases(fa.allocator(), &oom_aliases);
        break;
    }
}
