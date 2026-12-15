//! Lua Shell bridge module — extracted from `plugin_api.zig`.
//!
//! Provides `zay.run_bash`, `zay.run_shell`, `zay.get_env`, `zay.get_cwd`,
//! `zay.get_project_root`, and `zay.shell_quote`.

const std = @import("std");
const execution = @import("../execution.zig");
const c = @import("c");
const State = @import("../state.zig").State;
const bridge = @import("../bridge.zig");
const bash_exec = @import("../../tools/bash_exec.zig");
const pwsh_exec = @import("../../tools/pwsh_exec.zig");
const bash_safety = @import("../../tools/bash_safety.zig");
const os = @import("../../os.zig");
const paths = @import("../../paths.zig");
const git_bridge = @import("git.zig");
const sandbox_mod = @import("../sandbox.zig");

fn getIo(L: *c.lua_State) std.Io {
    return bridge.getIo(L);
}

const ShellBackend = enum {
    bash,
    pwsh,
};

fn shellBackendErrorMessage(err: anyerror, backend: ShellBackend) []const u8 {
    if (err == error.FileNotFound) {
        return switch (backend) {
            .bash => "ShellUnavailable: bash not found (install Git Bash on Windows, or ensure bash is on PATH); consider zay.run_shell",
            .pwsh => "ShellUnavailable: pwsh not found (install PowerShell 7, or ensure powershell.exe is on PATH)",
        };
    }
    return @errorName(err);
}

/// Best-effort plugin directory identifier for logging.
fn pluginDirBestEffort(L: *c.lua_State) []const u8 {
    _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, "zay_plugin_dir");
    defer c.lua_pop(L, 1);
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, -1, &len);
    return if (ptr) |p| p[0..len] else "";
}

/// Whether `path` is an absolute path that `std.fs.path.resolve` would return
/// unchanged: no repeated separators, no trailing separator (except the root),
/// and no `.`/`..` components. The executor hands plugin dispatches such a
/// path, so the sanitize hot path can skip its per-call `resolve` allocation
/// (#772 item 3). A non-normalized absolute path (the process-cwd fallback, a
/// test fixture) still pays for the normalization.
fn isNormalizedAbsolute(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    // An alternate separator (`C:/dir` on Windows) is one `resolve` would
    // canonicalize, so it counts as not normalized here.
    if (std.fs.path.sep != '/' and std.mem.indexOfScalar(u8, path, '/') != null) return false;
    // `resolve` drops `.`/`..` components and collapses repeated separators,
    // so a path carrying either is not already in its output form.
    var prev_sep = false;
    for (path) |byte| {
        if (byte == std.fs.path.sep) {
            if (prev_sep) return false; // repeated separator
            prev_sep = true;
            continue;
        }
        prev_sep = false;
    }
    if (prev_sep and path.len > 1) return false; // trailing separator
    var it = std.mem.tokenizeScalar(u8, path, std.fs.path.sep);
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".")) return false;
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// Sanitize a path: resolve `..` and `.` segments, reject traversal.
/// `ctx_cwd` is the dispatch context's cwd (borrowed); null falls back to the
/// process cwd.
pub fn sanitizePath(io: std.Io, path: []const u8, ctx_cwd: ?[]const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    // Reject C0 control bytes: NT returns OBJECT_NAME_INVALID for them and
    // std's Io layer panics on that status in Debug, so a plugin-supplied
    // path with an embedded control character (e.g. a `\t` that survived a
    // Lua string literal) must be rejected here instead of crashing the host.
    for (path) |byte| {
        if (byte < 0x20) return error.InvalidPath;
    }

    var resolved_cwd = bridge.resolvePluginCwd(io, ctx_cwd) orelse return error.OutOfMemory;
    defer resolved_cwd.deinit();
    const raw_cwd = resolved_cwd.path;

    // The executor normally hands over an already-normalized absolute cwd, so
    // re-running `resolve` on it buys nothing. Only a non-normalized (or
    // relative) cwd needs the normalization leg. Keeping `cwd` normalized
    // keeps the boundary check below aligned with `resolved` (#772 item 3).
    //
    // No assertion on absoluteness: a relative dispatch cwd is a caller bug,
    // not a reason to panic the host, and `resolve` already anchors a relative
    // path at the process cwd exactly as the old unconditional call did.
    const cwd_owned: ?[]u8 = if (isNormalizedAbsolute(raw_cwd)) null else try std.fs.path.resolve(std.heap.page_allocator, &.{raw_cwd});
    defer if (cwd_owned) |owned| std.heap.page_allocator.free(owned);
    const cwd = cwd_owned orelse raw_cwd;

    const resolved = try std.fs.path.resolve(std.heap.page_allocator, &.{ cwd, path });
    errdefer std.heap.page_allocator.free(resolved);
    // Boundary via the shared comparator: byte-exact on POSIX, ASCII
    // case-insensitive on Windows, where NTFS/Win32 treat `C:\Repo` and
    // `C:\repo` as the same directory. A byte-exact prefix rejected the
    // case-variant spelling of an in-workspace path (#845).
    if (!paths.isSubpathOrEqual(resolved, cwd)) return error.PathTraversal;
    // A case-variant prefix was accepted on identity, not on spelling: hand
    // back the workspace's own casing so the result does not depend on how
    // the caller happened to write the drive letter or a directory name.
    if (resolved.len >= cwd.len and !std.mem.eql(u8, resolved[0..cwd.len], cwd)) @memcpy(resolved[0..cwd.len], cwd);

    // The realpath leg, up to the deepest existing ancestor so a symlink
    // escaping the workspace cannot hide behind a nonexistent leaf (#415).
    // POSIX only; Windows keeps the lexical check above authoritative.
    //
    // Deliberately not cached across calls in a dispatch window: the base's
    // realpath is recomputed here on every call. Caching it would key a
    // resolution on a path a plugin can retarget mid-window, so a stale entry
    // could accept an escape and weaken #415. The redundant cwd `resolve`
    // above was the safe half of the allocation cost (#772 item 3).
    if (!os.is_windows) {
        var scratch: bridge.RealPathScratch = .{};
        if (!try bridge.isWithinRealPath(cwd, resolved, &scratch)) return error.PathTraversal;
    }

    return resolved;
}

