//! Owner of the Lua extraspace slot — the single place that casts the raw
//! `lua_getextraspace` pointer to a typed `*?*T`.
//!
//! The slot payload is state-shaped: states built by `sandbox.zig` store a
//! `*execution.Budget` there, while manifest evaluation states store a
//! differently typed manifest budget pointer in the same bytes. Only
//! sandbox-constructed states may ever be read as `*execution.Budget`, so
//! the sandbox budget entry points check `sandbox.isSandboxedState` before
//! reading through this module; this module itself is deliberately
//! gate-free so it cannot silently reinterpret a foreign payload.
//!
//! Coroutines copy the extraspace pointer from their main thread, so the
//! slot identity and nullability conventions here must never change: a
//! null slot means "no budget installed", never an error.

const std = @import("std");
const c = @import("c");

/// Raw extraspace slot for payload type `T`. This is the only place the
/// `lua_getextraspace` result is cast; named accessors below exist so call
/// sites state which payload shape they mean instead of repeating the cast.
pub fn slotPtr(L: ?*c.lua_State, comptime T: type) *?*T {
    return @as(*?*T, @ptrCast(@alignCast(c.lua_getextraspace(L))));
}

/// Installed sandbox budget payload, or null when none is installed. The
/// caller is responsible for the `isSandboxedState` gate on states that
/// were not built by the sandbox constructors.
pub fn getBudget(L: ?*c.lua_State, comptime Budget: type) ?*Budget {
    return slotPtr(L, Budget).*;
}

/// Install (or, with null, uninstall) the sandbox budget payload.
pub fn setBudget(L: ?*c.lua_State, comptime Budget: type, budget: ?*Budget) void {
    slotPtr(L, Budget).* = budget;
}

/// Uninstall the sandbox budget payload, returning the slot to null.
pub fn clearBudget(L: ?*c.lua_State, comptime Budget: type) void {
    slotPtr(L, Budget).* = null;
}

/// Installed manifest budget payload, or null when none is installed.
pub fn getManifestBudget(L: ?*c.lua_State, comptime ManifestBudget: type) ?*ManifestBudget {
    return slotPtr(L, ManifestBudget).*;
}

/// Install (or, with null, uninstall) the manifest budget payload.
pub fn setManifestBudget(L: ?*c.lua_State, comptime ManifestBudget: type, budget: ?*ManifestBudget) void {
    slotPtr(L, ManifestBudget).* = budget;
}

/// Uninstall the manifest budget payload, returning the slot to null.
pub fn clearManifestBudget(L: ?*c.lua_State, comptime ManifestBudget: type) void {
    slotPtr(L, ManifestBudget).* = null;
}

test "extraspace_slot: budget payload round-trips set/get/clear on a real state" {
    const execution = @import("execution.zig");
    const L = c.luaL_newstate() orelse return error.OutOfMemory;
    defer c.lua_close(L);

    // A fresh state does not initialize the slot, so install null first
    // before asserting the absent-budget convention holds.
    clearBudget(L, execution.Budget);
    try std.testing.expect(getBudget(L, execution.Budget) == null);

    var budget: execution.Budget = .{
        .instruction_limit = 100,
        .instruction_count = 0,
        .memory_limit = 1024 * 1024,
        .timeout_ms = 1000,
    };
    setBudget(L, execution.Budget, &budget);
    try std.testing.expectEqual(&budget, getBudget(L, execution.Budget));
    // The raw slot must alias exactly what the named accessor wrote, since
    // coroutines and hooks share the copied extraspace pointer.
    try std.testing.expectEqual(&budget, slotPtr(L, execution.Budget).*);

    clearBudget(L, execution.Budget);
    try std.testing.expect(getBudget(L, execution.Budget) == null);
}

test "extraspace_slot: manifest payload round-trips set/get/clear on a real state" {
    // Local shaped copy: the real manifest budget type is private to
    // manifest.zig, and the accessors are generic over the payload type.
    const ManifestBudget = struct {
        used_bytes: usize = 0,
        hook_count: u32 = 0,
        exhausted: bool = false,
        deadline_ns: i128 = 0,
    };
    const L = c.luaL_newstate() orelse return error.OutOfMemory;
    defer c.lua_close(L);

    clearManifestBudget(L, ManifestBudget);
    try std.testing.expect(getManifestBudget(L, ManifestBudget) == null);

    var budget = ManifestBudget{};
    setManifestBudget(L, ManifestBudget, &budget);
    try std.testing.expectEqual(&budget, getManifestBudget(L, ManifestBudget));

    clearManifestBudget(L, ManifestBudget);
    try std.testing.expect(getManifestBudget(L, ManifestBudget) == null);
}
