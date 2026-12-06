//! Restricted Lua environment builder.
//!
//! Creates a sandboxed Lua state by replacing the global table (_G) with a
//! controlled environment containing only safe functions and libraries.
//! Resource limits (instruction count, memory) are enforced via a Lua hook.

const std = @import("std");
const c = @import("c");
const State = @import("state.zig").State;
const plugin_api = @import("plugin_api.zig");
const platform = @import("platform");
const execution = @import("execution.zig");

/// Permissions granted to a plugin.
pub const Permissions = struct {
    /// Advisory: the `zay.*` bridge is always sandboxed and `io.*`/`socket.*`
    /// are never exposed, so this field gates nothing today. Kept for forward
    /// compatibility; do not rely on it to grant or deny access.
    file_access: bool = false,
    /// Advisory: `socket.*` is never exposed, so this gates nothing today.
    network_access: bool = false,
    /// Advisory: the `package` library is never exposed, so this gates nothing
    /// today. Kept for forward compatibility.
    require_others: bool = true,
    /// Full access to all Lua standard libraries (embedded plugins only)
    full_access: bool = false,
    /// Allow os.execute
    allow_os_execute: bool = false,
    /// Allow os.remove/os.rename
    allow_os_remove: bool = false,
    /// ENFORCED: gates `zay.get_env` (#448). Without it the bridge serves
    /// only a fixed allowlist of harmless variables (PATH, HOME, LANG, ...);
    /// with it, any variable is readable. The flag is copied into the Lua
    /// registry at state creation so the bridge consults its own state.
    allow_env: bool = false,
    /// Maximum Lua instructions before abort (0 = unlimited). This is a
    /// **per-dispatch** budget — reset before each tool call / event callback
    /// by `resetInstructionBudget`, so a busy plugin can't exhaust it for the
    /// rest of the session.
    instruction_limit: u32 = 100_000,
    /// Maximum memory in MB (0 = unlimited)
    memory_limit_mb: u32 = 16,
    /// Timeout in ms (approximate, based on instruction count — the hook
    /// checks the deadline every 1000 instructions, so a short timeout may
    /// overshoot by up to ~1000 instructions of work).
    timeout_ms: u32 = 5000,
};

/// Data stored in lua_getextraspace for the instruction hook.
const HookData = execution.Budget;

/// Registry key under which the per-state budget userdata is stored. It
/// doubles as the boundary marker for `isSandboxedState`: only states built
/// by this module's constructors carry it, so differently-shaped extraspace
/// payloads (a manifest evaluation state stores a differently typed budget
/// pointer there) can never be mistaken for one of ours.
pub const execution_budget_registry_key = "zay_execution_budget";

/// Monotonic clock reading in nanoseconds, used for the per-dispatch timeout.
/// The instruction hook has no `Io` handle, so it reads the OS clock directly.
/// Falls back to 0 (no timeout) if the clock is unavailable.
fn monotonicNowNs() i128 {
    return platform.monotonicNowNs();
}

/// Instruction count hook function.
/// Fires every 1000 instructions and checks resource limits.
fn instructionHook(L: ?*c.lua_State, ar: [*c]c.lua_Debug) callconv(.c) void {
    _ = ar;
    const L_ptr = L orelse return;
    const slot = @as(*?*HookData, @ptrCast(@alignCast(c.lua_getextraspace(L_ptr))));
    const data = slot.* orelse return;
    execution.check(L_ptr);
    if (data.stop_reason == .none) {
        data.instruction_count +|= 1;
        if (data.instruction_count >= data.instruction_limit) data.stop_reason = .instruction_limit;
        execution.checkMemoryLimit(L_ptr);
    }
    execution.raiseIfStopped(L_ptr);
}

/// Whether `L` was created by this module's constructors and therefore owns
/// a `*Budget` in its extraspace plus the registry marker key. Manifest
/// evaluation states and raw states store differently typed (or absent)
/// payloads in the same slot; the budget API below must treat them as no-ops
/// instead of reinterpreting their bytes. The registry probe can raise on
/// stack-growth OOM (a longjmp), but every caller already sits inside a
/// protected dispatch or teardown frame, so the error unwinds safely.
pub fn isSandboxedState(L: *c.lua_State) bool {
    _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, execution_budget_registry_key);
    const sandboxed = !c.lua_isnil(L, -1);
    c.lua_pop(L, 1);
    return sandboxed;
}