/// ── zay.shell_quote(s, dialect?) ────────────────────────────────────
pub fn shellQuote(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };

    const s = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("string argument is required");
        return 2;
    };

    var pwsh_rules = false;
    if (state.getTop() >= 2 and !state.isNil(2)) {
        const dialect = bridge.pullValue(&state, []const u8, 2) orelse {
            state.pushNil();
            state.pushString("shell_quote: dialect must be \"posix\" or \"native\"");
            return 2;
        };
        if (std.mem.eql(u8, dialect, "posix")) {
            // POSIX quoting is default.
        } else if (std.mem.eql(u8, dialect, "native")) {
            pwsh_rules = os.is_windows;
        } else {
            state.pushNil();
            state.pushString("shell_quote: dialect must be \"posix\" or \"native\"");
            return 2;
        }
    }

    const gpa = std.heap.page_allocator;
    const quoted = git_bridge.quoteShellArg(gpa, s, pwsh_rules) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    defer gpa.free(quoted);
    state.pushString(quoted);
    return 1;
}

/// The plugin shell bridge's single spawn route (#315, #295 residual):
/// classify → hard-block `.unsafe` → cooperative-stop check → backend spawn,
/// fused so a caller cannot reach execution without classification having
/// happened. The raw `runWithOptions` calls stay private to this helper —
/// a new Lua entry point in this module must route through here, mirroring
/// the `UnclassifiedContainedRun` / `UnclassifiedSkillCommandRun` contract
/// on the model-facing paths (see docs/wiki/SAFETY_CLASSIFIER.md).
/// Plugins cannot show the interactive approval prompt, so `.unsafe`
/// hard-blocks instead of prompting; `safe` runs without a prompt.
fn spawnClassifiedShell(
    L_ptr: *c.lua_State,
    io: std.Io,
    backend: ShellBackend,
    resolved_cwd: []const u8,
    cmd: []const u8,
    stdin_bytes: ?[]const u8,
    timeout_seconds: u32,
) !bash_exec.Result {
    const verdict = bash_safety.classify(std.heap.page_allocator, io, execution.dispatchCtx(L_ptr).classifier_url, resolved_cwd, cmd);
    if (verdict == .unsafe) {
        const backend_name = if (backend == .pwsh) "pwsh" else "bash";
        // Warn→toast copy: the sink pushes this line verbatim in TUI mode, so
        // it reads as user-facing text with log detail in parens (#316).
        std.log.warn("Plugin shell command blocked by Zay's safety classifier ({s} backend; plugin dir {s}; command: \"{s}\")", .{
            backend_name,
            pluginDirBestEffort(L_ptr),
            cmd[0..@min(cmd.len, 80)],
        });
        return error.UnsafeShellBlocked;
    }

    execution.check(L_ptr);
    if (execution.stopped(L_ptr)) return error.PluginExecutionStopped;

    const cancel = execution.dispatchCtx(L_ptr).cancel;
    return switch (backend) {
        .bash => bash_exec.runWithOptions(std.heap.page_allocator, io, .{
            .cwd = resolved_cwd,
            .command = cmd,
            .stdin = stdin_bytes,
            .cancel_requested = cancel,
            .timeout = execution.ioTimeout(L_ptr, timeout_seconds),
        }),
        .pwsh => pwsh_exec.runWithOptions(std.heap.page_allocator, io, .{
            .cwd = resolved_cwd,
            .command = cmd,
            .stdin = stdin_bytes,
            .cancel_requested = cancel,
            .timeout = execution.ioTimeout(L_ptr, timeout_seconds),
        }),
    };
}

