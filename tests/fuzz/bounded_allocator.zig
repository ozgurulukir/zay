//! Bounded allocator for fuzz targets.
//!
//! Enforces an explicit live-byte ceiling on top of a backing allocator so
//! unbounded allocation bugs surface as `error.OutOfMemory` instead of waiting
//! for the OS to kill the process.

const std = @import("std");

pub const BoundedAllocator = struct {
    backing: std.mem.Allocator,
    limit_bytes: usize,
    live_bytes: usize = 0,

    const Self = @This();

    pub fn init(backing: std.mem.Allocator, limit_bytes: usize) Self {
        return .{
            .backing = backing,
            .limit_bytes = limit_bytes,
        };
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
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
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (len > self.limit_bytes - self.live_bytes) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live_bytes += len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (delta > self.limit_bytes - self.live_bytes) return false;
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.live_bytes += delta;
            return true;
        }
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.live_bytes -= memory.len - new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (delta > self.limit_bytes - self.live_bytes) return null;
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.live_bytes += delta;
            return ptr;
        }
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.live_bytes -= memory.len - new_len;
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.live_bytes -= memory.len;
    }
};
