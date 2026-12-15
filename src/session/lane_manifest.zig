//! Lane crash-recovery manifest storage (`lanes` + `driver_pins` tables).
//!
//! Git (`git worktree list`) remains THE AUTHORITY on whether a worktree
//! exists; this module only ENRICHES that view with the data git does not
//! carry — the linked session, a display title, and the open/parked
//! lifecycle state. Two invariants follow:
//!
//!  1. Every write is best-effort for its caller. Lane spawn, teardown, and
//!     the shutdown sweep must never fail because enrichment did, so UI-thread
//!     callers (`tui/lanes/recovery.zig`) use the runtime's configured session
//!     backend and swallow/log errors, while startup/shutdown wrappers
//!     (`recordDriverPin`, `parkAllOpenBestEffort`) open a short-lived store
//!     manager and log failures; a lost row degrades crash recovery, never the
//!     operation that produced it.
//!  2. The manifest can lag reality. A worktree deleted by hand keeps its
//!     stale row until reconciliation, so readers must re-check git before
//!     acting on what a recovered row claims.
//!
//! Core ops take a backend-agnostic `Target`: production wires it to the
//! configured `SessionBackend`, so remote session ids are written to the
//! remote store (never to the local SQLite file, whose FK rejects them).
//! Tests wire it to a SQLite-backed stand-in, including an FK-less variant
//! that models the remote schema. The wrappers own the logging policy.

const std = @import("std");
const log = std.log.scoped(.lane_manifest);

const db = @import("../db.zig");
const backend_mod = @import("backend.zig");
const session_mod = @import("../session.zig");

const assert = std.debug.assert;

// Backend exec/query surface errors include transport failures, so callers
// must not assume the narrow local `db.Error` set. Every caller treats an
// error as a best-effort miss and logs `@errorName`.
pub const Error = anyerror;

/// Duck-typed execution surface shared by the configured `SessionBackend`
/// and test stand-ins. `exec` covers single-statement mutations (each manifest
/// op is one statement, so `INV-DB-BATCH` never applies here) and `query`
/// covers reads. `host_id` is stamped on writes; `host_aliases` bounds reads
/// so one machine never restores another machine's lanes.
pub fn Target(comptime Backend: type) type {
    return struct {
        backend: Backend,
        io: std.Io,
        host_id: []const u8,
        host_aliases: []const []const u8 = &.{},

        pub fn exec(self: *const @This(), sql: []const u8, params: []const backend_mod.SqlParam) !void {
            return self.backend.exec(self.io, sql, params);
        }

        pub fn query(self: *const @This(), sql: []const u8, params: []const backend_mod.SqlParam) !backend_mod.QueryResult {
            return self.backend.query(self.io, sql, params);
        }
    };
}

/// Production seam: the manager's configured backend is the only I/O surface;
/// its `connection` field is a throwaway `:memory:` placeholder for remote
/// managers and must never be used for manifest ops.
pub fn managerTarget(manager: *session_mod.SessionManager) Target(*backend_mod.SessionBackend) {
    return .{
        .backend = &manager.backend,
        .io = manager.io,
        .host_id = manager.host_id,
        .host_aliases = manager.host_aliases.items,
    };
}

/// Lifecycle states of a lane row. Only these two values are valid; writers
/// assert them (the DB column carries no CHECK constraint).
pub const state_open = "open";
pub const state_parked = "parked";

fn isValidState(state: []const u8) bool {
    return std.mem.eql(u8, state, state_open) or std.mem.eql(u8, state, state_parked);
}

/// One row of the `lanes` manifest. All strings are owned by the record;
/// free with `deinit` (or `freeRows` for a whole slice).
pub const LaneRow = struct {
    worktree_path: []u8,
    repo_key: []u8,
    session_id: ?[]u8,
    title: ?[]u8,
    state: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *LaneRow, gpa: std.mem.Allocator) void {
        gpa.free(self.worktree_path);
        gpa.free(self.repo_key);
        gpa.free(self.state);
        if (self.session_id) |id| gpa.free(id);
        if (self.title) |title| gpa.free(title);
        self.* = undefined;
    }
};

/// Borrowed-input mirror of LaneRow for writes. `state` is one of
/// `state_open`/`state_parked`.
pub const LaneInput = struct {
    worktree_path: []const u8,
    repo_key: []const u8,
    session_id: ?[]const u8,
    title: ?[]const u8,
    state: []const u8,
    now_ms: i64,
};

/// Free a slice returned by `loadOpenRows` (and every record in it).
pub fn freeRows(gpa: std.mem.Allocator, rows: []LaneRow) void {
    for (rows) |*row| row.deinit(gpa);
    gpa.free(rows);
}

/// The `worktree_path` primary key is matched byte-exactly by SQL, but its
/// two producers disagree on separators: lanes store the native form
/// (`std.fs.path.join`, backslashes on Windows) while git-derived callers
/// pass forward slashes (`git worktree list --porcelain`). Normalize to
/// forward slashes at this boundary so every producer addresses the same
/// row. Worktree paths are always `<config>/worktrees/<hex>` — a literal
/// backslash can never be meaningful in them. `repo_key` is deliberately
/// NOT normalized: both of its producers use the same launch-cwd string.
const PathKey = struct { slice: []const u8, owned: bool };