/// Reset the per-dispatch instruction budget and timeout deadline on `L`.
/// The instruction count is a per-session accumulator that nothing else
/// resets; without this, a busy plugin eventually fails every call with
/// "instruction limit exceeded" for the rest of the session. Resetting here
/// makes the limit mean "per tool call / per event", which matches intuition.
/// No-op for a Lua state not created by this sandbox builder.
pub fn resetInstructionBudget(L: *c.lua_State) void {
    if (!isSandboxedState(L)) return;
    const slot = @as(*?*HookData, @ptrCast(@alignCast(c.lua_getextraspace(L))));
    const data = slot.* orelse return;
    data.instruction_count = 0;
    data.stop_reason = .none;
    data.deadline_ns = @intCast(if (data.timeout_ms > 0)
        monotonicNowNs() + @as(i128, data.timeout_ms) * std.time.ns_per_ms
    else
        0);
}

/// Change the wall-clock budget that later `resetInstructionBudget` calls
/// arm. Plugin init shares the manifest timeout with dispatches (a huge
/// instruction limit makes the wall clock the only init bound), so callers
/// that need a tight *dispatch* deadline must tighten it only after init
/// succeeded and release it again for coarse follow-up calls. No-op for
/// states not created by this module's constructors, like
/// `resetInstructionBudget`.
pub fn setWallClockTimeoutMs(L: *c.lua_State, timeout_ms: u32) void {
    if (!isSandboxedState(L)) return;
    const slot = @as(*?*HookData, @ptrCast(@alignCast(c.lua_getextraspace(L))));
    const data = slot.* orelse return;
    data.timeout_ms = timeout_ms;
}

/// Create a new sandboxed Lua state with restricted permissions.
/// `io` is optional — when provided, plugin API functions (read_file, etc.)
/// are registered in the `zay` table. When undefined, only the sandboxed
/// environment is created (for test runners that don't have a real Io).
/// Caller owns the returned State and must call `deinit`.
pub fn createSandboxedState(permissions: Permissions) !State {
    return createSandboxedStateWithIo(permissions, null);
}

/// Create a sandboxed state with a specific Io instance (for plugin API).
/// Returns `error.LuaInitFailed` if the Lua runtime cannot allocate the state.
pub fn createSandboxedStateWithIo(permissions: Permissions, io: ?std.Io) error{ LuaInitFailed, OutOfMemory }!State {
    const L = c.luaL_newstate() orelse return error.LuaInitFailed;
    // Bare close is correct here: no user code has run, so no finalizer can
    // be pending and the 1000 ms cap would have nothing to bound.
    errdefer c.lua_close(L);

    // Initialize extraspace to null (no hook data yet)
    @as(*?*HookData, @ptrCast(@alignCast(c.lua_getextraspace(L)))).* = null;

    // Open all standard libraries
    c.luaL_openlibs(L);

    // Register plugin API functions when Io is provided
    if (io != null) {
        const io_storage = @as(*std.Io, @ptrCast(@alignCast(c.lua_newuserdata(L, @sizeOf(std.Io)))));
        io_storage.* = io.?;
        c.lua_setfield(L, c.LUA_REGISTRYINDEX, "zay_io");
        registerPluginApi(L, permissions);
        // Copy the enforced get_env gate into the state's own registry
        // (#448): full-access states are trusted host builds and serve
        // anything; plugin states get exactly what the manifest granted.
        c.lua_pushboolean(L, @intFromBool(permissions.allow_env or permissions.full_access));
        c.lua_setfield(L, c.LUA_REGISTRYINDEX, allow_env_registry_key);
    }

    // The `plugin` table needs no Io and must exist in full-access states
    // too (embedded plugins, the Lua test runner), which skip the restricted
    // environment below — hence unconditional registration.
    registerPluginTable(L);

    if (!permissions.full_access) {
        createRestrictedEnvironment(L, permissions);
    }
    try setupInstructionHook(L, permissions);
    execution.budget(L).?.io = io;
    execution.installProtectedCallGuards(L);
    if (permissions.full_access) {
        _ = c.lua_getglobal(L, "os");
        execution.pushGuardedFunction(L, boundedOsExecute);
        c.lua_setfield(L, -2, "execute");
        c.lua_pop(L, 1);
    }

    return State{ .handle = L };
}

