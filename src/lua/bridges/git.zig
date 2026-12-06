//! Lua Git bridge module — extracted from `plugin_api.zig`.
//!
//! Provides `zay.git_status`, `zay.git_diff`, `zay.git_log`, `zay.git_branch`,
//! `zay.git_add`, and `zay.git_commit`.

const std = @import("std");
const c = @import("c");
const State = @import("../state.zig").State;
const bridge = @import("../bridge.zig");
const bash_exec = @import("../../tools/bash_exec.zig");
const execution = @import("../execution.zig");

fn getIo(L: *c.lua_State) std.Io {
    return bridge.getIo(L);
}

/// Helper: shell-quote an argument using single quotes and append to ArrayList.
pub fn appendQuotedArg(list: *std.ArrayList(u8), gpa: std.mem.Allocator, arg: []const u8) !void {
    try list.append(gpa, '\'');
    for (arg) |byte| {
        if (byte == '\'') {
            try list.appendSlice(gpa, "'\\''");
        } else {
            try list.append(gpa, byte);
        }
    }
    try list.append(gpa, '\'');
}

/// Quote one argument for shell command line.
pub fn quoteShellArg(gpa: std.mem.Allocator, s: []const u8, pwsh_rules: bool) std.mem.Allocator.Error![]u8 {
    var quotes: usize = 0;
    for (s) |ch| {
        if (ch == '\'') quotes += 1;
    }
    const extra: usize = if (pwsh_rules) quotes else quotes * 3; // `''` vs `'\''`
    const out = try gpa.alloc(u8, s.len + 2 + extra);
    var i: usize = 0;
    out[i] = '\'';
    i += 1;
    for (s) |ch| {
        out[i] = ch;
        i += 1;
        if (ch == '\'') {
            if (pwsh_rules) {
                out[i] = '\'';
                i += 1;
            } else {
                out[i] = '\\';
                out[i + 1] = '\'';
                out[i + 2] = '\'';
                i += 3;
            }
        }
    }
    out[i] = '\'';
    i += 1;
    std.debug.assert(i == out.len);
    return out;
}

/// Build a plugin-facing error string for a failed git command. Prefers the
/// trimmed stderr (git's own message, e.g. "fatal: not a git repository"),
/// falling back to a generic exit-code message written into `buf`. Returns a
/// slice valid while `buf` does — callers push it into Lua immediately.
pub fn gitErrorString(buf: *[64]u8, stderr: []const u8, code: u32) []const u8 {
    const trimmed = std.mem.trim(u8, stderr, " \n\r\t");
    if (trimmed.len > 0) return trimmed;
    return std.fmt.bufPrint(buf, "git exited with code {d}", .{code}) catch "git failed";
}

/// How a Lua file-list value parsed.
const FileList = union(enum) {
    /// The string was "." or "-A" and the caller asked for the alias:
    /// stage everything instead of quoting a path.
    stage_all,
    /// Number of quoted paths appended to the command.
    appended: usize,
    /// The value is neither a string nor a table of strings.
    not_a_list,
};

/// Append the quoted paths of a file list at `index` to `cmd`,
/// space-separated. A list is a comma-separated string or an array table of
/// strings; empty items are skipped and the appended count lets the caller
/// reject a list that named nothing (`git add --` alone would stage nothing,
/// and `git add -- && git commit -F -` would commit whatever was already in
/// the index). Table entries that are not strings are skipped — a number is
/// not coerced into a quoted pathspec. One parser for `zay.git_add` and
/// `zay.git_commit` — they used to be two copies that had already drifted.
fn appendGitFileArgs(state: *State, index: c_int, cmd: *std.ArrayList(u8), stage_all_aliases: bool) !FileList {
    const gpa = std.heap.page_allocator;
    const L = state.handle;

    // lua_isstring reports true for numbers, so the branches test the type:
    // a number is not silently quoted into a pathspec.
    if (c.lua_type(L, index) == c.LUA_TSTRING) {
        const file_str = state.toString(index) orelse return .{ .appended = 0 };
        if (stage_all_aliases and (std.mem.eql(u8, file_str, ".") or std.mem.eql(u8, file_str, "-A"))) {
            return .stage_all;
        }
        var appended: usize = 0;
        var it = std.mem.tokenizeScalar(u8, file_str, ',');
        while (it.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t\r\n");
            if (trimmed.len == 0) continue;
            try cmd.append(gpa, ' ');
            try appendQuotedArg(cmd, gpa, trimmed);
            appended += 1;
        }
        return .{ .appended = appended };
    }
    if (state.isTable(index)) {
        const len = c.lua_rawlen(L, index);
        var appended: usize = 0;
        var i: usize = 1;
        while (i <= len) : (i += 1) {
            _ = c.lua_rawgeti(L, index, @intCast(i));
            if (c.lua_type(L, -1) == c.LUA_TSTRING) {
                if (state.toString(-1)) |s| {
                    try cmd.append(gpa, ' ');
                    try appendQuotedArg(cmd, gpa, s);
                    appended += 1;
                }
            }
            c.lua_pop(L, 1);
        }
        return .{ .appended = appended };
    }
    return .not_a_list;
}