fn pathKey(gpa: std.mem.Allocator, path: []const u8) Error!PathKey {
    if (std.mem.indexOfScalar(u8, path, '\\') == null) return .{ .slice = path, .owned = false };
    const out = try gpa.dupe(u8, path);
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return .{ .slice = out, .owned = true };
}

fn releaseKey(gpa: std.mem.Allocator, key: PathKey) void {
    if (key.owned) gpa.free(key.slice);
}

/// The bounded host set used in SQL `IN (...)` predicates. A manager's alias
/// list is already capped (`session.host_alias_max`); the cap here is defense
/// in depth so a corrupted target cannot turn a read into an unbounded scan.
const host_filter_max: usize = 8;

/// Build a host predicate plus its bound parameters. NULL (legacy rows written
/// before v8 stamped `host_id`) is treated as this host: the remote manifest
/// had no writers before backend-aware routing, so no foreign NULL rows exist.
/// Caller frees the returned fragment; `params` is appended in place.
fn hostFilter(gpa: std.mem.Allocator, target: anytype, params: *std.ArrayList(backend_mod.SqlParam)) Error![]u8 {
    var unique: std.ArrayList([]const u8) = .empty;
    defer unique.deinit(gpa);
    try appendAlias(gpa, &unique, target.host_id);
    for (target.host_aliases) |alias| {
        if (unique.items.len >= host_filter_max) break;
        try appendAlias(gpa, &unique, alias);
    }
    if (unique.items.len == 0) return try gpa.dupe(u8, "(host_id is null)");
    var placeholders: std.ArrayList(u8) = .empty;
    defer placeholders.deinit(gpa);
    for (unique.items, 0..) |alias, i| {
        if (i > 0) try placeholders.append(gpa, ',');
        try placeholders.append(gpa, '?');
        try params.append(gpa, .{ .text = alias });
    }
    return try std.fmt.allocPrint(gpa, "(host_id is null or host_id in ({s}))", .{placeholders.items});
}

fn appendAlias(gpa: std.mem.Allocator, unique: *std.ArrayList([]const u8), alias: []const u8) Error!void {
    if (alias.len == 0) return;
    // Exact-byte dedup, like `backend.hostAliases`: SQL `IN (...)` is
    // case-sensitive, so both "Debian" and "debian" must stay in the predicate.
    for (unique.items) |existing| {
        if (std.mem.eql(u8, existing, alias)) return;
    }
    try unique.append(gpa, alias);
}

/// Insert or update one lane row, keyed by `worktree_path`. On conflict the
/// update preserves the row's birth facts (`created_at_ms`, the original
/// `repo_key`) and keeps the stored `title` when `input.title` is null — a
/// caller that doesn't know the title must not erase one already recorded.
/// Writes always stamp the current host (INV-HOST-ID).
pub fn upsertLane(gpa: std.mem.Allocator, target: anytype, input: LaneInput) Error!void {
    assert(isValidState(input.state));
    const key = try pathKey(gpa, input.worktree_path);
    defer releaseKey(gpa, key);
    const sql = "insert into lanes(worktree_path, repo_key, session_id, title, state, created_at_ms, updated_at_ms, host_id) values (?, ?, ?, ?, ?, ?, ?, ?) " ++
        "on conflict(worktree_path) do update set session_id = excluded.session_id, title = coalesce(excluded.title, title), state = excluded.state, updated_at_ms = excluded.updated_at_ms, host_id = excluded.host_id";
    const params = [_]backend_mod.SqlParam{
        .{ .text = key.slice },
        .{ .text = input.repo_key },
        if (input.session_id) |id| .{ .text = id } else .null,
        if (input.title) |title| .{ .text = title } else .null,
        .{ .text = input.state },
        .{ .int = input.now_ms },
        .{ .int = input.now_ms },
        .{ .text = target.host_id },
    };
    try target.exec(sql, &params);
}

/// Remove one lane row. Matching no rows is fine — teardown cleanup is
/// idempotent by contract (a previous crash may have deleted it already).
/// Keyed by `worktree_path` (the PK), so no host predicate is needed: callers
/// pass only paths they own — the live lane being torn down or a row already
/// returned by the host-filtered `loadOpenRows`/`lookupLane`.
pub fn deleteLane(gpa: std.mem.Allocator, target: anytype, worktree_path: []const u8) Error!void {
    const key = try pathKey(gpa, worktree_path);
    defer releaseKey(gpa, key);
    try target.exec("delete from lanes where worktree_path = ?", &.{.{ .text = key.slice }});
}

