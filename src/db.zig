const std = @import("std");
const c = @import("c");
const paths = @import("paths.zig");

const assert = std.debug.assert;

pub const service = @import("db/service.zig");
pub const Service = service.Client;
pub const turso = @import("db/turso.zig");
pub const Turso = turso.Client;
pub const d1 = @import("db/d1.zig");
pub const D1 = d1.Client;

pub const Error = error{
    Misuse,
    Sqlite,
    SqliteBusy,
    ConstraintFailed,
    ConstraintPrimaryKey,
    OutOfMemory,
};

pub const OpenFlags = packed struct(c_int) {
    readonly: bool = false,
    readwrite: bool = true,
    create: bool = true,
    uri: bool = false,
    memory: bool = false,
    no_mutex: bool = false,
    full_mutex: bool = false,
    shared_cache: bool = false,
    private_cache: bool = false,
    _reserved: u23 = 0,

    pub fn bits(self: OpenFlags) c_int {
        var value: c_int = 0;
        if (self.readonly) value |= c.SQLITE_OPEN_READONLY;
        if (self.readwrite) value |= c.SQLITE_OPEN_READWRITE;
        if (self.create) value |= c.SQLITE_OPEN_CREATE;
        if (self.uri) value |= c.SQLITE_OPEN_URI;
        if (self.memory) value |= c.SQLITE_OPEN_MEMORY;
        if (self.no_mutex) value |= c.SQLITE_OPEN_NOMUTEX;
        if (self.full_mutex) value |= c.SQLITE_OPEN_FULLMUTEX;
        if (self.shared_cache) value |= c.SQLITE_OPEN_SHAREDCACHE;
        if (self.private_cache) value |= c.SQLITE_OPEN_PRIVATECACHE;
        return value;
    }
};

pub const Connection = struct {
    handle: *c.sqlite3,

    pub fn open(path: []const u8, flags: OpenFlags) Error!Connection {
        assert(path.len > 0);
        var path_buffer: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len >= path_buffer.len) return error.Misuse;
        @memcpy(path_buffer[0..path.len], path);
        path_buffer[path.len] = 0;

        var handle: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(path_buffer[0..path.len :0].ptr, &handle, flags.bits(), null);
        if (rc != c.SQLITE_OK) {
            if (handle) |h| _ = c.sqlite3_close(h);
            if (rc == c.SQLITE_BUSY) return error.SqliteBusy;
            return error.Sqlite;
        }
        return .{ .handle = handle orelse return error.Sqlite };
    }

    pub fn close(self: *Connection) void {
        _ = c.sqlite3_close(self.handle);
        self.* = undefined;
    }

    /// Execute a SQL statement. SAFETY: sql MUST be a hardcoded string literal,
    /// never user-controlled input. All callers in this codebase use hardcoded
    /// SQL (schema migrations, transaction commands). For dynamic queries with
    /// user input, use prepare() + bindText()/bindInt() etc. for parameterization.
    pub fn exec(self: *Connection, sql: []const u8) Error!void {
        assert(sql.len > 0);
        var statement = try self.prepare(sql);
        defer statement.finalize();
        while (true) {
            if (try statement.step()) |_| {} else break;
        }
    }

    pub fn prepare(self: *Connection, sql: []const u8) Error!Statement {
        assert(sql.len > 0);
        var sql_buffer: [4096:0]u8 = undefined;
        if (sql.len >= sql_buffer.len) return error.Misuse;
        @memcpy(sql_buffer[0..sql.len], sql);
        sql_buffer[sql.len] = 0;

        var handle: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v3(self.handle, sql_buffer[0..sql.len :0].ptr, @intCast(sql.len), 0, &handle, null);
        if (rc == c.SQLITE_BUSY) return error.SqliteBusy;
        if (rc != c.SQLITE_OK) return error.Sqlite;
        return .{ .connection = self.handle, .handle = handle orelse return error.Sqlite };
    }

    pub fn lastInsertRowid(self: *const Connection) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }

    pub fn changes(self: *const Connection) i32 {
        return c.sqlite3_changes(self.handle);
    }

    pub fn errorMessage(self: *const Connection) [:0]const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }
};

