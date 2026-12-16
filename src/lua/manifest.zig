//! Plugin manifest parsing and validation.
//!
//! A plugin manifest is a `plugin.lua` file at the root of a plugin directory.
//! It returns a Lua table with metadata about the plugin, including
//! permissions and resource limits.

const std = @import("std");
const c = @import("c");
const log = std.log.scoped(.lua);
const State = @import("state.zig").State;
const bridge = @import("bridge.zig");
const sandbox = @import("sandbox.zig");
const platform = @import("platform");
const extraspace_slot = @import("extraspace_slot.zig");

pub const max_manifest_bytes = 256 * 1024;

/// Evaluate metadata without opening any Lua libraries or Zay bridges. The
/// allocator is bounded even during compilation; hooks alone cannot bound C
/// library allocations or parser work. No pcall/coroutine globals are exposed,
/// so a manifest cannot catch a budget error and keep running.
pub fn evaluate(gpa: std.mem.Allocator, bytes: []const u8) !Manifest {
    if (bytes.len > max_manifest_bytes) return error.ManifestTooLarge;
    var budget: ManifestBudget = .{ .deadline_ns = platform.monotonicNowNs() + std.time.ns_per_s };
    const handle = c.lua_newstate(ManifestBudget.allocate, &budget) orelse return error.OutOfMemory;
    var state: State = .{ .handle = handle };
    defer state.deinit();
    extraspace_slot.setManifestBudget(handle, ManifestBudget, &budget);
    c.lua_sethook(handle, ManifestBudget.hook, c.LUA_MASKCOUNT, 1000);
    const source = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    const load_status = c.luaL_loadbufferx(handle, source.ptr, source.len, "plugin.lua", "t");
    if (load_status == c.LUA_ERRMEM) return error.ManifestMemoryLimit;
    if (load_status != c.LUA_OK) return error.InvalidManifest;
    const run_status = c.lua_pcallk(handle, 0, 1, 0, 0, null);
    if (run_status == c.LUA_ERRMEM) return error.ManifestMemoryLimit;
    if (budget.exhausted) return error.ManifestInstructionLimit;
    if (run_status != c.LUA_OK) return error.InvalidManifest;
    return Manifest.parse(gpa, &state);
}

const ManifestBudget = struct {
    used_bytes: usize = 0,
    hook_count: u32 = 0,
    exhausted: bool = false,
    deadline_ns: i128 = 0,

    fn allocate(context: ?*anyopaque, pointer: ?*anyopaque, old_size: usize, new_size: usize) callconv(.c) ?*anyopaque {
        const self: *ManifestBudget = @ptrCast(@alignCast(context.?));
        const accounted_old_size = if (pointer == null) 0 else old_size;
        if (new_size == 0) {
            std.c.free(pointer);
            self.used_bytes -= accounted_old_size;
            return null;
        }
        const retained = self.used_bytes - accounted_old_size;
        if (new_size > 2 * 1024 * 1024 - retained) return null;
        const next = std.c.realloc(pointer, new_size) orelse return null;
        self.used_bytes = retained + new_size;
        return next;
    }

    fn hook(handle: ?*c.lua_State, debug: [*c]c.lua_Debug) callconv(.c) void {
        _ = debug;
        const state = handle.?;
        const self = extraspace_slot.getManifestBudget(state, ManifestBudget).?;
        self.hook_count += 1;
        if (self.hook_count >= 1000 or platform.monotonicNowNs() >= self.deadline_ns) {
            self.exhausted = true;
            _ = c.luaL_error(state, "manifest instruction limit exceeded");
        }
    }
};