/// Flip one lane's lifecycle state (open <-> parked) and bump its
/// `updated_at_ms`. A no-op when the row is absent. Like `deleteLane`, this
/// addresses one PK the caller already owns, so it needs no host predicate —
/// unlike the bulk `parkAllOpen` sweep below, which selects by `repo_key`.
pub fn markLaneState(gpa: std.mem.Allocator, target: anytype, worktree_path: []const u8, state: []const u8, now_ms: i64) Error!void {
    assert(isValidState(state));
    const key = try pathKey(gpa, worktree_path);
    defer releaseKey(gpa, key);
    try target.exec("update lanes set state = ?, updated_at_ms = ? where worktree_path = ?", &.{
        .{ .text = state },
        .{ .int = now_ms },
        .{ .text = key.slice },
    });
}

/// Park every still-open lane of `repo_key` owned by this host — the shutdown
/// sweep. A clean exit parks all of THIS machine's open lanes, so an "open"
/// row found later means a crash, not a normal exit. The host predicate is
/// load-bearing on shared remote stores: without it, a clean exit on machine B
/// would durably park machine A's still-open lanes and defeat A's crash
/// recovery (review P2-1). Legacy NULL `host_id` rows stay local.
pub fn parkAllOpen(gpa: std.mem.Allocator, target: anytype, repo_key: []const u8, now_ms: i64) Error!void {
    var params: std.ArrayList(backend_mod.SqlParam) = .empty;
    defer params.deinit(gpa);
    try params.append(gpa, .{ .text = state_parked });
    try params.append(gpa, .{ .int = now_ms });
    try params.append(gpa, .{ .text = repo_key });
    try params.append(gpa, .{ .text = state_open });
    const host = try hostFilter(gpa, target, &params);
    defer gpa.free(host);
    const sql = try std.fmt.allocPrint(
        gpa,
        "update lanes set state = ?, updated_at_ms = ? where repo_key = ? and state = ? and {s}",
        .{host},
    );
    defer gpa.free(sql);
    try target.exec(sql, params.items);
}

/// Load the repo's open lane rows, newest activity first — the
/// crash-recovery candidates. Host-filtered so another machine's rows are
/// never restored from a shared remote store. Caller owns the slice; free
/// with `freeRows`.
pub fn loadOpenRows(gpa: std.mem.Allocator, target: anytype, repo_key: []const u8) Error![]LaneRow {
    var params: std.ArrayList(backend_mod.SqlParam) = .empty;
    defer params.deinit(gpa);
    try params.append(gpa, .{ .text = repo_key });
    try params.append(gpa, .{ .text = state_open });
    const host = try hostFilter(gpa, target, &params);
    defer gpa.free(host);
    const sql = try std.fmt.allocPrint(
        gpa,
        "select worktree_path, repo_key, session_id, title, state, created_at_ms, updated_at_ms from lanes where repo_key = ? and state = ? and {s} order by updated_at_ms desc",
        .{host},
    );
    defer gpa.free(sql);

    var result = try target.query(sql, params.items);
    defer result.deinit();
    var rows: std.ArrayList(LaneRow) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit(gpa);
        rows.deinit(gpa);
    }
    for (0..result.rows.len) |i| {
        try rows.append(gpa, try readLaneRow(gpa, &result, i));
    }
    return rows.toOwnedSlice(gpa);
}

/// Single lane row by primary key, or null when absent (git deleted the
/// worktree, the row belongs to another host, or the manifest never recorded
/// it). Caller owns the record.
pub fn lookupLane(gpa: std.mem.Allocator, target: anytype, worktree_path: []const u8) Error!?LaneRow {
    const key = try pathKey(gpa, worktree_path);
    defer releaseKey(gpa, key);
    var params: std.ArrayList(backend_mod.SqlParam) = .empty;
    defer params.deinit(gpa);
    try params.append(gpa, .{ .text = key.slice });
    const host = try hostFilter(gpa, target, &params);
    defer gpa.free(host);
    const sql = try std.fmt.allocPrint(
        gpa,
        "select worktree_path, repo_key, session_id, title, state, created_at_ms, updated_at_ms from lanes where worktree_path = ? and {s}",
        .{host},
    );
    defer gpa.free(sql);

    var result = try target.query(sql, params.items);
    defer result.deinit();
    if (result.rows.len == 0) return null;
    return try readLaneRow(gpa, &result, 0);
}

/// Pin the driver session for `repo_key` (insert or overwrite). The pin
/// names the session a crash-recovery prompt should resume into. `driver_pins`
/// deliberately has no `host_id` column (see docs): the pin's session is
/// validated for host ownership by `resolveStartupDriverPin` instead.
pub fn upsertDriverPin(target: anytype, repo_key: []const u8, session_id: []const u8, now_ms: i64) Error!void {
    try target.exec(
        "insert into driver_pins(repo_key, session_id, updated_at_ms) values (?, ?, ?) " ++
            "on conflict(repo_key) do update set session_id = excluded.session_id, updated_at_ms = excluded.updated_at_ms",
        &.{
            .{ .text = repo_key },
            .{ .text = session_id },
            .{ .int = now_ms },
        },
    );
}