pub const Statement = struct {
    connection: *c.sqlite3,
    handle: *c.sqlite3_stmt,

    pub fn finalize(self: *Statement) void {
        _ = c.sqlite3_finalize(self.handle);
        self.* = undefined;
    }

    pub fn reset(self: *Statement) Error!void {
        try self.check(c.sqlite3_reset(self.handle));
    }

    pub fn clearBindings(self: *Statement) Error!void {
        try self.check(c.sqlite3_clear_bindings(self.handle));
    }

    pub fn step(self: *Statement) Error!?Row {
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.SQLITE_ROW) return Row{ .handle = self.handle };
        if (rc == c.SQLITE_DONE) return null;
        if ((rc & 0xff) == c.SQLITE_BUSY) return error.SqliteBusy;
        if ((rc & 0xff) == c.SQLITE_CONSTRAINT) return self.constraintError();
        return error.Sqlite;
    }

    pub fn bindNull(self: *Statement, index: i32) Error!void {
        assert(index > 0);
        try self.check(c.sqlite3_bind_null(self.handle, index));
    }

    pub fn bindInt(self: *Statement, index: i32, value: i64) Error!void {
        assert(index > 0);
        try self.check(c.sqlite3_bind_int64(self.handle, index, value));
    }

    pub fn bindFloat(self: *Statement, index: i32, value: f64) Error!void {
        assert(index > 0);
        try self.check(c.sqlite3_bind_double(self.handle, index, value));
    }

    pub fn bindText(self: *Statement, index: i32, value: []const u8) Error!void {
        assert(index > 0);
        const len = std.math.cast(c_int, value.len) orelse return error.Misuse;
        try self.check(c.sqlite3_bind_text(self.handle, index, value.ptr, len, sqliteTransient()));
    }

    pub fn bindBlob(self: *Statement, index: i32, value: []const u8) Error!void {
        assert(index > 0);
        const len = std.math.cast(c_int, value.len) orelse return error.Misuse;
        try self.check(c.sqlite3_bind_blob(self.handle, index, value.ptr, len, sqliteTransient()));
    }

    pub fn bindValue(self: *Statement, index: i32, value: Value) Error!void {
        assert(index > 0);
        switch (value) {
            .null => try self.bindNull(index),
            .int => |v| try self.bindInt(index, v),
            .float => |v| try self.bindFloat(index, v),
            .text => |v| try self.bindText(index, v),
            .blob => |v| try self.bindBlob(index, v),
        }
    }

    pub fn columnCount(self: *const Statement) i32 {
        return c.sqlite3_column_count(self.handle);
    }

    pub fn columnName(self: *const Statement, index: i32) [:0]const u8 {
        assert(index >= 0);
        assert(index < self.columnCount());
        return std.mem.span(c.sqlite3_column_name(self.handle, index));
    }

    pub fn isReadOnly(self: *const Statement) bool {
        return c.sqlite3_stmt_readonly(self.handle) != 0;
    }

    pub fn errorMessage(self: *const Statement) [:0]const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.connection));
    }

    fn check(self: *Statement, rc: c_int) Error!void {
        if (rc == c.SQLITE_OK) return;
        if ((rc & 0xff) == c.SQLITE_BUSY) return error.SqliteBusy;
        if ((rc & 0xff) == c.SQLITE_CONSTRAINT) return self.constraintError();
        return error.Sqlite;
    }

    fn constraintError(self: *const Statement) Error {
        // Distinguish primary-key collisions from FK/NOT NULL/UNIQUE/CHECK
        // violations via SQLite's extended errcode so callers only retry PKs (#696).
        if (c.sqlite3_extended_errcode(self.connection) == c.SQLITE_CONSTRAINT_PRIMARYKEY) {
            return error.ConstraintPrimaryKey;
        }
        return error.ConstraintFailed;
    }
};

pub const Row = struct {
    handle: *c.sqlite3_stmt,

    pub fn columnCount(self: *const Row) i32 {
        return c.sqlite3_column_count(self.handle);
    }

    pub fn columnName(self: *const Row, index: i32) [:0]const u8 {
        assert(index >= 0);
        assert(index < self.columnCount());
        return std.mem.span(c.sqlite3_column_name(self.handle, index));
    }

    pub fn columnType(self: *const Row, index: i32) ColumnType {
        assert(index >= 0);
        assert(index < self.columnCount());
        return ColumnType.fromSqlite(c.sqlite3_column_type(self.handle, index));
    }

    pub fn int(self: *const Row, index: i32) i64 {
        assert(index >= 0);
        assert(index < self.columnCount());
        return c.sqlite3_column_int64(self.handle, index);
    }

    pub fn float(self: *const Row, index: i32) f64 {
        assert(index >= 0);
        assert(index < self.columnCount());
        return c.sqlite3_column_double(self.handle, index);
    }

    pub fn text(self: *const Row, index: i32) []const u8 {
        assert(index >= 0);
        assert(index < self.columnCount());
        const ptr = c.sqlite3_column_text(self.handle, index) orelse return "";
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, index));
        return ptr[0..len];
    }

    pub fn blob(self: *const Row, index: i32) []const u8 {
        assert(index >= 0);
        assert(index < self.columnCount());
        const ptr = c.sqlite3_column_blob(self.handle, index) orelse return "";
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, index));
        const bytes: [*]const u8 = @ptrCast(ptr);
        return bytes[0..len];
    }

    pub fn value(self: *const Row, index: i32) ValueRef {
        assert(index >= 0);
        assert(index < self.columnCount());
        return switch (self.columnType(index)) {
            .null => .null,
            .int => .{ .int = self.int(index) },
            .float => .{ .float = self.float(index) },
            .text => .{ .text = self.text(index) },
            .blob => .{ .blob = self.blob(index) },
        };
    }
};

pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
};

pub const ValueRef = Value;

/// Convert a decoded JSON value from a remote backend into a `Value`. Non-scalar
/// cells (arrays, objects) are stringified rather than silently dropped, and
/// `number_string` cells are parsed back to int/float when possible. Shared by
/// the D1 and companion-service clients so both read paths agree (#657).
pub fn valueFromJson(allocator: std.mem.Allocator, val: std.json.Value) !Value {
    return switch (val) {
        .null => .null,
        .bool => |b| .{ .int = if (b) 1 else 0 },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |ns| blk: {
            if (std.fmt.parseInt(i64, ns, 10)) |i| {
                break :blk .{ .int = i };
            } else |_| {
                if (std.fmt.parseFloat(f64, ns)) |f| {
                    break :blk .{ .float = f };
                } else |_| {
                    break :blk .{ .text = try allocator.dupe(u8, ns) };
                }
            }
        },
        .string => |s| .{ .text = try allocator.dupe(u8, s) },
        .array, .object => blk: {
            var str_buf: std.Io.Writer.Allocating = .init(allocator);
            defer str_buf.deinit();
            try std.json.Stringify.value(val, .{}, &str_buf.writer);
            break :blk .{ .text = try str_buf.toOwnedSlice() };
        },
    };
}

pub const ColumnType = enum {
    int,
    float,
    text,
    blob,
    null,

    fn fromSqlite(value: c_int) ColumnType {
        return switch (value) {
            c.SQLITE_INTEGER => .int,
            c.SQLITE_FLOAT => .float,
            c.SQLITE_TEXT => .text,
            c.SQLITE_BLOB => .blob,
            c.SQLITE_NULL => .null,
            else => .null,
        };
    }
};

/// Map a SQLite declared type string to the local column type. Case-insensitive;
/// affinity prefixes and unknown types fall back to `.text`.
pub fn parseTypeString(s: []const u8) ColumnType {
    if (std.ascii.eqlIgnoreCase(s, "int") or std.ascii.eqlIgnoreCase(s, "integer")) return .int;
    if (std.ascii.eqlIgnoreCase(s, "float") or std.ascii.eqlIgnoreCase(s, "real") or std.ascii.eqlIgnoreCase(s, "double")) return .float;
    if (std.ascii.eqlIgnoreCase(s, "blob")) return .blob;
    if (std.ascii.eqlIgnoreCase(s, "null")) return .null;
    return .text;
}

test "parseTypeString maps standard types" {
    try std.testing.expectEqual(ColumnType.int, parseTypeString("int"));
    try std.testing.expectEqual(ColumnType.int, parseTypeString("INTEGER"));
    try std.testing.expectEqual(ColumnType.float, parseTypeString("real"));
    try std.testing.expectEqual(ColumnType.float, parseTypeString("double"));
    try std.testing.expectEqual(ColumnType.blob, parseTypeString("blob"));
    try std.testing.expectEqual(ColumnType.null, parseTypeString("null"));
    try std.testing.expectEqual(ColumnType.text, parseTypeString("VARCHAR(255)"));
    try std.testing.expectEqual(ColumnType.text, parseTypeString("TEXT"));
}

test "valueFromJson stringifies non-scalar cells and parses number_string" {
    const gpa = std.testing.allocator;

    // Arrays/objects are stringified, never silently dropped to NULL (#657).
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, "[]", .{});
    defer parsed.deinit();
    const arr = try valueFromJson(gpa, parsed.value);
    defer gpa.free(arr.text);
    try std.testing.expectEqualStrings("[]", arr.text);

    const parsed_obj = try std.json.parseFromSlice(std.json.Value, gpa, "{}", .{});
    defer parsed_obj.deinit();
    const obj = try valueFromJson(gpa, parsed_obj.value);
    defer gpa.free(obj.text);
    try std.testing.expectEqualStrings("{}", obj.text);

    // number_string is parsed back to int/float when it fits.
    const ns_int = try valueFromJson(gpa, .{ .number_string = "42" });
    try std.testing.expectEqual(@as(i64, 42), ns_int.int);
    const ns_float = try valueFromJson(gpa, .{ .number_string = "3.5" });
    try std.testing.expectEqual(@as(f64, 3.5), ns_float.float);
}

