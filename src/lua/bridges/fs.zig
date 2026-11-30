//! Lua Filesystem bridge module — extracted from `plugin_api.zig`.
//!
//! Provides file I/O operations for Lua plugins: `zay.read_file`, `zay.write_file`,
//! `zay.edit_file`, `zay.mkdir`, `zay.copy_path`, `zay.move_path`, `zay.delete_path`,
//! `zay.list_dir`, `zay.file_info`.

const std = @import("std");
const c = @import("c");
const State = @import("../state.zig").State;
const bridge = @import("../bridge.zig");
const execution = @import("../execution.zig");
const shell_bridge = @import("shell.zig");
pub const fs_ops = @import("fs_ops.zig");

pub const sanitizePath = shell_bridge.sanitizePath;
pub const max_read_size = fs_ops.max_read_size;
pub const lang_map = fs_ops.lang_map;
pub const mime_map = fs_ops.mime_map;
pub const EditFileError = fs_ops.EditFileError;
pub const editFileSplice = fs_ops.editFileSplice;
pub const readFileBytes = fs_ops.readFileBytes;
pub const statFileSize = fs_ops.statFileSize;
pub const writeFileAtomic = fs_ops.writeFileAtomic;
pub const deleteFileBestEffort = fs_ops.deleteFileBestEffort;
pub const applyLineRange = fs_ops.applyLineRange;
pub const countLines = fs_ops.countLines;
pub const countNumberedLines = fs_ops.countNumberedLines;
pub const detectLanguage = fs_ops.detectLanguage;
pub const getMimeType = fs_ops.getMimeType;
pub const getExtension = fs_ops.getExtension;

fn getIo(L: *c.lua_State) std.Io {
    return bridge.getIo(L);
}

/// ── zay.read_file(path, opts?) ──────────────────────────────────────
///
/// Reads a file and returns a table with:
///   { content, size, lines, total_lines, language, mime_type, path, truncated, full_size }
///
/// `size` and `lines` describe `content`; `total_lines` counts the lines of
/// the whole read body before `start_line`/`end_line` slice it, numbered the
/// way a paged reader addresses them (a trailing newline closes its line).
/// `truncated` is set only when the read cap clipped the file — a line
/// range is a slice of what was read, not a truncation.
///
/// Optional `opts` table fields:
///   start_line (number) — first line to return (1-indexed)
///   end_line   (number) — last line to return
///   max_size   (number) — max bytes to read (default 1MB)
///
/// Returns nil + error message on failure.
pub fn readFile(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    var start_line: ?u32 = null;
    var end_line: ?u32 = null;
    var max_size: usize = max_read_size;

    if (state.getTop() >= 2 and state.isTable(2)) {
        if (bridge.getTableInteger(&state, 2, "start_line")) |v| start_line = @intCast(std.math.clamp(v, 1, std.math.maxInt(u32)));
        if (bridge.getTableInteger(&state, 2, "end_line")) |v| end_line = @intCast(std.math.clamp(v, 1, std.math.maxInt(u32)));
        // Clamp on the i64 before the usize cast so a negative max_size can't
        // panic (safe builds) or wrap to ~2^64 (ReleaseFast).
        if (bridge.getTableInteger(&state, 2, "max_size")) |v| max_size = @min(@as(usize, @intCast(@max(v, 0))), max_read_size);
    }

    const content = readFileBytes(io, clean_path, max_size) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(content);

    // Expose truncation so plugins can detect (and page around) the 1 MB cap.
    // Only the cap sets it: `full_size` is the on-disk size, so it exceeds
    // the read body exactly when the cap clipped the file, whatever slice
    // `start_line`/`end_line` then take out of that body.
    const full_size = statFileSize(io, clean_path) catch @as(u64, content.len);
    const total_lines = countNumberedLines(content);

    const final_content = if (start_line != null or end_line != null)
        applyLineRange(content, start_line, end_line)
    else
        content;

    state.newTable();
    state.pushString(clean_path);
    _ = c.lua_setfield(L_ptr, -2, "path");
    state.pushString(final_content);
    _ = c.lua_setfield(L_ptr, -2, "content");
    state.pushInteger(@as(i64, @intCast(final_content.len)));
    _ = c.lua_setfield(L_ptr, -2, "size");
    state.pushInteger(@as(i64, @intCast(countLines(final_content))));
    _ = c.lua_setfield(L_ptr, -2, "lines");
    state.pushInteger(@as(i64, total_lines));
    _ = c.lua_setfield(L_ptr, -2, "total_lines");
    state.pushBoolean(full_size > content.len);
    _ = c.lua_setfield(L_ptr, -2, "truncated");
    state.pushInteger(@as(i64, @intCast(full_size)));
    _ = c.lua_setfield(L_ptr, -2, "full_size");
    state.pushString(detectLanguage(clean_path, content));
    _ = c.lua_setfield(L_ptr, -2, "language");
    state.pushString(getMimeType(clean_path));
    _ = c.lua_setfield(L_ptr, -2, "mime_type");
    return 1;
}