/// The pinned session id for `repo_key`, or null when unpinned (no row, or
/// the pinned session was deleted and the local FK nulled the column). Caller
/// owns the returned string. Host validation happens in the caller after
/// `resume()` — the pin has no `host_id` column to filter on.
pub fn loadDriverPin(gpa: std.mem.Allocator, target: anytype, repo_key: []const u8) Error!?[]u8 {
    var result = try target.query("select session_id from driver_pins where repo_key = ?", &.{.{ .text = repo_key }});
    defer result.deinit();
    if (result.rows.len == 0) return null;
    const value = result.get(0, 0) orelse return null;
    return switch (value) {
        .null => null,
        .text => |text| try gpa.dupe(u8, text),
        else => error.InvalidRow,
    };
}

/// Column read mirrors `session.readSummaryFromRow`: nullable columns checked
/// by type, owned strings duped off the result's arena-backed cells. Each
/// dupe registers its own errdefer so an OOM partway through cannot leak
/// the earlier ones.
fn readLaneRow(gpa: std.mem.Allocator, result: *const backend_mod.QueryResult, row_idx: usize) Error!LaneRow {
    const worktree_path = try dupeColumn(gpa, result, row_idx, 0);
    errdefer gpa.free(worktree_path);
    const repo_key = try dupeColumn(gpa, result, row_idx, 1);
    errdefer gpa.free(repo_key);
    const session_id: ?[]u8 = try optionalColumn(gpa, result, row_idx, 2);
    errdefer if (session_id) |id| gpa.free(id);
    const title: ?[]u8 = try optionalColumn(gpa, result, row_idx, 3);
    errdefer if (title) |t| gpa.free(t);
    const state = try dupeColumn(gpa, result, row_idx, 4);
    errdefer gpa.free(state);
    const created_at_ms = result.getInt(row_idx, 5) orelse return error.InvalidRow;
    const updated_at_ms = result.getInt(row_idx, 6) orelse return error.InvalidRow;
    return .{
        .worktree_path = worktree_path,
        .repo_key = repo_key,
        .session_id = session_id,
        .title = title,
        .state = state,
        .created_at_ms = created_at_ms,
        .updated_at_ms = updated_at_ms,
    };
}

fn dupeColumn(gpa: std.mem.Allocator, result: *const backend_mod.QueryResult, row_idx: usize, col_idx: usize) Error![]u8 {
    const value = result.get(row_idx, col_idx) orelse return error.InvalidRow;
    return switch (value) {
        .text => |text| try gpa.dupe(u8, text),
        else => error.InvalidRow,
    };
}

fn optionalColumn(gpa: std.mem.Allocator, result: *const backend_mod.QueryResult, row_idx: usize, col_idx: usize) Error!?[]u8 {
    const value = result.get(row_idx, col_idx) orelse return error.InvalidRow;
    return switch (value) {
        .null => null,
        .text => |text| try gpa.dupe(u8, text),
        else => error.InvalidRow,
    };
}

/// Wall-clock milliseconds, mirroring `session.zig`'s `nowMs`.
fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.now(.real, io).toMilliseconds();
}

// === best-effort wrappers =====================================================
//
// Startup/shutdown surfaces that lack a live runtime. Each opens a short-lived
// manager through the CONFIGURED store (INV-BACKEND) and turns every failure
// into a `warn` — enrichment must never fail its caller, so none of these
// propagate errors. `fallback_ok` mirrors session creation: it must be true
// only when the session itself landed in the local fallback DB. A run whose
// session is remote must not degrade to local SQLite — sweeping a store that
// holds none of this run's rows would leave the remote `open` rows behind and
// manufacture a false crash-recovery signal on the next launch.

fn openManager(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    store: session_mod.SessionStore,
    host_id: []const u8,
    fallback_ok: bool,
    comptime op_name: []const u8,
) ?session_mod.SessionManager {
    if (home_dir.len == 0) {
        log.warn("lane_manifest." ++ op_name ++ ".failed err=NoHomeDir", .{});
        return null;
    }
    return session_mod.SessionManager.initStore(gpa, io, home_dir, store, host_id, fallback_ok) catch |err| {
        log.warn("lane_manifest." ++ op_name ++ ".failed err={s}", .{@errorName(err)});
        return null;
    };
}

/// Pin the driver session for `repo_key`. Best effort.
pub fn recordDriverPin(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: session_mod.SessionStore,
    home_dir: []const u8,
    host_id: []const u8,
    repo_key: []const u8,
    session_id: []const u8,
    fallback_ok: bool,
) void {
    var manager = openManager(gpa, io, home_dir, store, host_id, fallback_ok, "recordDriverPin") orelse return;
    defer manager.deinit();
    const target = managerTarget(&manager);
    upsertDriverPin(&target, repo_key, session_id, nowMs(io)) catch |err| {
        log.warn("lane_manifest.recordDriverPin.failed err={s}", .{@errorName(err)});
    };
}