/// SQLITE_TRANSIENT ((sqlite3_destructor_type)-1): SQLite copies the bound
/// content immediately. Eliminates the entire class of dangling-pointer bugs
/// where the caller's buffer is freed or reallocated between bind and step.
/// A function, not a const: on aarch64 function pointers carry 4-byte
/// alignment, so @ptrFromInt rejects a *comptime-known* all-ones address
/// (x86_64 tolerates it — this only surfaced when the macOS build landed).
/// The undefined-init var keeps the value out of comptime; LLVM still folds
/// it to the constant. The sentinel is only ever compared by SQLite, never
/// dereferenced.
fn sqliteTransient() ?*const fn (?*anyopaque) callconv(.c) void {
    var address: usize = undefined;
    address = std.math.maxInt(usize);
    return @ptrFromInt(address);
}

/// Resolve the default database path under `home_dir`.
/// Platform-correct base: Windows -> %APPDATA%\zay, POSIX -> ~/.config/zay.
pub fn getDbPath(allocator: std.mem.Allocator, home_dir: []const u8) ![]u8 {
    assert(home_dir.len > 0);
    const data_dir = try paths.getBaseDataDir(allocator, home_dir);
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, "zay.db" });
}

test "open in-memory database and query row" {
    var connection = try Connection.open(":memory:", .{});
    defer connection.close();

    try connection.exec("create table test(id integer primary key, name text not null)");
    var insert = try connection.prepare("insert into test(name) values (?)");
    defer insert.finalize();
    try insert.bindText(1, "zay");
    try std.testing.expect(try insert.step() == null);
    try std.testing.expectEqual(@as(i32, 1), connection.changes());

    var query = try connection.prepare("select id, name from test");
    defer query.finalize();
    const row = (try query.step()) orelse return error.TestFailed;
    try std.testing.expectEqual(@as(i64, 1), row.int(0));
    try std.testing.expectEqualStrings("zay", row.text(1));
    try std.testing.expect(try query.step() == null);
}

test "getDbPath: resolves to zay.db under the platform config dir" {
    const gpa = std.testing.allocator;
    const db_path = try getDbPath(gpa, "PREFIX");
    defer gpa.free(db_path);

    // Must end in zay.db and live under the platform config base
    try std.testing.expect(std.mem.endsWith(u8, db_path, "zay.db"));

    const base = try paths.platformConfigDir(gpa, "PREFIX");
    defer gpa.free(base);

    const expected = try std.fs.path.join(gpa, &.{ base, "zay.db" });
    defer gpa.free(expected);

    try std.testing.expect(paths.pathsEqual(db_path, expected));
}

test "constraintError distinguishes primary key collision from other constraints" {
    var connection = try Connection.open(":memory:", .{});
    defer connection.close();

    try connection.exec("pragma foreign_keys = on");
    try connection.exec("create table parents(id text primary key)");
    try connection.exec("create table items(id text primary key, parent_id text references parents(id), tag text not null unique)");
    try connection.exec("insert into parents(id) values ('p1')");
    try connection.exec("insert into items(id, parent_id, tag) values ('k1', 'p1', 't1')");

    // Primary key collision -> ConstraintPrimaryKey.
    {
        var stmt = try connection.prepare("insert into items(id, parent_id, tag) values ('k1', 'p1', 't2')");
        defer stmt.finalize();
        try std.testing.expectError(error.ConstraintPrimaryKey, stmt.step());
    }

    // Foreign key violation -> ConstraintFailed.
    {
        var stmt = try connection.prepare("insert into items(id, parent_id, tag) values ('k2', 'missing', 't2')");
        defer stmt.finalize();
        try std.testing.expectError(error.ConstraintFailed, stmt.step());
    }

    // NOT NULL violation -> ConstraintFailed.
    {
        var stmt = try connection.prepare("insert into items(id, parent_id, tag) values ('k3', 'p1', null)");
        defer stmt.finalize();
        try std.testing.expectError(error.ConstraintFailed, stmt.step());
    }

    // UNIQUE violation (non-PK) -> ConstraintFailed.
    {
        var stmt = try connection.prepare("insert into items(id, parent_id, tag) values ('k4', 'p1', 't1')");
        defer stmt.finalize();
        try std.testing.expectError(error.ConstraintFailed, stmt.step());
    }
}

test "db.service declarations" {
    _ = service;
    _ = turso;
}