/// Parsed plugin manifest.
pub const Manifest = struct {
    /// Plugin name (unique identifier, e.g. "syntax_highlighter")
    name: []const u8,
    /// Semantic version string (e.g. "1.2.0")
    version: []const u8,
    /// Author name or handle
    author: []const u8 = "",
    /// License identifier (e.g. "MIT", "Apache-2.0")
    license: []const u8 = "",
    /// Human-readable description
    description: []const u8 = "",
    /// Plugin dependencies (e.g. "lpeg >= 1.0")
    dependencies: []const []const u8 = &.{},
    /// Whether this is an embedded plugin (shipped with Zay)
    is_embedded: bool = false,
    /// Permissions requested by the plugin
    permissions: sandbox.Permissions = .{},

    const Self = @This();

    /// Parse a manifest from a Lua file loaded in the given state.
    /// The manifest table must be on top of the stack.
    /// Caller owns the returned strings (allocated with `allocator`).
    pub fn parse(allocator: std.mem.Allocator, L: *State) !Manifest {
        if (!L.isTable(-1)) return error.InvalidManifest;

        const raw_name = bridge.getTableString(L, -1, "name") orelse return error.MissingPluginName;
        if (!isValidPluginName(raw_name)) return error.InvalidManifest;
        const name = try allocator.dupe(u8, raw_name);
        errdefer allocator.free(name);

        const raw_version = bridge.getTableString(L, -1, "version") orelse return error.MissingPluginVersion;
        const version = try allocator.dupe(u8, raw_version);
        errdefer allocator.free(version);

        const author = if (bridge.getTableString(L, -1, "author")) |s| try allocator.dupe(u8, s) else "";
        errdefer if (author.len > 0) allocator.free(author);

        const license = if (bridge.getTableString(L, -1, "license")) |s| try allocator.dupe(u8, s) else "";
        errdefer if (license.len > 0) allocator.free(license);

        const description = if (bridge.getTableString(L, -1, "description")) |s| try allocator.dupe(u8, s) else "";
        errdefer if (description.len > 0) allocator.free(description);

        // Parse permissions sub-table
        const permissions = parsePermissions(L) catch sandbox.Permissions{};

        return Manifest{
            .name = name,
            .version = version,
            .author = author,
            .license = license,
            .description = description,
            .dependencies = &.{},
            .is_embedded = false,
            .permissions = permissions,
        };
    }

    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        if (self.author.len > 0) allocator.free(self.author);
        if (self.license.len > 0) allocator.free(self.license);
        if (self.description.len > 0) allocator.free(self.description);
    }
};

/// Parse the permissions sub-table from the manifest table on the stack.
/// The manifest table must be at the top of the stack.
fn parsePermissions(L: *State) !sandbox.Permissions {
    const t = c.lua_getfield(L.handle, -1, "permissions");
    defer L.pop(1);

    if (t != c.LUA_TTABLE) return sandbox.Permissions{};

    validatePermissionKeys(L);

    var perms = sandbox.Permissions{};

    if (bridge.getTableBoolean(L, -1, "file_access")) |v| perms.file_access = v;
    if (bridge.getTableBoolean(L, -1, "network_access")) |v| perms.network_access = v;
    if (bridge.getTableBoolean(L, -1, "require_others")) |v| perms.require_others = v;
    if (bridge.getTableBoolean(L, -1, "allow_os_execute")) |v| perms.allow_os_execute = v;
    if (bridge.getTableBoolean(L, -1, "allow_os_remove")) |v| perms.allow_os_remove = v;
    if (bridge.getTableBoolean(L, -1, "allow_env")) |v| perms.allow_env = v;

    // Clamp resource limits to host ceilings and treat <= 0 as the host ceiling
    // so a manifest cannot disable VM instruction/memory/timeout caps (#540).
    if (bridge.getTableInteger(L, -1, "instruction_limit")) |v| {
        perms.instruction_limit = if (v <= 0) 100_000_000 else @intCast(@min(v, 100_000_000));
    }
    if (bridge.getTableInteger(L, -1, "memory_limit_mb")) |v| {
        perms.memory_limit_mb = if (v <= 0) 512 else @intCast(@min(v, 512));
    }
    if (bridge.getTableInteger(L, -1, "timeout_ms")) |v| {
        perms.timeout_ms = if (v <= 0) 600_000 else @intCast(@min(v, 600_000));
    }

    return perms;
}

pub fn isValidPluginName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".")) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') continue;
        return false;
    }
    return true;
}