/// Park every open lane of `repo_key` (clean-shutdown sweep). Best effort.
pub fn parkAllOpenBestEffort(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: session_mod.SessionStore,
    home_dir: []const u8,
    host_id: []const u8,
    repo_key: []const u8,
    fallback_ok: bool,
) void {
    var manager = openManager(gpa, io, home_dir, store, host_id, fallback_ok, "parkAllOpenBestEffort") orelse {
        // Only a refused fallback leaves rows behind: say what it costs.
        if (fallback_ok or home_dir.len == 0) return;
        log.warn("lane_manifest.parkAllOpenBestEffort.skipped this run's open lanes stay 'open'; a later crash in this repo may offer them as recovery", .{});
        // A session store switched mid-run to a local-backed project still
        // wrote its rows to local SQLite; park those as before.
        var local = openManager(gpa, io, home_dir, store, host_id, true, "parkAllOpenBestEffort.local") orelse return;
        defer local.deinit();
        const local_target = managerTarget(&local);
        parkAllOpen(gpa, &local_target, repo_key, nowMs(io)) catch |err| {
            log.warn("lane_manifest.parkAllOpenBestEffort.failed err={s}", .{@errorName(err)});
        };
        return;
    };
    defer manager.deinit();
    const target = managerTarget(&manager);
    parkAllOpen(gpa, &target, repo_key, nowMs(io)) catch |err| {
        log.warn("lane_manifest.parkAllOpenBestEffort.failed err={s}", .{@errorName(err)});
    };
}

test "lane upsert inserts, then updates preserve birth facts and coalesce the title" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    // Sessions exist first: lanes.session_id is a real foreign key.
    const sid_a = "1" ** 32; // 32 = session_id_len
    const sid_b = "2" ** 32;
    _ = try manager.create("/tmp/zay", .{ .id = sid_a });
    _ = try manager.create("/tmp/zay", .{ .id = sid_b });

    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/.worktrees/aaa",
        .repo_key = "/repo",
        .session_id = sid_a,
        .title = "first title",
        .state = state_open,
        .now_ms = 1000,
    });
    {
        var row = (try lookupLane(gpa, &target, "/repo/.worktrees/aaa")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 1000), row.updated_at_ms);
        try std.testing.expectEqualStrings("/repo", row.repo_key);
        try std.testing.expectEqualStrings("open", row.state);
        try std.testing.expectEqualStrings("first title", row.title.?);
        try std.testing.expectEqualStrings(sid_a, row.session_id.?);
    }

    // Update: new session id + state; null title keeps the stored one;
    // created_at_ms and the original repo_key survive the conflict path.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/.worktrees/aaa",
        .repo_key = "/somewhere/else",
        .session_id = sid_b,
        .title = null,
        .state = state_parked,
        .now_ms = 2000,
    });
    {
        var row = (try lookupLane(gpa, &target, "/repo/.worktrees/aaa")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 2000), row.updated_at_ms);
        try std.testing.expectEqualStrings("/repo", row.repo_key);
        try std.testing.expectEqualStrings("parked", row.state);
        try std.testing.expectEqualStrings("first title", row.title.?);
        try std.testing.expectEqualStrings(sid_b, row.session_id.?);
    }

    // A non-null title replaces the stored one; null session_id unlinks.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/.worktrees/aaa",
        .repo_key = "/repo",
        .session_id = null,
        .title = "second title",
        .state = state_open,
        .now_ms = 3000,
    });
    {
        var row = (try lookupLane(gpa, &target, "/repo/.worktrees/aaa")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("second title", row.title.?);
        try std.testing.expect(row.session_id == null);
    }
}

test "deleteLane removes the row and is idempotent" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    try std.testing.expect((try lookupLane(gpa, &target, "/repo/wt/a")) == null);

    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/wt/a",
        .repo_key = "/repo",
        .session_id = null,
        .title = null,
        .state = state_open,
        .now_ms = 1000,
    });
    try deleteLane(gpa, &target, "/repo/wt/a");
    try std.testing.expect((try lookupLane(gpa, &target, "/repo/wt/a")) == null);

    // Second delete matches no rows and still succeeds (idempotent cleanup).
    try deleteLane(gpa, &target, "/repo/wt/a");
}