/// Find git repository root by walking up from `cwd`. When `cwd` is relative
/// it resolves against `ctx_cwd` (the dispatch context's cwd; null falls back
/// to the process cwd).
pub fn findGitRoot(io: std.Io, cwd: []const u8, ctx_cwd: ?[]const u8) ![]u8 {
    var abs_cwd_buf: ?[]u8 = null;
    defer if (abs_cwd_buf) |b| std.heap.page_allocator.free(b);

    const abs_cwd = if (std.fs.path.isAbsolute(cwd))
        cwd
    else blk: {
        var resolved_cwd = bridge.resolvePluginCwd(io, ctx_cwd) orelse return error.OutOfMemory;
        defer resolved_cwd.deinit();
        abs_cwd_buf = try std.fs.path.resolve(std.heap.page_allocator, &.{ resolved_cwd.path, cwd });
        break :blk abs_cwd_buf.?;
    };

    var current = try std.heap.page_allocator.dupe(u8, abs_cwd);
    defer std.heap.page_allocator.free(current);

    while (current.len > 0) {
        const git_path = try std.fs.path.join(std.heap.page_allocator, &.{ current, ".git" });
        defer std.heap.page_allocator.free(git_path);

        var is_git = false;
        if (std.Io.Dir.openDirAbsolute(io, git_path, .{})) |*d| {
            d.close(io);
            is_git = true;
        } else |_| {
            if (std.Io.Dir.openFileAbsolute(io, git_path, .{})) |*f| {
                f.close(io);
                is_git = true;
            } else |_| {}
        }

        if (is_git) {
            return try std.heap.page_allocator.dupe(u8, current);
        }

        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        const new_current = try std.heap.page_allocator.dupe(u8, parent);
        std.heap.page_allocator.free(current);
        current = new_current;
    }

    return error.NotAGitRepository;
}

/// ── zay.git_status() ───────────────────────────────────────────────
///
/// Returns git status as a string (porcelain format).
pub fn gitStatus(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    var result = runGitCommand(L_ptr, io, resolved.path, "git status --porcelain", null) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    if (result.code != 0) {
        var err_buf: [64]u8 = undefined;
        state.pushNil();
        state.pushString(gitErrorString(&err_buf, result.stderr, result.code));
        return 2;
    }

    state.pushString(result.stdout);
    return 1;
}

/// ── zay.git_diff(path?) ─────────────────────────────────────────────
///
/// Returns git diff as a string. Optional path limits diff to a file.
pub fn gitDiff(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const path = bridge.pullValue(&state, []const u8, 1);
    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    var cmd: []u8 = undefined;
    if (path) |p| {
        const quoted = quoteShellArg(std.heap.page_allocator, p, false) catch {
            state.pushNil();
            state.pushString("out of memory");
            return 2;
        };
        defer std.heap.page_allocator.free(quoted);
        cmd = std.fmt.allocPrint(std.heap.page_allocator, "git diff -- {s}", .{quoted}) catch {
            state.pushNil();
            state.pushString("out of memory");
            return 2;
        };
    } else {
        cmd = std.heap.page_allocator.dupe(u8, "git diff") catch {
            state.pushNil();
            state.pushString("out of memory");
            return 2;
        };
    }
    defer std.heap.page_allocator.free(cmd);

    var result = runGitCommand(L_ptr, io, resolved.path, cmd, null) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    if (result.code != 0) {
        var err_buf: [64]u8 = undefined;
        state.pushNil();
        state.pushString(gitErrorString(&err_buf, result.stderr, result.code));
        return 2;
    }

    state.pushString(result.stdout);
    return 1;
}