/// Registry key under which `PluginManager.loadOne` stores a plugin's
/// pre-encoded JSON settings string. `lua_pushlstring` copies the bytes into
/// the Lua GC, so the manager keeps no ownership of the stored value; the
/// string is re-parsed per `plugin.get_config()` call, yielding a fresh table
/// whose mutation cannot corrupt the stored settings.
pub const settings_registry_key = "zay_plugin_settings";

/// Registry key under which the enforced `allow_env` permission flag is
/// copied at state creation. `zay.get_env` consults this flag from the
/// state's own registry (the settings_registry_key pattern) instead of any
/// host-global, so the gate travels with the state.
pub const allow_env_registry_key = "zay_allow_env";

/// Register the `plugin` global table (`plugin.get_config`). Like `zay`, it is
/// set on the real _G AND copied into the restricted environment — full-access
/// states never swap _G, so a copy-only registration would hide the table from
/// embedded plugins and the Lua test runner.
fn registerPluginTable(L: *c.lua_State) void {
    c.lua_newtable(L);
    execution.pushGuardedFunction(L, plugin_api.pluginGetConfig);
    _ = c.lua_setfield(L, -2, "get_config");
    c.lua_setglobal(L, "plugin");
}

/// Register Zay plugin API functions into the `zay` global table.
/// These are safe C functions that plugins can call instead of blocked
/// libraries like `io.*`.
fn registerPluginApi(L: *c.lua_State, permissions: Permissions) void {
    // Initialize module cache in registry
    c.lua_newtable(L);
    c.lua_setfield(L, c.LUA_REGISTRYINDEX, "zay_loaded_modules");

    // Create the zay table
    c.lua_newtable(L);

    // Register each function
    const funcs = [_]struct { name: [:0]const u8, func: c.lua_CFunction }{
        .{ .name = "require", .func = plugin_api.requireModule },
        .{ .name = "read_file", .func = plugin_api.readFile },
        .{ .name = "write_file", .func = plugin_api.writeFile },
        .{ .name = "edit_file", .func = plugin_api.editFile },
        .{ .name = "search_files", .func = plugin_api.searchFiles },
        .{ .name = "find_files", .func = plugin_api.findFiles },
        .{ .name = "list_dir", .func = plugin_api.listDir },
        .{ .name = "file_info", .func = plugin_api.fileInfo },
        .{ .name = "mkdir", .func = plugin_api.mkdir },
        .{ .name = "copy_path", .func = plugin_api.copyPath },
        .{ .name = "get_env", .func = plugin_api.getEnv },
        .{ .name = "get_cwd", .func = plugin_api.getCwd },
        .{ .name = "get_project_root", .func = plugin_api.getProjectRoot },
        .{ .name = "register_tool", .func = plugin_api.registerTool },
        .{ .name = "on", .func = plugin_api.onEvent },
        .{ .name = "json_decode", .func = plugin_api.jsonDecode },
        .{ .name = "json_encode", .func = plugin_api.jsonEncode },
        .{ .name = "shell_quote", .func = plugin_api.shellQuote },
        .{ .name = "git_status", .func = plugin_api.gitStatus },
        .{ .name = "git_diff", .func = plugin_api.gitDiff },
        .{ .name = "git_log", .func = plugin_api.gitLog },
        .{ .name = "git_branch", .func = plugin_api.gitBranch },
        .{ .name = "think", .func = plugin_api.think },
    };

    for (funcs) |f| {
        execution.pushGuardedFunction(L, f.func);
        c.lua_setfield(L, -2, f.name.ptr);
    }

    if (permissions.allow_os_remove or permissions.full_access) {
        execution.pushGuardedFunction(L, plugin_api.movePath);
        c.lua_setfield(L, -2, "move_path");
        execution.pushGuardedFunction(L, plugin_api.deletePath);
        c.lua_setfield(L, -2, "delete_path");
    }

    if (permissions.allow_os_execute or permissions.full_access) {
        execution.pushGuardedFunction(L, plugin_api.runBash);
        c.lua_setfield(L, -2, "run_bash");
        execution.pushGuardedFunction(L, plugin_api.runShell);
        c.lua_setfield(L, -2, "run_shell");
        // The mutating git bridges change the index/history and run repo hooks,
        // so they require the same permission as shell execution (#771).
        execution.pushGuardedFunction(L, plugin_api.gitAdd);
        c.lua_setfield(L, -2, "git_add");
        execution.pushGuardedFunction(L, plugin_api.gitCommit);
        c.lua_setfield(L, -2, "git_commit");
    }

    // Set zay as a global
    c.lua_setglobal(L, "zay");
}