test "markLaneState and parkAllOpen flip only the targeted rows" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/a", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });
    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/b", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });
    try upsertLane(gpa, &target, .{ .worktree_path = "/other/wt/c", .repo_key = "/other", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });

    try markLaneState(gpa, &target, "/repo/wt/a", state_parked, 2000);
    {
        var row = (try lookupLane(gpa, &target, "/repo/wt/a")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("parked", row.state);
        try std.testing.expectEqual(@as(i64, 2000), row.updated_at_ms);
    }
    {
        var row = (try lookupLane(gpa, &target, "/repo/wt/b")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("open", row.state);
        try std.testing.expectEqual(@as(i64, 1000), row.updated_at_ms);
    }

    try parkAllOpen(gpa, &target, "/repo", 3000);
    {
        var row = (try lookupLane(gpa, &target, "/repo/wt/b")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("parked", row.state);
        try std.testing.expectEqual(@as(i64, 3000), row.updated_at_ms);
    }
    // The other repo's open lane is untouched by the /repo sweep.
    {
        var row = (try lookupLane(gpa, &target, "/other/wt/c")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("open", row.state);
    }
}

test "loadOpenRows filters by repo and state, newest activity first" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    // No rows yet: an empty (but owned) slice.
    {
        const rows = try loadOpenRows(gpa, &target, "/repo");
        defer freeRows(gpa, rows);
        try std.testing.expectEqual(@as(usize, 0), rows.len);
    }

    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/newest", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 3000 });
    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/oldest", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });
    // Parked rows and other repos' rows are filtered out.
    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/parked", .repo_key = "/repo", .session_id = null, .title = null, .state = state_parked, .now_ms = 9999 });
    try upsertLane(gpa, &target, .{ .worktree_path = "/other/wt/d", .repo_key = "/other", .session_id = null, .title = null, .state = state_open, .now_ms = 5000 });

    const rows = try loadOpenRows(gpa, &target, "/repo");
    defer freeRows(gpa, rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("/repo/wt/newest", rows[0].worktree_path);
    try std.testing.expectEqualStrings("/repo/wt/oldest", rows[1].worktree_path);
    try std.testing.expectEqual(@as(i64, 3000), rows[0].updated_at_ms);
    try std.testing.expectEqual(@as(i64, 1000), rows[1].updated_at_ms);
}

test "deleting the linked session nulls the lane and driver-pin foreign keys" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    var linked = try manager.create("/tmp/zay", .{});
    const linked_id = try gpa.dupe(u8, linked.id.slice());
    defer gpa.free(linked_id);

    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/wt/a",
        .repo_key = "/repo",
        .session_id = linked_id,
        .title = null,
        .state = state_open,
        .now_ms = 1000,
    });
    try upsertDriverPin(&target, "/repo", linked_id, 1000);

    // `on delete set null`: the manifest rows survive, the links don't.
    try manager.deleteSession(linked_id);

    {
        var row = (try lookupLane(gpa, &target, "/repo/wt/a")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expect(row.session_id == null);
    }
    try std.testing.expect((try loadDriverPin(gpa, &target, "/repo")) == null);
}

test "worktree_path keys match across native and git separator spellings" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    // Written with the lane's native (backslash) form — Windows — the row
    // must be reachable by the forward-slash form git prints, and deletable
    // by the mixed form, because SQL matches the key byte-exactly.
    try upsertLane(gpa, &target, .{
        .worktree_path = "C:\\Users\\dev\\AppData\\Roaming\\zay\\worktrees\\aa11bb",
        .repo_key = "C:/repo",
        .session_id = null,
        .title = null,
        .state = state_open,
        .now_ms = 1000,
    });
    {
        var row = (try lookupLane(gpa, &target, "C:/Users/dev/AppData/Roaming/zay/worktrees/aa11bb")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        // The STORED key is the normalized form; later reads by any spelling
        // hit the same row (no duplicate inserts).
        try std.testing.expectEqualStrings("C:/Users/dev/AppData/Roaming/zay/worktrees/aa11bb", row.worktree_path);
    }
    // A second upsert in git form must UPDATE, not insert a duplicate row.
    try upsertLane(gpa, &target, .{
        .worktree_path = "C:/Users/dev/AppData/Roaming/zay/worktrees/aa11bb",
        .repo_key = "C:/repo",
        .session_id = null,
        .title = "renamed",
        .state = state_open,
        .now_ms = 2000,
    });
    {
        var row = (try lookupLane(gpa, &target, "C:\\Users\\dev\\AppData\\Roaming\\zay\\worktrees\\aa11bb")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("renamed", row.title.?);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
    }
    try markLaneState(gpa, &target, "C:/Users/dev/AppData/Roaming/zay/worktrees/aa11bb", state_parked, 3000);
    try deleteLane(gpa, &target, "C:\\Users\\dev\\AppData\\Roaming\\zay\\worktrees\\aa11bb");
    try std.testing.expect((try lookupLane(gpa, &target, "C:/Users/dev/AppData/Roaming/zay/worktrees/aa11bb")) == null);
}

test "driver pin round-trips: absent, set, re-pinned, and deleted-session nulling" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    // Absent → null.
    try std.testing.expect((try loadDriverPin(gpa, &target, "/repo")) == null);

    // Set → id.
    _ = try manager.create("/tmp/zay", .{ .id = "4" ** 32 });
    try upsertDriverPin(&target, "/repo", "4" ** 32, 1000);
    {
        const pin = (try loadDriverPin(gpa, &target, "/repo")) orelse return error.TestFailed;
        defer gpa.free(pin);
        try std.testing.expectEqualStrings("4" ** 32, pin);
    }

    // Re-pinning the same repo overwrites the old pin.
    _ = try manager.create("/tmp/zay", .{ .id = "5" ** 32 });
    try upsertDriverPin(&target, "/repo", "5" ** 32, 2000);
    {
        const pin = (try loadDriverPin(gpa, &target, "/repo")) orelse return error.TestFailed;
        defer gpa.free(pin);
        try std.testing.expectEqualStrings("5" ** 32, pin);
    }

    // Deleting the pinned session nulls the FK → unpinned again.
    try manager.deleteSession("5" ** 32);
    try std.testing.expect((try loadDriverPin(gpa, &target, "/repo")) == null);
}

// === test-only backend target ================================================
//
// Mirrors migration.zig's `SqliteTarget`: drives the same exec/query seam the
// configured SessionBackend exposes, but against SQLite with the REMOTE
// (FK-less) manifest schema. Socket-free, so the #846 failure is reproducible
// on any host without a live Turso/D1/service account.

const SqliteTarget = struct {
    conn: *db.Connection,
    io: std.Io,
    host_id: []const u8,
    host_aliases: []const []const u8 = &.{},

    pub fn exec(self: *const @This(), sql: []const u8, params: []const backend_mod.SqlParam) !void {
        _ = self.io;
        var stmt = try self.conn.prepare(sql);
        defer stmt.finalize();
        for (params, 0..) |p, idx| try stmt.bindValue(@intCast(idx + 1), p);
        while (true) {
            if (try stmt.step()) |_| {} else break;
        }
    }

    pub fn query(self: *const @This(), sql: []const u8, params: []const backend_mod.SqlParam) !backend_mod.QueryResult {
        _ = self.io;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var stmt = try self.conn.prepare(sql);
        defer stmt.finalize();
        for (params, 0..) |p, idx| try stmt.bindValue(@intCast(idx + 1), p);

        const num_cols: usize = @intCast(stmt.columnCount());
        const columns = try aa.alloc([]const u8, num_cols);
        const types = try aa.alloc(db.ColumnType, num_cols);
        for (0..num_cols) |i| {
            columns[i] = try aa.dupe(u8, stmt.columnName(@intCast(i)));
            types[i] = .text;
        }
        var cells_list: std.ArrayList([]backend_mod.SqlParam) = .empty;
        while (try stmt.step()) |row| {
            const cells = try aa.alloc(backend_mod.SqlParam, num_cols);
            for (0..num_cols) |i| {
                const col: i32 = @intCast(i);
                cells[i] = switch (row.columnType(col)) {
                    .null => .null,
                    .int => .{ .int = row.int(col) },
                    .float => .{ .float = row.float(col) },
                    .text => .{ .text = try aa.dupe(u8, row.text(col)) },
                    .blob => .{ .blob = try aa.dupe(u8, row.blob(col)) },
                };
            }
            try cells_list.append(aa, cells);
        }
        const rows = try aa.alloc([]backend_mod.SqlParam, cells_list.items.len);
        @memcpy(rows, cells_list.items);
        return .{ .arena = arena, .columns = columns, .types = types, .rows = rows, .count = rows.len };
    }
};

/// Remote v6/v8 manifest shape: host_id on lanes, NO foreign keys. The local
/// schema keeps its FKs (same-file sessions); the difference is deliberate —
/// remote dangling links are rejected by `resume()` on read instead.
fn createRemoteStyleManifest(conn: *db.Connection) !void {
    try conn.exec("create table sessions(id text primary key, host_id text)");
    try conn.exec("create table lanes(worktree_path text primary key, repo_key text not null, session_id text, title text, state text not null, created_at_ms integer not null, updated_at_ms integer not null, host_id text)");
    try conn.exec("create table driver_pins(repo_key text primary key, session_id text, updated_at_ms integer not null)");
}

// Regression for #846 (red on main with ConstraintFailed): a session id that
// exists only in the configured backend, never in the local sessions.sqlite,
// must be pinnable and linkable through the FK-less remote target.
test "#846 remote-only session id round-trips a pin and a lane through the backend target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try createRemoteStyleManifest(&conn);
    const target = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-a", .host_aliases = &.{"host-a"} };

    const remote_sid = "a" ** 32; // absent from `sessions` in this store too:
    // the FK-less remote schema tolerates it, and `resume()` validates on read.
    try upsertDriverPin(&target, "/repo", remote_sid, 1000);
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/wt/a",
        .repo_key = "/repo",
        .session_id = remote_sid,
        .title = "remote lane",
        .state = state_open,
        .now_ms = 1000,
    });

    {
        const pin = (try loadDriverPin(gpa, &target, "/repo")) orelse return error.TestFailed;
        defer gpa.free(pin);
        try std.testing.expectEqualStrings(remote_sid, pin);
    }
    {
        var row = (try lookupLane(gpa, &target, "/repo/wt/a")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings(remote_sid, row.session_id.?);
    }
}