/// Whether `key` is a recognized permission key. Pure — testable without a
/// Lua state or log capture.
fn isRecognizedPermissionKey(key: []const u8) bool {
    const recognized = [_][]const u8{
        "file_access",
        "network_access",
        "require_others",
        "allow_os_execute",
        "allow_os_remove",
        "allow_env",
        "instruction_limit",
        "memory_limit_mb",
        "timeout_ms",
    };
    for (recognized) |r| {
        if (std.mem.eql(u8, key, r)) return true;
    }
    return false;
}

/// Warn on any key in the permissions table that isn't a recognized
/// permission. Catches typos like `reqiure_others`, which today are silently
/// swallowed. Pure iteration over the table — no stack mutation.
fn validatePermissionKeys(L: *State) void {
    // Push a nil key to start the iteration (lua_next).
    c.lua_pushnil(L.handle);
    while (c.lua_next(L.handle, -2) != 0) {
        // Key is at -2, value at -1.
        if (c.lua_type(L.handle, -2) == c.LUA_TSTRING) {
            var key_len: usize = 0;
            const key = std.mem.span(c.lua_tolstring(L.handle, -2, &key_len));
            if (!isRecognizedPermissionKey(key)) {
                log.warn("manifest.permissions.unknown_key key={s}", .{key});
            }
        }
        // Pop the value, keep the key for the next lua_next.
        c.lua_pop(L.handle, 1);
    }
}

test "manifest: parse valid table" {
    const testing = std.testing;
    var L = try State.init();
    defer L.deinit();

    try testing.expect(L.doString(
        \\return { name = "test_plugin", version = "1.0.0", author = "dev" }
    ));

    var manifest = try Manifest.parse(testing.allocator, &L);
    defer manifest.deinit(testing.allocator);

    try testing.expectEqualStrings("test_plugin", manifest.name);
    try testing.expectEqualStrings("1.0.0", manifest.version);
    try testing.expectEqualStrings("dev", manifest.author);
}

test "manifest evaluator has no host libraries or plugin bridges" {
    var manifest = try evaluate(std.testing.allocator,
        \\return { name = "safe", version = "1", description = os or io or package or debug or zay or plugin or load or pcall or coroutine or "isolated" }
    );
    defer manifest.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("isolated", manifest.description);
    try std.testing.expectError(error.InvalidManifest, evaluate(std.testing.allocator, "os.execute('echo unsafe'); return {}"));
    try std.testing.expectError(error.InvalidManifest, evaluate(std.testing.allocator, "io.open('manifest-marker', 'w'); return {}"));
}

test "manifest evaluator bounds instructions and allocations" {
    try std.testing.expectError(error.ManifestInstructionLimit, evaluate(std.testing.allocator, "while true do end"));
    try std.testing.expectError(error.ManifestMemoryLimit, evaluate(std.testing.allocator, "local t = {}; for i = 1, 90000 do t[i] = {} end; return t"));
}

const LockedAllocator = struct {
    child: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const LoadCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
};

fn evalManifestTask(ctx: LoadCtx) anyerror!void {
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "plugins/packages/{s}/plugin.lua", .{ctx.name});
    const file = try std.Io.Dir.openFile(.cwd(), ctx.io, path, .{});
    defer file.close(ctx.io);
    var reader = file.reader(ctx.io, &.{});
    const bytes = try reader.interface.allocRemaining(ctx.allocator, .limited(max_manifest_bytes));
    defer ctx.allocator.free(bytes);
    var manifest = try evaluate(ctx.allocator, bytes);
    defer manifest.deinit(ctx.allocator);
    try std.testing.expectEqualStrings(ctx.name, manifest.name);
}