/// ── zay.git_log(n) ─────────────────────────────────────────────────
///
/// Returns recent git log entries as a string. n = number of commits (default 10).
pub fn gitLog(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    var n: u32 = 10;
    if (bridge.pullValue(&state, i64, 1)) |v| n = @intCast(std.math.clamp(v, 1, std.math.maxInt(u32)));

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    const cmd = std.fmt.allocPrint(std.heap.page_allocator, "git log --oneline -{d}", .{n}) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    defer std.heap.page_allocator.free(cmd);

    var result = runGitCommand(L_ptr, io, resolved.path, cmd, null) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    if (result.code != 0) {
        var err_buf: [64]u8 = undefined;
        state.pushNil();
        state.pushString(gitErrorString(&err_buf, result.stderr, result.code));
        return 2;
    }

    state.pushString(result.stdout);
    return 1;
}

/// ── zay.git_branch() ───────────────────────────────────────────────
///
/// Returns the current git branch name.
pub fn gitBranch(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    var result = runGitCommand(L_ptr, io, resolved.path, "git branch --show-current", null) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    if (result.code != 0) {
        var err_buf: [64]u8 = undefined;
        state.pushNil();
        state.pushString(gitErrorString(&err_buf, result.stderr, result.code));
        return 2;
    }

    const output = std.mem.trimEnd(u8, result.stdout, "\n\r ");
    state.pushString(output);
    return 1;
}

/// ── zay.git_add(files) ─────────────────────────────────────────────
///
/// Stages specific files for git commit. Accepts a single file path string,
/// or an array of file path strings. Returns { success, output }.
pub fn gitAdd(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    if (state.getTop() < 1 or state.isNil(1)) {
        state.pushNil();
        state.pushString("files argument is required");
        return 2;
    }

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();
    const cwd = resolved.path;

    var cmd_buf: std.ArrayList(u8) = .empty;
    defer cmd_buf.deinit(std.heap.page_allocator);

    cmd_buf.appendSlice(std.heap.page_allocator, "git add --") catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };

    const file_list = appendGitFileArgs(&state, 1, &cmd_buf, true) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    switch (file_list) {
        .stage_all => {
            cmd_buf.clearRetainingCapacity();
            cmd_buf.appendSlice(std.heap.page_allocator, "git add -A") catch {
                state.pushNil();
                state.pushString("out of memory");
                return 2;
            };
        },
        .appended => |count| if (count == 0) {
            state.pushNil();
            state.pushString("files argument must name at least one file");
            return 2;
        },
        .not_a_list => {
            state.pushNil();
            state.pushString("files argument must be a string or table of strings");
            return 2;
        },
    }

    const cmd = cmd_buf.toOwnedSlice(std.heap.page_allocator) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    defer std.heap.page_allocator.free(cmd);

    var result = runGitCommand(L_ptr, io, cwd, cmd, null) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    state.newTable();
    state.pushBoolean(result.code == 0);
    _ = c.lua_setfield(L_ptr, -2, "success");
    state.pushString(if (result.code == 0) result.stdout else result.stderr);
    _ = c.lua_setfield(L_ptr, -2, "output");
    return 1;
}