test "host filter hides another machine's manifest rows in a shared store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try createRemoteStyleManifest(&conn);
    const local = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-a", .host_aliases = &.{ "host-a", "COMPUTERNAME-a" } };
    const foreign = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-b", .host_aliases = &.{"host-b"} };

    try upsertLane(gpa, &local, .{ .worktree_path = "/repo/wt/a", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });
    try upsertLane(gpa, &foreign, .{ .worktree_path = "/repo/wt/b", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 2000 });

    {
        const rows = try loadOpenRows(gpa, &local, "/repo");
        defer freeRows(gpa, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("/repo/wt/a", rows[0].worktree_path);
    }
    try std.testing.expect((try lookupLane(gpa, &local, "/repo/wt/b")) == null);
    // An alias of this machine also sees the row (read-side widening only).
    const aliased = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-a", .host_aliases = &.{"COMPUTERNAME-a"} };
    {
        var row = (try lookupLane(gpa, &aliased, "/repo/wt/a")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("/repo/wt/a", row.worktree_path);
    }
}

// Review P2-1: the shutdown sweep selects by repo_key, so without a host
// predicate a clean exit on host B would park host A's open lanes and break
// A's crash recovery on the next launch.
test "parkAllOpen leaves another machine's open lane open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var conn = try db.Connection.open(":memory:", .{});
    defer conn.close();
    try createRemoteStyleManifest(&conn);
    const local = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-a", .host_aliases = &.{"host-a"} };
    const foreign = SqliteTarget{ .conn = &conn, .io = io, .host_id = "host-b", .host_aliases = &.{"host-b"} };

    try upsertLane(gpa, &local, .{ .worktree_path = "/repo/wt/a", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });
    try upsertLane(gpa, &foreign, .{ .worktree_path = "/repo/wt/b", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 2000 });
    try parkAllOpen(gpa, &local, "/repo", 3000);

    {
        var row = (try lookupLane(gpa, &local, "/repo/wt/a")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings(state_parked, row.state);
        try std.testing.expectEqual(@as(i64, 3000), row.updated_at_ms);
    }
    // Host B's row is still 'open': this machine's clean exit must not
    // consume the crash signal the other machine needs.
    {
        var row = (try lookupLane(gpa, &foreign, "/repo/wt/b")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings(state_open, row.state);
        try std.testing.expectEqual(@as(i64, 2000), row.updated_at_ms);
    }
}

test "backend target stamps the current host id on lane writes" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);
    try upsertLane(gpa, &target, .{ .worktree_path = "/repo/wt/a", .repo_key = "/repo", .session_id = null, .title = null, .state = state_open, .now_ms = 1000 });

    var result = try manager.backend.query(manager.io, "select host_id from lanes where worktree_path = ?", &.{.{ .text = "/repo/wt/a" }});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.rows.len);
    try std.testing.expectEqualStrings(session_mod.default_host_id, result.getText(0, 0).?);
}