fn runShellWithBackend(L: ?*c.lua_State, backend: ShellBackend) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    const cmd = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("command argument is required");
        return 2;
    };

    if (cmd.len == 0) {
        state.pushNil();
        state.pushString("command argument must not be empty");
        return 2;
    }

    var cwd: ?[]const u8 = null;
    var timeout_seconds: u32 = bash_exec.timeout_seconds_default;
    var stdin_bytes: ?[]const u8 = null;

    if (state.getTop() >= 2 and state.isTable(2)) {
        if (bridge.getTableString(&state, 2, "cwd")) |v| cwd = v;
        if (bridge.getTableString(&state, 2, "stdin")) |v| stdin_bytes = v;
        if (bridge.getTableInteger(&state, 2, "timeout")) |v| timeout_seconds = @intCast(std.math.clamp(v, 1, @as(i64, bash_exec.timeout_seconds_max)));
    }

    const ctx_cwd = execution.dispatchCtx(L_ptr).cwd;
    const resolved_cwd = if (cwd) |path| blk: {
        break :blk sanitizePath(io, path, ctx_cwd) catch {
            state.pushNil();
            state.pushString("invalid cwd path");
            return 2;
        };
    } else blk: {
        var resolved = bridge.resolvePluginCwd(io, ctx_cwd) orelse {
            state.pushNil();
            state.pushString("could not resolve cwd");
            return 2;
        };
        defer resolved.deinit();
        break :blk std.heap.page_allocator.dupe(u8, resolved.path) catch {
            state.pushNil();
            state.pushString("out of memory");
            return 2;
        };
    };
    defer std.heap.page_allocator.free(resolved_cwd);

    var result = spawnClassifiedShell(L_ptr, io, backend, resolved_cwd, cmd, stdin_bytes, timeout_seconds) catch |err| switch (err) {
        error.UnsafeShellBlocked => {
            state.pushNil();
            state.pushString("UnsafeShellBlocked: command rejected by Zay's shell safety classifier; use the built-in bash tool for destructive commands");
            return 2;
        },
        error.PluginExecutionStopped => {
            state.pushNil();
            state.pushString("plugin execution stopped before shell spawn");
            return 2;
        },
        else => {
            execution.noteError(L_ptr, err);
            state.pushNil();
            state.pushString(shellBackendErrorMessage(err, backend));
            return 2;
        },
    };
    defer result.deinit(std.heap.page_allocator);

    state.newTable();
    state.pushString(result.stdout);
    _ = c.lua_setfield(L_ptr, -2, "stdout");
    state.pushString(result.stderr);
    _ = c.lua_setfield(L_ptr, -2, "stderr");
    state.pushInteger(@as(i64, @intCast(result.code)));
    _ = c.lua_setfield(L_ptr, -2, "code");
    if (result.signal) |sig| {
        state.pushInteger(@as(i64, @intCast(sig)));
        _ = c.lua_setfield(L_ptr, -2, "signal");
    }
    return 1;
}