/// ── zay.write_file(path, content) ──────────────────────────────────
///
/// Writes content to a file atomically. Returns true on success.
/// Returns nil + error message on failure.
pub fn writeFile(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };
    const content = bridge.pullValue(&state, []const u8, 2) orelse {
        state.pushNil();
        state.pushString("content argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    writeFileAtomic(io, clean_path, content) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };

    state.pushBoolean(true);
    return 1;
}

/// ── zay.edit_file(path, old_string, new_string) ─────────────────────
///
/// Replaces first occurrence of old_string with new_string in a file.
/// Returns true on success, or nil + error on failure.
pub fn editFile(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };
    const old_string = bridge.pullValue(&state, []const u8, 2) orelse {
        state.pushNil();
        state.pushString("old_string argument is required");
        return 2;
    };
    const new_string = bridge.pullValue(&state, []const u8, 3) orelse {
        state.pushNil();
        state.pushString("new_string argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    editFileSplice(io, clean_path, old_string, new_string) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };

    state.pushBoolean(true);
    return 1;
}

/// Cancellation checkpoint interval for `listDir`'s entry loop (#448): the
/// per-dispatch budget is consulted every N entries so a huge directory
/// cannot pin a plugin dispatch.
const list_dir_cancellation_interval: u32 = 64;

/// ── zay.list_dir(path) ─────────────────────────────────────────────
///
/// Lists directory contents. Returns a table with:
///   { path, files: [{name}], directories: [{name}], total_items }
pub fn listDir(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    var dir = std.Io.Dir.openDirAbsolute(io, clean_path, .{ .iterate = true }) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer dir.close(io);

    state.newTable();
    state.pushString(clean_path);
    _ = c.lua_setfield(L_ptr, -2, "path");

    state.newTable();
    const files_table = c.lua_gettop(L_ptr);
    state.newTable();
    const dirs_table = c.lua_gettop(L_ptr);
    var file_count: u32 = 0;
    var dir_count: u32 = 0;

    var iter = dir.iterate();
    var entry_index: u32 = 0;
    while (true) {
        // Cooperative-stop checkpoint every N entries (#448): on a stopped
        // budget the partial listing is abandoned for the error return; the
        // execution hook re-raises once Lua resumes.
        if (entry_index % list_dir_cancellation_interval == 0) {
            execution.check(L_ptr);
            if (execution.stopped(L_ptr)) {
                state.pushNil();
                state.pushString("PluginExecutionStopped");
                return 2;
            }
        }

        // Surface iteration failures (#449): a partial listing must never be
        // presented as a complete one, so an error here matches the
        // open-failure shape (nil + error message).
        const maybe_entry = iter.next(io) catch |err| {
            state.pushNil();
            state.pushString(@errorName(err));
            return 2;
        };
        const entry = maybe_entry orelse break;

        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        switch (entry.kind) {
            .file => {
                file_count += 1;
                state.pushString(entry.name);
                _ = c.lua_rawseti(L_ptr, files_table, @as(c_int, @intCast(file_count)));
            },
            .directory => {
                dir_count += 1;
                state.pushString(entry.name);
                _ = c.lua_rawseti(L_ptr, dirs_table, @as(c_int, @intCast(dir_count)));
            },
            else => {},
        }
        entry_index += 1;
    }

    _ = c.lua_setfield(L_ptr, -3, "directories");
    _ = c.lua_setfield(L_ptr, -2, "files");
    state.pushInteger(@as(i64, @intCast(file_count + dir_count)));
    _ = c.lua_setfield(L_ptr, -2, "total_items");
    return 1;
}

/// ── zay.mkdir(path) ─────────────────────────────────────────────────
///
/// Create a directory, including parents (recursive). Returns `true` or `nil, err`.
pub fn mkdir(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    std.Io.Dir.createDirPath(.cwd(), io, clean_path) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    state.pushBoolean(true);
    return 1;
}

/// ── zay.copy_path(src, dst) ─────────────────────────────────────────
///
/// Copy a file from `src` to `dst`. Both paths are sanitized.
pub fn copyPath(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const src = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("source path argument is required");
        return 2;
    };
    const dst = bridge.pullValue(&state, []const u8, 2) orelse {
        state.pushNil();
        state.pushString("destination path argument is required");
        return 2;
    };

    const clean_src = sanitizePath(io, src, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_src);
    const clean_dst = sanitizePath(io, dst, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_dst);

    std.Io.Dir.copyFileAbsolute(clean_src, clean_dst, io, .{}) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    state.pushBoolean(true);
    return 1;
}

/// ── zay.move_path(src, dst) ─────────────────────────────────────────
///
/// Move (rename) a file or directory from `src` to `dst`. Both paths are sanitized.
pub fn movePath(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const src = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("source path argument is required");
        return 2;
    };
    const dst = bridge.pullValue(&state, []const u8, 2) orelse {
        state.pushNil();
        state.pushString("destination path argument is required");
        return 2;
    };

    const clean_src = sanitizePath(io, src, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_src);
    const clean_dst = sanitizePath(io, dst, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_dst);

    std.Io.Dir.renameAbsolute(clean_src, clean_dst, io) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    state.pushBoolean(true);
    return 1;
}