/// ── zay.git_commit(msg, opts?) ────────────────────────────────────
///
/// Creates a git commit with the given message. Returns { success, output }
/// (output = git stderr on failure, or the commit summary on success).
pub fn gitCommit(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const msg = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("commit message argument is required");
        return 2;
    };

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();
    const cwd = resolved.path;

    var cmd_buf: std.ArrayList(u8) = .empty;
    defer cmd_buf.deinit(std.heap.page_allocator);

    var has_custom_command = false;

    if (state.getTop() >= 2 and state.isTable(2)) {
        if (bridge.getTableBoolean(&state, 2, "staged_only")) |staged_only| {
            if (staged_only) {
                cmd_buf.appendSlice(std.heap.page_allocator, "git commit -F -") catch {
                    state.pushNil();
                    state.pushString("out of memory");
                    return 2;
                };
                has_custom_command = true;
            }
        }

        if (!has_custom_command) {
            _ = c.lua_getfield(L_ptr, 2, "files");
            if (!state.isNil(-1)) {
                cmd_buf.appendSlice(std.heap.page_allocator, "git add --") catch {
                    c.lua_pop(L_ptr, 1); // pop "files"
                    state.pushNil();
                    state.pushString("out of memory");
                    return 2;
                };
                const file_list = appendGitFileArgs(&state, -1, &cmd_buf, false) catch {
                    c.lua_pop(L_ptr, 1); // pop "files"
                    state.pushNil();
                    state.pushString("out of memory");
                    return 2;
                };
                switch (file_list) {
                    // stage_all_aliases is false, so the helper cannot return it.
                    .stage_all => unreachable,
                    .not_a_list => {
                        c.lua_pop(L_ptr, 1); // pop "files"
                        state.pushNil();
                        state.pushString("files option must be a string or table of strings");
                        return 2;
                    },
                    .appended => |count| if (count == 0) {
                        c.lua_pop(L_ptr, 1); // pop "files"
                        state.pushNil();
                        state.pushString("files option must name at least one file; stage everything with stage_all = true");
                        return 2;
                    } else {
                        cmd_buf.appendSlice(std.heap.page_allocator, " && git commit -F -") catch {
                            c.lua_pop(L_ptr, 1); // pop "files"
                            state.pushNil();
                            state.pushString("out of memory");
                            return 2;
                        };
                        has_custom_command = true;
                    },
                }
            }
            c.lua_pop(L_ptr, 1); // pop "files"
        }
    }

    if (!has_custom_command) {
        cmd_buf.appendSlice(std.heap.page_allocator, "git add -A && git commit -F -") catch {
            state.pushNil();
            state.pushString("out of memory");
            return 2;
        };
    }

    const cmd = cmd_buf.toOwnedSlice(std.heap.page_allocator) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    defer std.heap.page_allocator.free(cmd);

    var result = runGitCommand(L_ptr, io, cwd, cmd, msg) catch |err| {
        state.pushNil();
        state.pushString(@errorName(err));
        return 2;
    };
    defer result.deinit(std.heap.page_allocator);

    state.newTable();
    state.pushBoolean(result.code == 0);
    _ = c.lua_setfield(L_ptr, -2, "success");
    state.pushString(if (result.code == 0) result.stdout else result.stderr);
    _ = c.lua_setfield(L_ptr, -2, "output");
    return 1;
}

// ── Tests ────────────────────────────────────────────────────────────

test "appendGitFileArgs parses string and table lists and counts what it appends" {
    var L = try State.init();
    defer L.deinit();

    // A comma list skips empty items and quotes each path.
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = 'a.zig, , b lua.lua ,,, c.txt'"));
        _ = c.lua_getglobal(L.handle, "files");
        const parsed = try appendGitFileArgs(&L, -1, &cmd, true);
        try std.testing.expectEqual(FileList{ .appended = 3 }, parsed);
        try std.testing.expectEqualStrings(" 'a.zig' 'b lua.lua' 'c.txt'", cmd.items);
        c.lua_pop(L.handle, 1);
    }
    // A list that names nothing appends nothing — the caller rejects that.
    for ([_][]const u8{ "''", "','", "',,, '" }) |literal| {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        const chunk = try std.fmt.allocPrintSentinel(std.testing.allocator, "files = {s}", .{literal}, 0);
        defer std.testing.allocator.free(chunk);
        try std.testing.expect(L.doString(chunk));
        _ = c.lua_getglobal(L.handle, "files");
        const parsed = try appendGitFileArgs(&L, -1, &cmd, true);
        try std.testing.expectEqual(FileList{ .appended = 0 }, parsed);
        try std.testing.expectEqualStrings("", cmd.items);
        c.lua_pop(L.handle, 1);
    }
    // The stage-all alias is recognized only when asked for; otherwise the
    // path is quoted like any other.
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = '-A'"));
        _ = c.lua_getglobal(L.handle, "files");
        try std.testing.expectEqual(FileList.stage_all, try appendGitFileArgs(&L, -1, &cmd, true));
        c.lua_pop(L.handle, 1);
    }
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = '.'"));
        _ = c.lua_getglobal(L.handle, "files");
        const parsed = try appendGitFileArgs(&L, -1, &cmd, false);
        try std.testing.expectEqual(FileList{ .appended = 1 }, parsed);
        try std.testing.expectEqualStrings(" '.'", cmd.items);
        c.lua_pop(L.handle, 1);
    }
    // A table appends its string entries and skips the rest.
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = {'x.zig', 42, 'y z.lua'}"));
        _ = c.lua_getglobal(L.handle, "files");
        const parsed = try appendGitFileArgs(&L, -1, &cmd, false);
        try std.testing.expectEqual(FileList{ .appended = 2 }, parsed);
        try std.testing.expectEqualStrings(" 'x.zig' 'y z.lua'", cmd.items);
        c.lua_pop(L.handle, 1);
    }
    // An empty table names nothing, and anything else is not a list.
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = {}"));
        _ = c.lua_getglobal(L.handle, "files");
        try std.testing.expectEqual(FileList{ .appended = 0 }, try appendGitFileArgs(&L, -1, &cmd, false));
        c.lua_pop(L.handle, 1);
    }
    {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(std.heap.page_allocator);
        try std.testing.expect(L.doString("files = 42"));
        _ = c.lua_getglobal(L.handle, "files");
        try std.testing.expectEqual(FileList.not_a_list, try appendGitFileArgs(&L, -1, &cmd, false));
        c.lua_pop(L.handle, 1);
    }
}