test "upsertLane inserts new row and updates existing row preserving created_at_ms and coalescing title" {
    const gpa = std.testing.allocator;
    var manager = try session_mod.SessionManager.init(gpa, std.testing.io, ":memory:");
    defer manager.deinit();
    const target = managerTarget(&manager);

    const sid = "7" ** 32;
    _ = try manager.create("/tmp/zay", .{ .id = sid });

    // 1. Initial insert with null title and null session_id.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/worktrees/lane1",
        .repo_key = "/repo",
        .session_id = null,
        .title = null,
        .state = state_open,
        .now_ms = 1000,
    });

    {
        var row = (try lookupLane(gpa, &target, "/repo/worktrees/lane1")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("/repo/worktrees/lane1", row.worktree_path);
        try std.testing.expectEqualStrings("/repo", row.repo_key);
        try std.testing.expect(row.session_id == null);
        try std.testing.expect(row.title == null);
        try std.testing.expectEqualStrings("open", row.state);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 1000), row.updated_at_ms);
    }

    // 2. Update to set non-null session_id and non-null title.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/worktrees/lane1",
        .repo_key = "/repo",
        .session_id = sid,
        .title = "initial title",
        .state = state_open,
        .now_ms = 1500,
    });

    {
        var row = (try lookupLane(gpa, &target, "/repo/worktrees/lane1")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings(sid, row.session_id.?);
        try std.testing.expectEqualStrings("initial title", row.title.?);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 1500), row.updated_at_ms);
    }

    // 3. Update with null title: existing title is preserved via coalesce.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/worktrees/lane1",
        .repo_key = "/repo",
        .session_id = sid,
        .title = null,
        .state = state_parked,
        .now_ms = 2000,
    });

    {
        var row = (try lookupLane(gpa, &target, "/repo/worktrees/lane1")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("initial title", row.title.?);
        try std.testing.expectEqualStrings("parked", row.state);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 2000), row.updated_at_ms);
    }

    // 4. Update with a new non-null title: title is overwritten.
    try upsertLane(gpa, &target, .{
        .worktree_path = "/repo/worktrees/lane1",
        .repo_key = "/repo",
        .session_id = null,
        .title = "updated title",
        .state = state_open,
        .now_ms = 2500,
    });

    {
        var row = (try lookupLane(gpa, &target, "/repo/worktrees/lane1")) orelse return error.TestFailed;
        defer row.deinit(gpa);
        try std.testing.expectEqualStrings("updated title", row.title.?);
        try std.testing.expect(row.session_id == null);
        try std.testing.expectEqualStrings("open", row.state);
        try std.testing.expectEqual(@as(i64, 1000), row.created_at_ms);
        try std.testing.expectEqual(@as(i64, 2500), row.updated_at_ms);
    }
}