/// ── zay.delete_path(path, opts?) ───────────────────────────────────
///
/// Delete a file or directory. Optional `opts.recursive` controls recursive deletion.
pub fn deletePath(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };
    var recursive = false;
    if (state.getTop() >= 2 and state.isTable(2)) {
        if (bridge.getTableBoolean(&state, 2, "recursive")) |v| recursive = v;
    }

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    var resolved_cwd = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd);
    defer if (resolved_cwd) |*r| r.deinit();
    const cwd: []const u8 = if (resolved_cwd) |r| r.path else "";
    // `clean_path` is lexically normalized by `sanitizePath` (std.fs.path.resolve),
    // but `resolved_cwd.path` is the raw dispatch cwd. Normalize the cwd the same
    // way before comparing, or a cwd with a trailing slash, `.`/`..` segments, or
    // redundant separators (including the documented `.` fallback) would miss the
    // guard and let a recursive delete destroy the whole workspace (#650).
    if (cwd.len > 0) {
        const norm_cwd = std.fs.path.resolve(std.heap.page_allocator, &.{cwd}) catch null;
        defer if (norm_cwd) |n| std.heap.page_allocator.free(n);
        if (std.mem.eql(u8, clean_path, norm_cwd orelse cwd)) {
            state.pushNil();
            state.pushString("cannot delete project root directory");
            return 2;
        }
    }

    var is_dir = false;
    if (std.Io.Dir.openDirAbsolute(io, clean_path, .{})) |*dir| {
        dir.close(io);
        is_dir = true;
    } else |_| {}

    if (is_dir) {
        if (recursive) {
            const parent = std.fs.path.dirname(clean_path) orelse {
                state.pushNil();
                state.pushString("cannot determine parent directory");
                return 2;
            };
            const base = std.fs.path.basename(clean_path);
            var parent_dir = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch |err| {
                state.pushNil();
                state.pushString(@errorName(err));
                return 2;
            };
            defer parent_dir.close(io);
            parent_dir.deleteTree(io, base) catch |err| {
                state.pushNil();
                state.pushString(@errorName(err));
                return 2;
            };
        } else {
            std.Io.Dir.deleteDirAbsolute(io, clean_path) catch |err| {
                state.pushNil();
                state.pushString(@errorName(err));
                return 2;
            };
        }
    } else {
        std.Io.Dir.deleteFileAbsolute(io, clean_path) catch |err| {
            state.pushNil();
            state.pushString(@errorName(err));
            return 2;
        };
    }
    state.pushBoolean(true);
    return 1;
}

/// ── zay.file_info(path) ─────────────────────────────────────────────
///
/// Returns file metadata: { size, type, extension, language, mime_type }
pub fn fileInfo(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("path argument is required");
        return 2;
    };

    const clean_path = sanitizePath(io, path, execution.dispatchCtx(L_ptr).cwd) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer std.heap.page_allocator.free(clean_path);

    const stat = std.Io.Dir.cwd().statFile(io, clean_path, .{}) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };

    state.newTable();
    state.pushInteger(@as(i64, @intCast(stat.size)));
    _ = c.lua_setfield(L_ptr, -2, "size");

    const kind_str = switch (stat.kind) {
        .file => "file",
        .directory => "directory",
        else => "other",
    };
    state.pushString(kind_str);
    _ = c.lua_setfield(L_ptr, -2, "type");

    state.pushString(getExtension(clean_path));
    _ = c.lua_setfield(L_ptr, -2, "extension");

    state.pushString(detectLanguage(clean_path, ""));
    _ = c.lua_setfield(L_ptr, -2, "language");

    state.pushString(getMimeType(clean_path));
    _ = c.lua_setfield(L_ptr, -2, "mime_type");
    return 1;
}

test "bridges.fs: file_info returns directory type for directories" {
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, std.testing.io);
    defer sandbox.destroySandboxedState(&L);
    try std.testing.expect(L.doString("info = zay.file_info('.')"));
    try std.testing.expect(L.doString("assert(info ~= nil, 'info should not be nil')"));
    try std.testing.expect(L.doString("assert(info.type == 'directory', 'type should be directory')"));
}