/// Create a restricted global environment by replacing _G with a new table
/// containing only safe functions and libraries.
fn createRestrictedEnvironment(L: *c.lua_State, permissions: Permissions) void {
    // Create a new environment table
    c.lua_newtable(L);
    const env_index = c.lua_gettop(L);

    // Copy safe basic functions from the real _G
    copyGlobal(L, env_index, "assert");
    copyGlobal(L, env_index, "error");
    copyGlobal(L, env_index, "getmetatable");
    copyGlobal(L, env_index, "ipairs");
    copyGlobal(L, env_index, "next");
    copyGlobal(L, env_index, "pairs");
    copyGlobal(L, env_index, "pcall");
    copyGlobal(L, env_index, "rawequal");
    copyGlobal(L, env_index, "rawlen");
    copyGlobal(L, env_index, "select");
    copyGlobal(L, env_index, "setmetatable");
    copyGlobal(L, env_index, "tonumber");
    copyGlobal(L, env_index, "tostring");
    copyGlobal(L, env_index, "type");
    copyGlobal(L, env_index, "xpcall");
    copyGlobal(L, env_index, "_VERSION");

    // Copy safe library tables
    copyGlobal(L, env_index, "string");
    copyGlobal(L, env_index, "table");
    copyGlobal(L, env_index, "math");
    copyGlobal(L, env_index, "coroutine");
    copyGlobal(L, env_index, "utf8");

    // Copy the Zay plugin API table so plugins can call zay.register_tool, etc.
    copyGlobal(L, env_index, "zay");
    // And the plugin table (plugin.get_config) beside it.
    copyGlobal(L, env_index, "plugin");

    // Safe os subset
    c.lua_newtable(L);
    const os_index = c.lua_gettop(L);
    _ = c.lua_getglobal(L, "os");
    if (!c.lua_isnil(L, -1)) {
        copyOsFunction(L, os_index, "clock");
        copyOsFunction(L, os_index, "date");
        copyOsFunction(L, os_index, "time");
        copyOsFunction(L, os_index, "difftime");
        if (permissions.allow_os_execute) {
            execution.pushGuardedFunction(L, boundedOsExecute);
            c.lua_setfield(L, os_index, "execute");
        }
        if (permissions.allow_os_remove) {
            execution.pushGuardedFunction(L, plugin_api.deletePath);
            c.lua_setfield(L, os_index, "remove");
            execution.pushGuardedFunction(L, plugin_api.movePath);
            c.lua_setfield(L, os_index, "rename");
        }
    }
    c.lua_pop(L, 1); // pop real os
    c.lua_setfield(L, env_index, "os");

    // Set _G in the environment to point to itself
    c.lua_pushvalue(L, env_index);
    c.lua_setfield(L, env_index, "_G");

    // Replace _G in the registry with the restricted environment
    c.lua_pushvalue(L, env_index);
    c.lua_rawseti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);

    // Pop the environment table
    c.lua_pop(L, 1);
}

/// os.execute remains a convenience API, but uses the bounded, cancelable
/// native shell bridge rather than libc system() while owning the Lua gate.
fn boundedOsExecute(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    if (c.lua_isnoneornil(state, 1)) {
        c.lua_pushboolean(state, 1);
        return 1;
    }
    if (execution.budget(state).?.io == null) {
        c.lua_pushnil(state);
        _ = c.lua_pushstring(state, "os.execute requires plugin I/O");
        return 2;
    }
    const count = plugin_api.runShell(state);
    if (count != 1 or !c.lua_istable(state, -1)) return count;
    _ = c.lua_getfield(state, -1, "signal");
    if (!c.lua_isnil(state, -1)) {
        const sig = c.lua_tointegerx(state, -1, null);
        c.lua_pushnil(state);
        _ = c.lua_pushstring(state, "signal");
        c.lua_pushinteger(state, sig);
        return 3;
    }
    c.lua_pop(state, 1);
    _ = c.lua_getfield(state, -1, "code");
    const code = c.lua_tointegerx(state, -1, null);
    if (code == 0) c.lua_pushboolean(state, 1) else c.lua_pushnil(state);
    _ = c.lua_pushstring(state, "exit");
    c.lua_pushinteger(state, code);
    return 3;
}

