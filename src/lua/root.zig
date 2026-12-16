//! Lua plugin SDK module root.
//!
//! Re-exports all public types and functions for the Lua plugin system.

const std = @import("std");

pub const State = @import("state.zig").State;
pub const bridge = @import("bridge.zig");
pub const execution = @import("execution.zig");
pub const sandbox = @import("sandbox.zig");
pub const extraspace_slot = @import("extraspace_slot.zig");
pub const Manifest = @import("manifest.zig").Manifest;
pub const PluginManager = @import("manager.zig").PluginManager;
pub const PluginInstance = @import("manager.zig").PluginInstance;
pub const Event = @import("events.zig").Event;
pub const plugin_api = @import("plugin_api.zig");
pub const registry_bridge = @import("registry_bridge.zig");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(State);
    std.testing.refAllDecls(bridge);
    std.testing.refAllDecls(execution);
    std.testing.refAllDecls(sandbox);
    std.testing.refAllDecls(extraspace_slot);
    std.testing.refAllDecls(Manifest);
    std.testing.refAllDecls(PluginManager);
    std.testing.refAllDecls(PluginInstance);
    std.testing.refAllDecls(Event);
    std.testing.refAllDecls(plugin_api);
    std.testing.refAllDecls(plugin_api.search_bridge);
    std.testing.refAllDecls(plugin_api.json_bridge);
    std.testing.refAllDecls(plugin_api.fs_bridge);
    std.testing.refAllDecls(plugin_api.shell_bridge);
    std.testing.refAllDecls(@import("bridges/git.zig"));
    std.testing.refAllDecls(@import("bridges/fs_ops.zig"));
    std.testing.refAllDecls(@import("tool_snapshot.zig"));
}