test "bridges.fs: list_dir lists files and directories with the full shape" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, io);
    defer sandbox.destroySandboxedState(&L);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "" });
    try tmp.dir.createDir(io, "subdir", .default_dir);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    execution.setDispatchCtx(L.handle, .{ .cwd = root_buf[0..root_len] });

    try std.testing.expect(L.doString(
        \\local listing = zay.list_dir(".")
        \\assert(type(listing) == "table", "listing returns a table")
        \\assert(listing.total_items == 2, "expected 2 items, got " .. tostring(listing.total_items))
        \\assert(#listing.files == 1 and listing.files[1] == "a.txt", "file listed")
        \\assert(#listing.directories == 1 and listing.directories[1] == "subdir", "directory listed")
        \\return "OK"
    ));
}

test "bridges.fs: list_dir returns nil + error for a missing directory" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, io);
    defer sandbox.destroySandboxedState(&L);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    execution.setDispatchCtx(L.handle, .{ .cwd = root_buf[0..root_len] });

    try std.testing.expect(L.doString(
        \\local listing, err = zay.list_dir("./no-such-zay-dir-xyz")
        \\assert(listing == nil, "missing directory yields nil")
        \\assert(err ~= nil, "error message present")
        \\return "OK"
    ));
}

test "bridges.fs: delete_path refuses the project root across cwd normalization" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const sandbox = @import("../sandbox.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    // Degenerate cwd forms that sanitizePath normalizes but a raw string
    // compare would miss: a `.` segment and a trailing separator (#650).
    const dot = try std.fmt.allocPrint(gpa, "{s}/.", .{root});
    defer gpa.free(dot);
    const dslash = try std.fmt.allocPrint(gpa, "{s}//", .{root});
    defer gpa.free(dslash);
    const forms = [_][]const u8{ root, dot, dslash };

    for (forms) |cwd_form| {
        var L = try sandbox.createSandboxedStateWithIo(.{ .allow_os_remove = true }, io);
        defer sandbox.destroySandboxedState(&L);
        execution.setDispatchCtx(L.handle, .{ .cwd = cwd_form });
        try std.testing.expect(L.doString(
            \\local ok, err = zay.delete_path(".", { recursive = true })
            \\assert(ok == nil, "deleting the project root must be refused")
            \\assert(err ~= nil and string.find(err, "project root") ~= nil, "root error: " .. tostring(err))
            \\return "OK"
        ));
    }
}

test "bridges.fs: read_file line range reports total_lines and is not a truncation" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, io);
    defer sandbox.destroySandboxedState(&L);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Three addressable lines ("one", "", "three"); the final newline closes
    // the last one instead of opening a fourth.
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "one\n\nthree\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    execution.setDispatchCtx(L.handle, .{ .cwd = root_buf[0..root_len] });

    // Report Lua's own message: a bare `expect(doString(...))` only says false.
    const ok = L.doString(
        \\local whole = zay.read_file("./lines.txt")
        \\assert(whole.truncated == false, "an uncapped whole-file read is not truncated")
        \\assert(whole.total_lines == 3, "whole read counts every line, got " .. tostring(whole.total_lines))
        \\-- A range is a slice: the same file, the same total, still no truncation.
        \\local middle = zay.read_file("./lines.txt", { start_line = 2, end_line = 2 })
        \\assert(middle.content == "", "the blank middle line is an empty slice")
        \\assert(middle.total_lines == 3, "a range keeps the whole-body line count")
        \\assert(middle.truncated == false, "a line range must not report truncation")
        \\assert(middle.size == 0, "size describes the returned slice")
        \\-- A range reaching past the end returns the tail without inventing lines.
        \\local tail = zay.read_file("./lines.txt", { start_line = 3, end_line = 99 })
        \\assert(tail.content == "three", "tail slice drops the terminator of its last line")
        \\assert(tail.truncated == false, "a range past EOF is still not truncation")
        \\local past_end = zay.read_file("./lines.txt", { start_line = 4 })
        \\assert(past_end.content == "", "nothing is addressable past the last line")
        \\-- Negative space: the cap is the one thing that sets `truncated`.
        \\local capped = zay.read_file("./lines.txt", { max_size = 4 })
        \\assert(capped.content == "one\n", "max_size clips the body")
        \\assert(capped.truncated == true, "the read cap reports truncation")
        \\assert(capped.full_size == 11, "full_size stays the on-disk size")
        \\assert(capped.total_lines == 1, "total_lines counts the clipped body")
        \\return "OK"
    );
    if (!ok) std.debug.print("Lua error: {s}\n", .{L.getErrorMessage() orelse "unknown"});
    try std.testing.expect(ok);
}