pub fn runBash(L: ?*c.lua_State) callconv(.c) c_int {
    return runShellWithBackend(L, .bash);
}

pub fn runShell(L: ?*c.lua_State) callconv(.c) c_int {
    return runShellWithBackend(L, if (os.is_windows) .pwsh else .bash);
}

/// Environment variables a plugin may always read. These identify the
/// runtime environment but carry no secrets, so they stay readable without
/// the `allow_env` permission (#448). Exact, case-sensitive matches.
const safe_env_names = [_][]const u8{ "PATH", "HOME", "LANG", "LC_ALL", "TERM", "TMPDIR", "SHELL", "USER", "TZ", "OS" };

fn isSafeEnvName(name: []const u8) bool {
    for (safe_env_names) |safe| {
        if (std.mem.eql(u8, name, safe)) return true;
    }
    return false;
}

pub fn getEnv(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };

    const name = bridge.pullValue(&state, []const u8, 1) orelse {
        state.pushNil();
        state.pushString("name argument is required");
        return 2;
    };

    // Enforced permission gate (#448): without `allow_env`, only the harmless
    // allowlist above is readable. The flag is copied into this state's
    // registry at creation (`sandbox.allow_env_registry_key`); a state
    // without it (raw unit-test states) fails closed.
    _ = c.lua_getfield(L_ptr, c.LUA_REGISTRYINDEX, sandbox_mod.allow_env_registry_key);
    const allow_env = c.lua_toboolean(L_ptr, -1) != 0;
    c.lua_pop(L_ptr, 1);
    if (!allow_env and !isSafeEnvName(name)) {
        state.pushNil();
        state.pushString("get_env denied: reading arbitrary environment variables requires the allow_env permission");
        return 2;
    }

    const name_buf = std.heap.page_allocator.alloc(u8, name.len + 1) catch {
        state.pushNil();
        state.pushString("out of memory");
        return 2;
    };
    defer std.heap.page_allocator.free(name_buf);
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;

    const value_ptr = std.c.getenv(name_buf[0..name.len :0]) orelse {
        state.pushNil();
        return 1;
    };

    const value = std.mem.sliceTo(value_ptr, 0);
    state.pushString(value);
    return 1;
}

pub fn getCwd(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);

    var resolved = bridge.resolvePluginCwd(io, execution.dispatchCtx(L_ptr).cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    state.pushString(resolved.path);
    return 1;
}

pub fn getProjectRoot(L: ?*c.lua_State) callconv(.c) c_int {
    const L_ptr = L orelse return 0;
    var state = State{ .handle = L_ptr };
    const io = getIo(L_ptr);
    const ctx_cwd = execution.dispatchCtx(L_ptr).cwd;

    var resolved = bridge.resolvePluginCwd(io, ctx_cwd) orelse {
        state.pushNil();
        state.pushString("could not resolve cwd");
        return 2;
    };
    defer resolved.deinit();

    const root = git_bridge.findGitRoot(io, resolved.path, ctx_cwd) catch resolved.path;
    defer if (root.ptr != resolved.path.ptr) std.heap.page_allocator.free(root);

    state.pushString(root);
    return 1;
}

test "sanitizePath rejects control characters before any resolution" {
    const io = std.testing.io;
    try std.testing.expectError(error.InvalidPath, sanitizePath(io, "dir\tfile", null));
    try std.testing.expectError(error.InvalidPath, sanitizePath(io, "dir\nfile", null));
    try std.testing.expectError(error.InvalidPath, sanitizePath(io, "\x07bell", null));
    // A NUL byte keeps its dedicated check and must not reach the loop below.
    try std.testing.expectError(error.InvalidPath, sanitizePath(io, "dir\x00file", null));
}