test "quoteShellArg: POSIX rules (pwsh_rules = false)" {
    const gpa = std.testing.allocator;

    {
        const q = try quoteShellArg(gpa, "", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("''", q);
    }
    {
        const q = try quoteShellArg(gpa, "hello.txt", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'hello.txt'", q);
    }
    {
        const q = try quoteShellArg(gpa, "path with spaces/file.txt", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'path with spaces/file.txt'", q);
    }
    {
        const q = try quoteShellArg(gpa, "a'b", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'a'\\''b'", q);
    }
    {
        const q = try quoteShellArg(gpa, "a'b'c", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'a'\\''b'\\''c'", q);
    }
    {
        const q = try quoteShellArg(gpa, "x'; rm -rf ~; #", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'x'\\''; rm -rf ~; #'", q);
    }
    {
        const q = try quoteShellArg(gpa, "a $HOME `test` \"double\" \n", false);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'a $HOME `test` \"double\" \n'", q);
    }
}

test "quoteShellArg: PowerShell rules (pwsh_rules = true)" {
    const gpa = std.testing.allocator;

    {
        const q = try quoteShellArg(gpa, "", true);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("''", q);
    }
    {
        const q = try quoteShellArg(gpa, "hello.txt", true);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'hello.txt'", q);
    }
    {
        const q = try quoteShellArg(gpa, "a'b", true);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'a''b'", q);
    }
    {
        const q = try quoteShellArg(gpa, "a'b'c", true);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'a''b''c'", q);
    }
    {
        const q = try quoteShellArg(gpa, "x'; rm -rf ~; #", true);
        defer gpa.free(q);
        try std.testing.expectEqualStrings("'x''; rm -rf ~; #'", q);
    }
}

fn runGitCommand(L: *c.lua_State, io: std.Io, cwd: []const u8, command: []const u8, stdin: ?[]const u8) !bash_exec.Result {
    return bash_exec.runWithOptions(std.heap.page_allocator, io, .{
        .cwd = cwd,
        .command = command,
        .stdin = stdin,
        .cancel_requested = execution.dispatchCtx(L).cancel,
        .timeout = execution.ioTimeout(L, bash_exec.timeout_seconds_default),
    }) catch |err| {
        execution.noteError(L, err);
        return err;
    };
}

test "gitCommit with opts.files prefixes git add -- instead of executing file paths (#617)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dir_path);

    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{ .allow_os_execute = true }, io);
    defer sandbox.destroySandboxedState(&L);
    execution.setDispatchCtx(L.handle, .{ .cwd = dir_path });

    // Even in a non-git temp dir, passing { "sh", "-c", "echo PWNED" } must
    // invoke `git add -- 'sh' '-c' 'echo PWNED'`, NOT execute `sh -c ...`.
    const ok = L.doString(
        \\local res, err = zay.git_commit("msg", { files = { "sh", "-c", "echo PWNED" } })
        \\assert(err == nil, "unexpected bridge error: " .. tostring(err))
        \\assert(res.success == false, "expected git add to fail outside git repo")
        \\assert(string.find(res.output, "PWNED", 1, true) == nil, "file arg was executed as shell command: " .. tostring(res.output))
        \\return "OK"
    );
    try std.testing.expect(ok);
}