/// Copy a global function/table from the real _G into the environment.
fn copyGlobal(L: *c.lua_State, env_index: c_int, name: [:0]const u8) void {
    _ = c.lua_getglobal(L, name.ptr);
    if (!c.lua_isnil(L, -1)) {
        _ = c.lua_setfield(L, env_index, name.ptr);
    } else {
        c.lua_pop(L, 1);
    }
}

/// Copy a single function from the os table into the sandbox os table.
fn copyOsFunction(L: *c.lua_State, os_index: c_int, name: [:0]const u8) void {
    _ = c.lua_getfield(L, -1, name.ptr);
    _ = c.lua_setfield(L, os_index, name.ptr);
}

/// Set up the instruction count hook for resource limits.
fn setupInstructionHook(L: *c.lua_State, permissions: Permissions) std.mem.Allocator.Error!void {
    // Coroutines copy the extraspace pointer. Keep the budget VM-owned and
    // strongly referenced until lua_close finishes every Lua finalizer.
    const data = @as(*HookData, @ptrCast(@alignCast(c.lua_newuserdata(L, @sizeOf(HookData)))));
    c.lua_setfield(L, c.LUA_REGISTRYINDEX, execution_budget_registry_key);
    data.* = HookData{
        .instruction_limit = if (permissions.instruction_limit > 0) permissions.instruction_limit else std.math.maxInt(u32),
        .instruction_count = 0,
        .memory_limit = if (permissions.memory_limit_mb > 0) @as(usize, @intCast(permissions.memory_limit_mb)) * 1024 * 1024 else std.math.maxInt(usize),
        .timeout_ms = permissions.timeout_ms,
    };
    @as(*?*HookData, @ptrCast(@alignCast(c.lua_getextraspace(L)))).* = data;
    c.lua_sethook(L, instructionHook, c.LUA_MASKCOUNT, 1000);
    resetInstructionBudget(L);
}

/// Cap the remaining execution deadline for the finalization phase so GC
/// finalizers cannot run away during lua_close. VM-owned userdata and hooks
/// stay alive through lua_close, including main-thread finalizers. No-op for
/// states not created by this module's constructors, like the other budget
/// entry points.
pub fn capFinalizerDeadline(L: *c.lua_State) void {
    if (!isSandboxedState(L)) return;
    execution.capDeadline(L, 1000);
}

/// Tear down a state created by `createSandboxedState` or
/// `createSandboxedStateWithIo`: cap the finalizer deadline first so GC
/// finalizers cannot run away during close, then close. Production call
/// sites must never `deinit` such a state directly — the cap is what makes
/// teardown safe, and owning it here keeps that ordering in one place.
pub fn destroySandboxedState(state: *State) void {
    capFinalizerDeadline(state.handle);
    state.deinit();
}

// ── Tests ────────────────────────────────────────────────────────────

test "sandbox: basic creation" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return 2 + 2"));
    try std.testing.expectEqual(@as(i64, 4), L.toInteger(-1));
    L.pop(1);
}

test "sandbox: blocks io" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return io == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks debug" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return debug == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks package" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return package == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: globals like type() still work" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type('hello')"));
    try std.testing.expectEqualStrings("string", L.toString(-1).?);
    L.pop(1);
}