test "manifest evaluator accepts every shipped manifest" {
    const packages = [_][]const u8{
        "hello-world",
        "todo",
        "file-tools",
        "search-tools",
        "file-watcher",
        "git-tools",
        "path-tools",
        "modular-demo",
        "sitting-duck",
    };
    var locked_alloc: LockedAllocator = .{ .child = std.testing.allocator, .io = std.testing.io };
    const gpa = locked_alloc.allocator();

    var futures: [packages.len]std.Io.Future(anyerror!void) = undefined;
    var ctxs: [packages.len]LoadCtx = undefined;

    for (packages, 0..) |name, i| {
        ctxs[i] = .{ .allocator = gpa, .io = std.testing.io, .name = name };
        futures[i] = try std.testing.io.concurrent(evalManifestTask, .{ctxs[i]});
    }

    for (&futures) |*f| {
        try f.await(std.testing.io);
    }
}

test "manifest: missing name returns error" {
    var L = try State.init();
    defer L.deinit();

    try std.testing.expect(L.doString("return { version = '1.0.0' }"));
    try std.testing.expectError(error.MissingPluginName, Manifest.parse(std.testing.allocator, &L));
}

test "manifest: missing version returns error" {
    var L = try State.init();
    defer L.deinit();

    try std.testing.expect(L.doString("return { name = 'test' }"));
    try std.testing.expectError(error.MissingPluginVersion, Manifest.parse(std.testing.allocator, &L));
}

test "manifest: parse permissions" {
    const testing = std.testing;
    var L = try State.init();
    defer L.deinit();

    try testing.expect(L.doString(
        \\return {
        \\  name = "test_plugin",
        \\  version = "1.0.0",
        \\  permissions = {
        \\    file_access = true,
        \\    network_access = true,
        \\    allow_os_execute = true,
        \\    allow_env = true,
        \\    instruction_limit = 50000,
        \\    memory_limit_mb = 32,
        \\  }
        \\}
    ));

    var manifest = try Manifest.parse(testing.allocator, &L);
    defer manifest.deinit(testing.allocator);

    try testing.expect(manifest.permissions.file_access);
    try testing.expect(manifest.permissions.network_access);
    try testing.expect(manifest.permissions.allow_os_execute);
    try testing.expect(manifest.permissions.allow_env);
    try testing.expectEqual(@as(u32, 50000), manifest.permissions.instruction_limit);
    try testing.expectEqual(@as(u32, 32), manifest.permissions.memory_limit_mb);
}

test "manifest: default permissions when not specified" {
    const testing = std.testing;
    var L = try State.init();
    defer L.deinit();

    try testing.expect(L.doString(
        \\return { name = "test", version = "1.0.0" }
    ));

    var manifest = try Manifest.parse(testing.allocator, &L);
    defer manifest.deinit(testing.allocator);

    try testing.expect(!manifest.permissions.file_access);
    try testing.expect(!manifest.permissions.network_access);
    try testing.expect(!manifest.permissions.allow_env);
    try testing.expect(manifest.permissions.require_others);
}

test "manifest: isRecognizedPermissionKey accepts all valid keys (T3)" {
    const testing = std.testing;
    for ([_][]const u8{
        "file_access",
        "network_access",
        "require_others",
        "allow_os_execute",
        "allow_os_remove",
        "allow_env",
        "instruction_limit",
        "memory_limit_mb",
        "timeout_ms",
    }) |key| {
        try testing.expect(isRecognizedPermissionKey(key));
    }
}

test "manifest: isRecognizedPermissionKey rejects a typo (T3)" {
    const testing = std.testing;
    // A typo'd key must be flagged so it isn't silently swallowed.
    try testing.expect(!isRecognizedPermissionKey("reqiure_others"));
    try testing.expect(!isRecognizedPermissionKey("file_acces"));
    try testing.expect(!isRecognizedPermissionKey(""));
}

test "manifest: isValidPluginName rejects empty, dot, traversal, and path separators" {
    const testing = std.testing;
    try testing.expect(isValidPluginName("sitting-duck"));
    try testing.expect(isValidPluginName("my_plugin.v2"));
    try testing.expect(!isValidPluginName(""));
    try testing.expect(!isValidPluginName("."));
    try testing.expect(!isValidPluginName(".."));
    try testing.expect(!isValidPluginName("foo..bar"));
    try testing.expect(!isValidPluginName("foo/bar"));
    try testing.expect(!isValidPluginName("foo\\bar"));
}