test "shellBackendErrorMessage maps only FileNotFound" {
    try std.testing.expect(std.mem.indexOf(u8, shellBackendErrorMessage(error.FileNotFound, .bash), "ShellUnavailable: bash not found") != null);
    try std.testing.expect(std.mem.indexOf(u8, shellBackendErrorMessage(error.FileNotFound, .pwsh), "ShellUnavailable: pwsh not found") != null);
    try std.testing.expectEqualStrings("Timeout", shellBackendErrorMessage(error.Timeout, .bash));
    try std.testing.expectEqualStrings("StreamTooLong", shellBackendErrorMessage(error.StreamTooLong, .pwsh));
}

test "sanitizePath rejects escaping symlink even when leaf does not exist (#415)" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base_rel);
    const cwd_root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_root);
    const base_abs = try std.fs.path.join(gpa, &.{ cwd_root, base_rel });
    defer gpa.free(base_abs);

    const workspace = try std.fs.path.join(gpa, &.{ base_abs, "ws" });
    defer gpa.free(workspace);
    const outside = try std.fs.path.join(gpa, &.{ base_abs, "outside" });
    defer gpa.free(outside);
    try std.Io.Dir.createDirPath(.cwd(), io, workspace);
    try std.Io.Dir.createDirPath(.cwd(), io, outside);

    var ws_dir = try std.Io.Dir.openDir(.cwd(), io, workspace, .{});
    defer ws_dir.close(io);
    try ws_dir.symLink(io, outside, "link", .{ .is_directory = true });

    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "link/nonexistent.txt", workspace));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "link/sub/nonexistent.txt", workspace));
}

// ── #448 F5: enforced allow_env permission gate on zay.get_env ───────

test "isSafeEnvName matches the harmless allowlist exactly" {
    for (safe_env_names) |safe| try std.testing.expect(isSafeEnvName(safe));
    // Negative space: secrets and near-misses must not slip through.
    try std.testing.expect(!isSafeEnvName("OPENAI_API_KEY"));
    try std.testing.expect(!isSafeEnvName("AWS_SECRET_ACCESS_KEY"));
    try std.testing.expect(!isSafeEnvName("path"));
    try std.testing.expect(!isSafeEnvName("PATHS"));
    try std.testing.expect(!isSafeEnvName(""));
}

test "get_env serves the safe allowlist without allow_env and denies the rest" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{}, io);
    defer sandbox.destroySandboxedState(&L);

    try std.testing.expect(L.doString(
        \\-- PATH is on the harmless allowlist and must stay readable.
        \\local path = zay.get_env("PATH")
        \\assert(path ~= nil, "PATH readable without the permission")
        \\-- Any other variable is denied with an error message, whether or
        \\-- not it exists in the process environment.
        \\local v, err = zay.get_env("OPENAI_API_KEY")
        \\assert(v == nil, "secret variables denied without the permission")
        \\assert(err ~= nil and string.find(err, "allow_env") ~= nil, "denial names the permission: " .. tostring(err))
        \\return "OK"
    ));
}

test "get_env with the allow_env permission serves anything without denial" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{ .allow_env = true }, io);
    defer sandbox.destroySandboxedState(&L);

    try std.testing.expect(L.doString(
        \\-- With the permission the lookup reaches the real environment: an
        \\-- unset variable yields plain nil (no error), a set one a string.
        \\local v, err = zay.get_env("OPENAI_API_KEY")
        \\assert(err == nil, "permitted lookup must not be denied: " .. tostring(err))
        \\assert(v == nil or type(v) == "string", "unset yields nil, set yields a string")
        \\local path = zay.get_env("PATH")
        \\assert(path ~= nil, "PATH still readable with the permission")
        \\return "OK"
    ));
}

test "get_env full-access states serve anything without denial" {
    const io = std.testing.io;
    const sandbox = @import("../sandbox.zig");
    var L = try sandbox.createSandboxedStateWithIo(.{ .full_access = true }, io);
    defer sandbox.destroySandboxedState(&L);

    try std.testing.expect(L.doString(
        \\local v, err = zay.get_env("OPENAI_API_KEY")
        \\assert(err == nil, "trusted host build is not denied: " .. tostring(err))
        \\return "OK"
    ));
}