test "sandbox: full access exposes all libraries" {
    var L = try createSandboxedState(.{ .full_access = true });
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type(io) == 'table'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks rawget and rawset" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return rawget == nil and rawset == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks os.exit" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return os.exit == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks os.execute by default" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return os.execute == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: allows os.execute when permitted" {
    var L = try createSandboxedState(.{ .allow_os_execute = true });
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type(os.execute) == 'function'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks dofile and loadfile" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return dofile == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    try std.testing.expect(L.doString("return loadfile == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: _G points to restricted environment" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    // _G should not have io
    try std.testing.expect(L.doString("return _G.io == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    // _G should have type()
    try std.testing.expect(L.doString("return type(_G.type) == 'function'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: instruction limit triggers error" {
    var L = try createSandboxedState(.{ .instruction_limit = 100 });
    defer destroySandboxedState(&L);

    // Infinite loop should hit the instruction limit
    try std.testing.expect(!L.doString("while true do end"));
    const err = L.getErrorMessage();
    try std.testing.expect(err != null);
    try std.testing.expect(std.mem.indexOf(u8, err.?, "instruction limit") != null);
    L.pop(1);
}

test "sandbox: memory limit triggers error" {
    var L = try createSandboxedState(.{ .memory_limit_mb = 1 });
    defer destroySandboxedState(&L);

    // Allocate a large table to exceed 1MB
    try std.testing.expect(!L.doString(
        \\local t = {}
        \\for i = 1, 200000 do
        \\  t[i] = string.rep("x", 100)
        \\end
    ));
    const err = L.getErrorMessage();
    try std.testing.expect(err != null);
    try std.testing.expect(std.mem.indexOf(u8, err.?, "memory limit") != null);
    L.pop(1);
}

// ── T1/T2: per-dispatch budget reset + timeout enforcement ───────────

test "sandbox: instruction budget resets between dispatches (T1)" {
    // Set a low limit so one busy chunk passes but two cumulative would not.
    // The hook fires every 1000 instructions, so a 30k-iteration table loop is
    // ~40 hook ticks — under a limit of 100, but two cumulative would exceed it.
    var L = try createSandboxedState(.{ .instruction_limit = 100 });
    defer destroySandboxedState(&L);

    // First dispatch consumes most of the budget but stays under it.
    // A successful doString with no return values leaves nothing on the stack.
    try std.testing.expect(L.doString("local t = {} for i = 1, 30000 do t[i] = i end"));

    // Without a reset, a second similar chunk would exceed the cumulative
    // budget. With resetInstructionBudget between dispatches, it passes.
    resetInstructionBudget(L.handle);
    try std.testing.expect(L.doString("local t = {} for i = 1, 30000 do t[i] = i end"));
}

test "sandbox: without a reset the cumulative budget is exhausted (T1 pins mechanism)" {
    var L = try createSandboxedState(.{ .instruction_limit = 100 });
    defer destroySandboxedState(&L);

    // Consume most of the budget. A table-accumulating loop can't be optimized
    // away and produces enough instructions to cross the 100-tick limit across
    // two dispatches (the hook fires every 1000 instructions).
    try std.testing.expect(L.doString("local t = {} for i = 1, 30000 do t[i] = i end"));

    // A second chunk with NO reset must hit the instruction limit.
    try std.testing.expect(!L.doString("local t = {} for i = 1, 30000 do t[i] = i end"));
    const err = L.getErrorMessage();
    try std.testing.expect(err != null);
    try std.testing.expect(std.mem.indexOf(u8, err.?, "instruction limit") != null);
    L.pop(1);
}

test "sandbox: timeout_ms is enforced (T2)" {
    // High instruction limit so the timeout (not the count) is what fires.
    var L = try createSandboxedState(.{ .instruction_limit = 1_000_000, .timeout_ms = 1 });
    defer destroySandboxedState(&L);

    // Arm the per-dispatch deadline, mirroring production (callToolHandler /
    // drainEventCallbacks call resetInstructionBudget before each dispatch).
    resetInstructionBudget(L.handle);

    // A tight infinite loop must error with "timeout", not "instruction limit".
    try std.testing.expect(!L.doString("while true do end"));
    const err = L.getErrorMessage();
    try std.testing.expect(err != null);
    try std.testing.expect(std.mem.indexOf(u8, err.?, "timeout") != null);
    L.pop(1);
}

// ── plugin table (P1: plugin.get_config) ─────────────────────────────

test "sandbox: plugin table present with get_config in the restricted env" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type(plugin) == 'table' and type(plugin.get_config) == 'function'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: plugin.get_config returns nil without a settings slot" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return plugin.get_config() == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: plugin table visible in full-access states" {
    // Full-access states skip createRestrictedEnvironment entirely; the table
    // must still be reachable (embedded plugins, the Lua test runner).
    var L = try createSandboxedState(.{ .full_access = true });
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type(plugin.get_config) == 'function'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: blocks os.remove and os.rename by default" {
    var L = try createSandboxedState(.{});
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return os.remove == nil and os.rename == nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: allows path-sanitized os.remove and os.rename when permitted" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var L = try createSandboxedStateWithIo(.{ .allow_os_remove = true }, io);
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("return type(os.remove) == 'function' and type(os.rename) == 'function'"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    const test_dir = ".zig-cache/test_sandbox_os_remove";
    std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    // Lua string literals treat `\a` / `\b` as escape sequences, so the paths
    // embedded in the scripts below must never contain a backslash — join with
    // forward slashes (legal for NT and for the path helpers) instead of
    // `std.fs.path.join`, which inserts the native separator on Windows.
    const file_a = try std.fmt.allocPrint(gpa, "{s}/a.txt", .{test_dir});
    defer gpa.free(file_a);
    const file_b = try std.fmt.allocPrint(gpa, "{s}/b.txt", .{test_dir});
    defer gpa.free(file_b);

    var f = try std.Io.Dir.cwd().createFile(io, file_a, .{});
    f.close(io);

    const rename_script_raw = try std.fmt.allocPrint(gpa, "return os.rename(\"{s}\", \"{s}\")", .{ file_a, file_b });
    defer gpa.free(rename_script_raw);
    const rename_script = try gpa.dupeZ(u8, rename_script_raw);
    defer gpa.free(rename_script);
    try std.testing.expect(L.doString(rename_script));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    const remove_script_raw = try std.fmt.allocPrint(gpa, "return os.remove(\"{s}\")", .{file_b});
    defer gpa.free(remove_script_raw);
    const remove_script = try gpa.dupeZ(u8, remove_script_raw);
    defer gpa.free(remove_script);
    try std.testing.expect(L.doString(remove_script));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: os.remove and os.rename prevent path traversal outside workspace when permitted" {
    const io = std.testing.io;
    var L = try createSandboxedStateWithIo(.{ .allow_os_remove = true }, io);
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString("local res, err = os.remove('/etc/passwd'); return res == nil and err ~= nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    try std.testing.expect(L.doString("local res, err = os.rename('/etc/passwd', '/tmp/passwd'); return res == nil and err ~= nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);

    try std.testing.expect(L.doString("local res, err = os.remove('../../../etc/passwd'); return res == nil and err ~= nil"));
    try std.testing.expect(L.toBoolean(-1));
    L.pop(1);
}

test "sandbox: destroySandboxedState bounds runaway finalizers without an explicit cap" {
    const FinalizerProbe = struct {
        callbacks: std.atomic.Value(u32) = .init(0),
        fn observe(L: ?*c.lua_State) callconv(.c) c_int {
            const probe: *@This() = @ptrCast(@alignCast(c.lua_touserdata(L.?, c.lua_upvalueindex(1)).?));
            _ = probe.callbacks.fetchAdd(1, .acq_rel);
            return 0;
        }
    };
    var probe = FinalizerProbe{};
    var L = try createSandboxedState(.{});
    c.lua_pushlightuserdata(L.handle, &probe);
    c.lua_pushcclosure(L.handle, FinalizerProbe.observe, 1);
    c.lua_setglobal(L.handle, "host_observe");
    const loaded = L.doString(
        \\held=setmetatable({}, {__gc=function()
        \\  host_observe()
        \\  while true do pcall(function() while true do end end) end
        \\end})
    );
    try std.testing.expect(loaded);

    // Teardown through the owner must land inside the 1000 ms finalizer cap
    // (same 3 s outer bound as the cap+deinit equivalent in
    // concurrency_tests.zig) and the finalizer must have run exactly once.
    const start = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
    destroySandboxedState(&L);
    try std.testing.expect(std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - start < 3 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 1), probe.callbacks.load(.acquire));
}

test "sandbox: budget API no-ops on a manifest-shaped extraspace" {
    // Manifest evaluation states store a differently typed budget pointer in
    // the same extraspace slot (manifest.zig). The budget entry points must
    // treat such states as absent, not reinterpret their bytes.
    const ManifestShapedBudget = struct {
        used_bytes: usize = 0,
        hook_count: u32 = 0,
        exhausted: bool = false,
        deadline_ns: i128 = 0,
    };
    const L = c.luaL_newstate() orelse return error.LuaInitFailed;
    defer c.lua_close(L);
    var manifest_budget = ManifestShapedBudget{};
    @as(*?*ManifestShapedBudget, @ptrCast(@alignCast(c.lua_getextraspace(L)))).* = &manifest_budget;
    const before = std.mem.toBytes(manifest_budget);

    resetInstructionBudget(L);
    setWallClockTimeoutMs(L, 1);
    capFinalizerDeadline(L);
    try std.testing.expect(!isSandboxedState(L));
    try std.testing.expectEqualSlices(u8, &before, &std.mem.toBytes(manifest_budget));

    // Positive space: the same calls on a sandboxed state do act — the guard
    // must not swallow the real path. resetInstructionBudget arms the
    // deadline; capFinalizerDeadline clamps it to now+1000 ms.
    var sandboxed = try createSandboxedState(.{});
    defer destroySandboxedState(&sandboxed);
    try std.testing.expect(isSandboxedState(sandboxed.handle));
    resetInstructionBudget(sandboxed.handle);
    const armed = execution.budget(sandboxed.handle).?.deadline_ns;
    capFinalizerDeadline(sandboxed.handle);
    const capped = execution.budget(sandboxed.handle).?.deadline_ns;
    const t0 = platform.monotonicNowNs();
    try std.testing.expect(armed != 0);
    try std.testing.expect(capped >= t0);
    try std.testing.expect(capped <= t0 + 2 * std.time.ns_per_s);
}

test "sandbox gates zay shell and destructive path bridges on manifest permissions (#630)" {
    const io = std.testing.io;
    {
        var L = try createSandboxedStateWithIo(.{}, io);
        defer destroySandboxedState(&L);
        try std.testing.expect(L.doString(
            \\assert(zay.run_bash == nil, "run_bash must be hidden without allow_os_execute")
            \\assert(zay.run_shell == nil, "run_shell must be hidden without allow_os_execute")
            \\assert(zay.git_add == nil, "git_add must be hidden without allow_os_execute")
            \\assert(zay.git_commit == nil, "git_commit must be hidden without allow_os_execute")
            \\assert(zay.delete_path == nil, "delete_path must be hidden without allow_os_remove")
            \\assert(zay.move_path == nil, "move_path must be hidden without allow_os_remove")
        ));
    }
    {
        var L = try createSandboxedStateWithIo(.{ .allow_os_execute = true, .allow_os_remove = true }, io);
        defer destroySandboxedState(&L);
        try std.testing.expect(L.doString(
            \\assert(type(zay.run_bash) == "function")
            \\assert(type(zay.run_shell) == "function")
            \\assert(type(zay.git_add) == "function")
            \\assert(type(zay.git_commit) == "function")
            \\assert(type(zay.delete_path) == "function")
            \\assert(type(zay.move_path) == "function")
        ));
    }
    // The mutating git bridges track shell permission, not the remove flag:
    // allow_os_remove alone must not expose them (#788).
    {
        var L = try createSandboxedStateWithIo(.{ .allow_os_remove = true }, io);
        defer destroySandboxedState(&L);
        try std.testing.expect(L.doString(
            \\assert(zay.git_add == nil, "git_add must track allow_os_execute")
            \\assert(zay.git_commit == nil, "git_commit must track allow_os_execute")
            \\assert(type(zay.delete_path) == "function")
        ));
    }
}

test "boundedOsExecute distinguishes signal termination from normal exit (#684)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var L = try createSandboxedStateWithIo(.{ .allow_os_execute = true }, io);
    defer destroySandboxedState(&L);

    try std.testing.expect(L.doString(
        \\local ok, kind, code = os.execute("exit 0")
        \\assert(ok == true and kind == "exit" and code == 0)
        \\local ok2, kind2, code2 = os.execute("exit 7")
        \\assert(ok2 == nil and kind2 == "exit" and code2 == 7)
        \\local ok3, kind3, sig = os.execute("kill -TERM $$")
        \\assert(ok3 == nil, "signal-terminated child must return nil")
        \\assert(kind3 == "signal", "expected 'signal', got: " .. tostring(kind3))
        \\assert(sig == 15, "expected SIGTERM (15), got: " .. tostring(sig))
    ));
}