test "sanitizePath still rejects .. traversal and resolves an in-workspace path (fast path #772)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    // The fixture root is absolute and normalized, so it takes the allocation-free
    // `isNormalizedAbsolute` branch.
    try std.testing.expect(isNormalizedAbsolute(root));

    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "../escape.txt", root));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "sub/../../escape.txt", root));

    const resolved = try sanitizePath(io, "sub/file.txt", root);
    defer std.heap.page_allocator.free(resolved);
    try std.testing.expect(std.mem.startsWith(u8, resolved, root));
    // `std.fs.path.resolve` emits native separators (backslashes on Windows),
    // so the leaf assertion must be separator-native too; the POSIX-style
    // inputs above stay legal because `resolveWindows` tokenizes on both.
    try std.testing.expect(std.mem.endsWith(u8, resolved, "sub" ++ std.fs.path.sep_str ++ "file.txt"));

    // A `.`-carrying path inside the workspace is normalized, not rejected.
    const dotted = try sanitizePath(io, ".//sub/./file.txt", root);
    defer std.heap.page_allocator.free(dotted);
    try std.testing.expectEqualStrings(resolved, dotted);
}

test "sanitizePath accepts a case-variant in-workspace path and restates the workspace casing (#845)" {
    if (!os.is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    // Drive-letter and directory casing: NTFS/Win32 treat these as the same
    // directory, so they are in-workspace. The result carries the cwd's
    // spelling, whatever the caller wrote.
    for ([_][3][]const u8{
        .{ "C:\\repo", "c:\\REPO\\src\\main.zig", "C:\\repo\\src\\main.zig" },
        .{ "c:\\repo", "C:\\repo\\src\\main.zig", "c:\\repo\\src\\main.zig" },
        .{ "C:\\repo", "sub\\..\\..\\REPO\\src", "C:\\repo\\src" },
        .{ "C:\\repo", "C:/REPO/src", "C:\\repo\\src" },
    }) |row| {
        const resolved = try sanitizePath(io, row[1], row[0]);
        defer std.heap.page_allocator.free(resolved);
        try std.testing.expectEqualStrings(row[2], resolved);
    }

    // Exact and drive-root cwds: the boundary check must not reject the root's
    // own children (the separator after a bare root sits at `cwd.len - 1`).
    const at_root = try sanitizePath(io, "x\\y", "C:\\");
    defer std.heap.page_allocator.free(at_root);
    try std.testing.expectEqualStrings("C:\\x\\y", at_root);
    const itself = try sanitizePath(io, ".", "C:\\repo");
    defer std.heap.page_allocator.free(itself);
    try std.testing.expectEqualStrings("C:\\repo", itself);
}

test "sanitizePath fails closed on case-fold near-misses (#845)" {
    if (!os.is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    // Sibling-prefix escapes keep failing whatever their casing.
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "..\\Repo2\\x", "C:\\repo"));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "C:\\REPO\\..\\repo-other\\x", "C:\\repo"));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "D:\\repo\\x", "C:\\repo"));

    // Accepted only on identity, never on a looser match: an 8.3 short name or
    // a non-ASCII case variant is not folded, so it is refused rather than
    // guessed at. Both spell the same directory on NTFS; callers that need
    // them should pass the long form.
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "..\\REPO~1\\x", "C:\\repo"));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "C:\\R\u{00c9}PO\\x", "C:\\repo"));
}

test "sanitizePath keeps the boundary byte-exact on POSIX (#845)" {
    if (os.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "/REPO/src", "/repo"));
    try std.testing.expectError(error.PathTraversal, sanitizePath(io, "../repo2/x", "/repo"));
    const at_root = try sanitizePath(io, "x/y", "/");
    defer std.heap.page_allocator.free(at_root);
    try std.testing.expectEqualStrings("/x/y", at_root);
}

test "isNormalizedAbsolute distinguishes already-resolved forms" {
    if (os.is_windows) return error.SkipZigTest;
    try std.testing.expect(isNormalizedAbsolute("/a/b"));
    try std.testing.expect(isNormalizedAbsolute("/"));
    try std.testing.expect(!isNormalizedAbsolute("a/b")); // relative
    try std.testing.expect(!isNormalizedAbsolute("/a//b")); // repeated separator
    try std.testing.expect(!isNormalizedAbsolute("/a/b/")); // trailing separator
    try std.testing.expect(!isNormalizedAbsolute("/a/./b"));
    try std.testing.expect(!isNormalizedAbsolute("/a/../b"));
}
