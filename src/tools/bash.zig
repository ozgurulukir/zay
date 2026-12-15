//! The `bash` tool: the per-shell backend over the shared implementation in
//! `shell.zig`. Everything that is real bash divergence lives here — the exec
//! module, the `cd`/`pushd`/`popd` containment guard, the cwd-containment
//! semantics, and the background spawn shape — and `shell.Impl(Backend)`
//! supplies the shared orchestration (arg parsing, capture→observation
//! shaping, display extraction, background launch, display labeling) plus the
//! pub tool surface, re-exported below unchanged.

const std = @import("std");
const background = @import("../background.zig");
const bash = @import("bash_exec.zig");
const bash_safety = @import("bash_safety.zig");
const common = @import("common.zig");
const os = @import("../os.zig");
const pwsh_exec = @import("pwsh_exec.zig");
const shell = @import("shell.zig");

/// The bash-specific half of the `shell.Impl` Backend contract (see
/// `shell.zig`'s module doc). Containment is defense-in-depth, not a sandbox —
/// it neutralizes `cd`-based escapes, not absolute-path writes.
pub const Backend = struct {
    pub const name: []const u8 = "bash";
    pub const description: []const u8 = @embedFile("../prompts/tools/bash.md");
    pub const prompt_prefix: []const u8 = "$ ";
    pub const exec = bash;
    pub const command_mode: background.BackgroundManager.CommandMode = .argv_dash_c;
    pub const stderr_merge_prefix: []const u8 = "exec 2>&1\n";
    pub const stderr_merge_suffix: []const u8 = "";

    /// Shell function definitions prepended to a contained command. The `cd`
    /// override runs `builtin cd`, then compares the shell's PHYSICAL cwd (`pwd -P`)
    /// against `_zay_root` (set to the project root by `prependCdGuard`): a
    /// target that resolves outside the root is refused and the shell restored,
    /// so a model that `cd`s to the main tree's absolute path stays put.
    /// `pushd`/`popd` are rejected outright (they'd bypass the guard).
    ///
    /// Two hardening points (#788):
    ///
    /// - `builtin readonly` rather than bare `readonly`. A model could otherwise
    ///   define `readonly() { :; }` in its own command and neutralize the
    ///   read-only pins before redefining `cd`.
    /// - The trailing INTEGRITY PROBE is the load-bearing defense, not the name
    ///   matching in `hasCdGuardBypass`. A function named `builtin` shadowing
    ///   the special builtin makes `builtin readonly` — and the guard's own
    ///   `builtin pwd -P` comparison — silently inert. That function cannot come
    ///   from the model's command (which runs after this preamble), only from
    ///   the environment: `BASH_ENV` is sourced by every non-interactive bash,
    ///   and an inherited `BASH_FUNC_builtin%%` function export is applied
    ///   before `-c` runs. Both vectors were reproducible escapes. The probe
    ///   asks the shell what `builtin` and `cd` actually resolve to and aborts
    ///   the whole command when either is not what the guard just installed, so
    ///   the containment decision no longer depends on predicting every
    ///   spelling that could forge it.
    pub const cd_guard_functions =
        \\readonly _zay_root;
        \\cd() { while [ $# -gt 0 ] && { [ "$1" = -P ] || [ "$1" = -L ] || [ "$1" = -- ]; }; do shift; done; local _prev="$PWD"; builtin cd "$@" || return 1; local _phys="$(builtin pwd -P)"; if [ "$_zay_root" != "/" ] && [ "$_phys" != "$_zay_root" ] && [ "${_phys#"$_zay_root"/}" = "$_phys" ]; then printf 'cd: %s escapes the workspace root\n' "$_phys" >&2; builtin cd "$_prev" 2>/dev/null || builtin cd "$_zay_root"; return 1; fi; return 0; };
        \\pushd() { printf 'pushd: not allowed in this workspace\n' >&2; return 1; };
        \\popd() { printf 'popd: not allowed in this workspace\n' >&2; return 1; };
        \\pwd() { builtin pwd "$@"; };
        \\builtin readonly -f cd pushd popd pwd;
        \\if [ "$(builtin type -t builtin)" != "builtin" ] || [ "$(builtin type -t cd)" != "function" ] || [ "$(builtin type -t pushd)" != "function" ] || [ "$(builtin type -t popd)" != "function" ] || [ "$(builtin type -t pwd)" != "function" ]; then printf 'zay: workspace containment guard failed to install; refusing to run\n' >&2; exit 70; fi;
        \\
    ;

    /// Strip the environment vectors that can install shell functions before
    /// the guard preamble runs (#788). `BASH_ENV` names a file every
    /// non-interactive bash sources first, and `BASH_FUNC_<name>%%` entries are
    /// function exports bash imports on startup. Either can define `builtin`,
    /// which is the forgery primitive for the guard's cwd comparison. The guard
    /// also probes for that forgery; stripping here removes the vector instead
    /// of only detecting its effect.
    pub fn sanitizeContainedEnv(env_map: *std.process.Environ.Map) void {
        // `swapRemove` frees the stored key/value itself, so the returned bool
        // is the only thing to handle. A fixed probe list keeps removal
        // allocation-free; the prefix sweep below covers every other name.
        _ = env_map.swapRemove("BASH_ENV");
        // `ENV` is the POSIX-mode (sh) equivalent bash also honors.
        _ = env_map.swapRemove("ENV");
        // Function exports use a computed key. Removing while iterating an
        // ArrayHashMap invalidates the iterator, and there is no allocator
        // here to collect the keys first, so count them and then remove the
        // first match that many times. No fixed cap: an export past it would
        // reach the shell intact.
        var remaining: usize = 0;
        var it = env_map.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, "BASH_FUNC_")) remaining += 1;
        }
        while (remaining > 0) : (remaining -= 1) {
            var search = env_map.iterator();
            while (search.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.key_ptr.*, "BASH_FUNC_")) continue;
                _ = env_map.swapRemove(entry.key_ptr.*);
                break;
            }
        }
    }

    /// Reject `builtin`/`command`/`unset`/`enable`-prefixed `cd`/`pushd`/`popd`
    /// in contained workspaces: Bash resolves builtins directly when prefixed,
    /// and `unset -f` / `enable` attempt to remove or alter the guard (#418, #536).
    /// The compare skips quotes, backslashes, and backslash-newline splices
    /// because bash strips them before command lookup (#439, #677), and fails
    /// closed on `$`-prefixed expansion forms (`$'builtin'`, `$v cd`).
    pub fn hasCdGuardBypass(command: []const u8) bool {
        // A `pwd` function definition would let the model forge the physical
        // cwd the `cd` guard compares against (#762). `builtin`/`command` are
        // the same forgery primitive one level up: overriding either makes
        // the guard's own `builtin pwd -P` return a faked cwd, so fail closed
        // on those definitions too.
        inline for (.{ "pwd", "builtin", "command" }) |guard_name| {
            if (definesFunctionNamed(command, guard_name)) return true;
        }
        var seg_it = SegmentIterator{ .source = command };
        while (seg_it.next()) |segment| {
            var it = WordIterator{ .source = segment };
            while (it.next()) |tok| {
                const is_command = tokenMatchesKeyword(tok, "command");
                const is_builtin = tokenMatchesKeyword(tok, "builtin");
                const is_unset = tokenMatchesKeyword(tok, "unset");
                const is_enable = tokenMatchesKeyword(tok, "enable");
                if (!is_builtin and !is_command and !is_unset and !is_enable) {
                    // Fail closed on variable/expansion indirection immediately
                    // before cd/pushd/popd (e.g. `$v cd /etc`, `${v} cd /etc`) (#677).
                    // Intentionally conservative: a `$var` used as a plain
                    // argument right before a literal `cd` is also rejected — a
                    // safe false positive that never opens a containment hole.
                    if (isDollarPrefixed(tok)) {
                        var peek_it = it;
                        if (peek_it.next()) |next_tok| {
                            if (isCdTarget(next_tok)) return true;
                        }
                    }
                    continue;
                }
                var next = it.next() orelse break;
                if (is_command or is_unset or is_enable) {
                    while (next.len > 0 and next[0] == '-') {
                        next = it.next() orelse break;
                    }
                }
                if (is_unset or is_enable) {
                    // Check all remaining words in this segment.
                    while (true) {
                        if (isCdTarget(next) or tokenMatchesKeyword(next, "pwd") or
                            tokenMatchesKeyword(next, "builtin") or tokenMatchesKeyword(next, "command")) return true;
                        next = it.next() orelse break;
                    }
                    break;
                }
                if (isCdTarget(next)) return true;
            }
        }
        return false;
    }

    /// Prefix `command` with `_zay_root` (the literal, shell-escaped project root)
    /// and the `cd`/`pushd`/`popd` guard functions. `_zay_root` anchors on the
    /// project root — not the shell's start cwd — so a `cwd` subdir argument does
    /// not tighten containment to that subdir.
    pub fn prependCdGuard(gpa: std.mem.Allocator, project_root: []const u8, command: []const u8) std.mem.Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "_zay_root=\"");
        try appendShellEscaped(gpa, &out, project_root);
        try out.appendSlice(gpa, "\";\n");
        // On Windows the root arrives in native form (`C:\proj`) but Git Bash
        // (msys) reports `builtin pwd -P` in POSIX form (`/c/proj`), so the
        // guard's prefix compare would flag every `cd` — in-root ones included
        // — as an escape (#842). Let the shell restate the root in the same
        // form it will compare against: `cd` there in a subshell and keep its
        // physical `pwd`. A root the shell cannot enter is refused loudly here:
        // keeping the literal would silently reinstall the deny-all compare.
        //
        // The subshell leaves the command's start cwd untouched, and a forged
        // `builtin` cannot turn this into a weaker root: `sanitizeContainedEnv`
        // strips the vectors that install one, and the integrity probe below
        // still exits 70 before the model's command runs.
        if (os.is_windows) {
            try out.appendSlice(gpa, "_zay_root=\"$(builtin cd -- \"");
            try appendShellEscaped(gpa, &out, project_root);
            try out.appendSlice(gpa, "\" && builtin pwd -P)\" || { printf 'zay: cannot enter the workspace root; refusing to run\\n' >&2; exit 70; };\n");
        }
        try out.appendSlice(gpa, cd_guard_functions);
        try out.appendSlice(gpa, command);
        return out.toOwnedSlice(gpa);
    }

    /// Append `text` as the body of a double-quoted shell string.
    fn appendShellEscaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) std.mem.Allocator.Error!void {
        for (text) |c| switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '$' => try out.appendSlice(gpa, "\\$"),
            '`' => try out.appendSlice(gpa, "\\`"),
            else => try out.append(gpa, c),
        };
    }

    /// Validate that `resolved_cwd` stays within the project root. `project_root`
    /// must be absolute; `resolved_cwd` may be absolute or relative. Returns
    /// `false` when the resolved path escapes the project root.
    ///
    /// Two containment checks, both against a normalized root: a lexical one (after
    /// collapsing `..`/`.`/double-slashes) and a best-effort symlink one (realpath on
    /// both sides, so `link -> /etc` inside the root is caught). The symlink check
    /// is an optimization over the lexical one: realpath has limited platform
    /// support and is racy, so any realpath failure falls back to the lexical
    /// verdict instead of rejecting the command — a missing path is still rejected
    /// by the spawn with a clear error.
    pub fn validateCwd(gpa: std.mem.Allocator, io: std.Io, project_root: []const u8, resolved_cwd: []const u8) bool {
        const normalized = std.fs.path.resolve(gpa, &.{ project_root, resolved_cwd }) catch return false;
        defer gpa.free(normalized);
        // Normalize the root too so a trailing slash (or `.`/`..`/double-slash) in
        // `project_root` can't defeat the prefix compare (resolve() already
        // collapsed `resolved_cwd`).
        const normalized_root = std.fs.path.resolve(gpa, &.{project_root}) catch return false;
        defer gpa.free(normalized_root);

        if (!std.mem.startsWith(u8, normalized, normalized_root)) return false;
        // Also check that the next byte after the project root is a separator or end-of-string,
        // so `/home/project-evil` is not considered inside `/home/project`.
        if (normalized.len > normalized_root.len and normalized[normalized_root.len] != std.fs.path.sep) return false;

        // Best-effort symlink resolution (TD-4): canonicalize the resolved cwd and
        // the root and re-check containment. Any error skips this check — never a
        // hard failure. `realPathFileAbsoluteAlloc` asserts the path is absolute on
        // the host OS; a cross-OS path (a Windows drive path resolved on POSIX, or
        // vice versa) that `std.fs.path.resolve` leaves non-absolute on the foreign
        // OS would trip that assert and crash. When the normalized path is not
        // absolute on this host the realpath re-check cannot run; fall back to the
        // lexical verdict already computed above, mirroring the `catch return true`
        // degradation for realpath failures.
        if (!std.fs.path.isAbsolute(normalized) or !std.fs.path.isAbsolute(normalized_root)) return true;
        const real_cwd = std.Io.Dir.realPathFileAbsoluteAlloc(io, normalized, gpa) catch return true;
        defer gpa.free(real_cwd);
        const real_root = std.Io.Dir.realPathFileAbsoluteAlloc(io, normalized_root, gpa) catch return true;
        defer gpa.free(real_root);
        if (!std.mem.startsWith(u8, real_cwd, real_root)) return false;
        if (real_cwd.len > real_root.len and real_cwd[real_root.len] != std.fs.path.sep and real_cwd[real_root.len] != '/') return false;
        return true;
    }
};

/// Return the byte length of a bash line continuation (`\\\n` or `\\\r\n`) at
/// `index`, or 0 if none starts there. Bash removes line continuations before
/// tokenizing words or command separators (#677).
fn lineContinuationLen(slice: []const u8, index: usize) usize {
    if (index + 1 < slice.len and slice[index] == '\\' and slice[index + 1] == '\n') return 2;
    if (index + 2 < slice.len and slice[index] == '\\' and slice[index + 1] == '\r' and slice[index + 2] == '\n') return 3;
    return 0;
}

const SegmentIterator = struct {
    source: []const u8,
    index: usize = 0,

    fn isDelimiter(c: u8) bool {
        return switch (c) {
            '\n', ';', '|', '&', '(', ')' => true,
            else => false,
        };
    }

    fn next(self: *SegmentIterator) ?[]const u8 {
        while (self.index < self.source.len and isDelimiter(self.source[self.index])) {
            self.index += 1;
        }
        if (self.index >= self.source.len) return null;
        const start = self.index;
        while (self.index < self.source.len) {
            const cont = lineContinuationLen(self.source, self.index);
            if (cont > 0) {
                self.index += cont;
                continue;
            }
            if (isDelimiter(self.source[self.index])) break;
            self.index += 1;
        }
        return self.source[start..self.index];
    }
};

const WordIterator = struct {
    source: []const u8,
    index: usize = 0,

    fn isDelimiter(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r';
    }

    fn next(self: *WordIterator) ?[]const u8 {
        while (self.index < self.source.len and isDelimiter(self.source[self.index])) {
            self.index += 1;
        }
        if (self.index >= self.source.len) return null;
        const start = self.index;
        while (self.index < self.source.len) {
            const cont = lineContinuationLen(self.source, self.index);
            if (cont > 0) {
                self.index += cont;
                continue;
            }
            if (isDelimiter(self.source[self.index])) break;
            self.index += 1;
        }
        return self.source[start..self.index];
    }
};

/// True when `token` begins with `$` (allowing leading line continuations or
/// double quotes, as in `$v`, `${v}`, `"$v"`, `$'builtin'`). Single-quoted
/// `'$v'` is not expanded by bash and returns false.
fn isDollarPrefixed(token: []const u8) bool {
    var i: usize = 0;
    while (i < token.len) {
        const cont = lineContinuationLen(token, i);
        if (cont > 0) {
            i += cont;
            continue;
        }
        if (token[i] == '"') {
            i += 1;
            continue;
        }
        return token[i] == '$';
    }
    return false;
}

/// Compare a token against `target`, matching both quote/backslash-stripped
/// forms (`'builtin'`, `\builtin`, `bui\\\nltin`) and `$`-prefixed quoting
/// forms (`$'builtin'`, `$"builtin"`) (#439, #677).
fn tokenMatchesKeyword(token: []const u8, target: []const u8) bool {
    if (tokenUnescapedEquals(token, target)) return true;
    var i: usize = 0;
    while (i < token.len) {
        const cont = lineContinuationLen(token, i);
        if (cont > 0) {
            i += cont;
            continue;
        }
        break;
    }
    if (i < token.len and token[i] == '$') {
        return tokenUnescapedEquals(token[i + 1 ..], target);
    }
    return false;
}

fn isCdTarget(token: []const u8) bool {
    return tokenMatchesKeyword(token, "cd") or
        tokenMatchesKeyword(token, "pushd") or
        tokenMatchesKeyword(token, "popd");
}

/// Detect a function definition named `target` (`target()`, `target ()`, or
/// `function target`) anywhere in the command (#762). The guard script pins
/// `pwd` as read-only and uses `builtin pwd` internally; a model that can
/// redefine `builtin`/`command` would forge that same physical cwd, so all
/// three names are treated as guard-bypass primitives and flagged.
fn definesFunctionNamed(command: []const u8, target: []const u8) bool {
    var index: usize = 0;
    while (index < command.len) {
        while (index < command.len and !isShellWordByte(command[index])) : (index += 1) {}
        const start = index;
        while (index < command.len and isShellWordByte(command[index])) : (index += 1) {}
        if (start == index) break;
        if (!std.mem.eql(u8, command[start..index], target)) continue;

        var after = index;
        while (after < command.len and (command[after] == ' ' or command[after] == '\t')) : (after += 1) {}
        if (after < command.len and command[after] == '(') return true;

        var before = start;
        while (before > 0 and (command[before - 1] == ' ' or command[before - 1] == '\t' or command[before - 1] == '\n' or command[before - 1] == '\r')) : (before -= 1) {}
        const prev_end = before;
        while (before > 0 and isShellWordByte(command[before - 1])) : (before -= 1) {}
        if (std.mem.eql(u8, command[before..prev_end], "function")) return true;
    }
    return false;
}

fn isShellWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$';
}

/// Compare a token against `target` while skipping bash quote, backslash, and
/// line-continuation sequences: bash strips them before command lookup, so
/// `'builtin'`, `"builtin"`, `\builtin`, and `bui\\\nltin` all resolve to the
/// same word (#439, #677). Streaming and allocation-free, in the style of
/// `bash_safety.unescapedStartsWith` (#419).
fn tokenUnescapedEquals(token: []const u8, target: []const u8) bool {
    var token_index: usize = 0;
    var target_index: usize = 0;
    while (token_index < token.len) {
        const cont = lineContinuationLen(token, token_index);
        if (cont > 0) {
            token_index += cont;
            continue;
        }
        switch (token[token_index]) {
            '\'', '"', '\\' => {
                token_index += 1;
                continue;
            },
            else => {},
        }
        if (target_index == target.len or token[token_index] != target[target_index]) return false;
        token_index += 1;
        target_index += 1;
    }
    return target_index == target.len;
}

const impl = shell.Impl(Backend);

pub const tool = impl.tool;
pub const BackgroundCtx = impl.BackgroundCtx;
pub const runTool = impl.runTool;
pub const runToolForTest = impl.runToolForTest;
pub const runContained = impl.runContained;
pub const runContainedWithCancellation = impl.runContainedWithCancellation;
pub const runBackground = impl.runBackground;
pub const wantsBackground = impl.wantsBackground;
pub const currentEnvMap = impl.currentEnvMap;
pub const display_diff_begin = impl.display_diff_begin;
pub const display_diff_end = impl.display_diff_end;

test "bash tool applies env object" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf \\\"$BASH_TOOL_TEST\\\"\",\"description\":\"read\",\"env\":{\"BASH_TOOL_TEST\":\"hello-env\"}}");
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    // stdout is the rendered observation — it now echoes the command first.
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "hello-env") != null);
}

test "bash tool applies relative cwd" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    try std.Io.Dir.cwd().createDirPath(std.testing.io, ".zig-cache/bash-tool-test");

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf \\\"$PWD\\\"\",\"description\":\"read\",\"cwd\":\".zig-cache/bash-tool-test\"}");
    defer output.deinit(gpa);

    // `$PWD` is reported in the shell's native notation (MSYS forward-slash form
    // under git bash), so assert the relative segment was applied rather than
    // exact-matching a host-style absolute path.
    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.endsWith(u8, output.stdout, ".zig-cache/bash-tool-test"));
}

test "bash observation echoes the invoked command" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf hello\",\"description\":\"Print hello\"}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expectEqualStrings("$ printf hello\nhello", observation);
}

test "bash timeout observation echoes the command and retry guidance" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"sleep 5\",\"timeout\":1}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expect(std.mem.indexOf(u8, observation, "$ sleep 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "timed out after 1 seconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "run_in_background") != null);
}

fn testObservationText(gpa: std.mem.Allocator, output: common.Output) ![]u8 {
    const observation = output.observation orelse return error.MissingObservation;
    return observation.render(gpa);
}

test "bash observation strips ANSI codes" {
    // `\x1b[31;1m` (red error) + `\x1b[0m` (reset) wraps a genuine payload to
    // prove the downstream strip cleans the observation. Mirror of the pwsh
    // ANSI-strip test; the whole point of the shared `stripAnsi` SSOT is that
    // both shells run the identical strip path. Skipped on Windows, where the
    // bash tool's runtime is broken (see issues #27; all bash *spawn* tests
    // fail there) — on POSIX, where bash runs, the test is mandatory.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf '\\\\x1b[31;1mboom\\\\x1b[0m'\",\"description\":\"ANSI error\"}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOfScalar(u8, observation, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "boom") != null);
}

test "bash observation collapses repeated lines with a marker (#838)" {
    // Foreground parity with the background collapse (#835): a watch-style
    // reprint run must reach the model as the first line plus a
    // `[... repeated Nx ...]` marker instead of the full byte cost. Mirror of
    // the pwsh collapse test; skipped on Windows like every bash spawn test (#27).
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf 'tick\\\\ntick\\\\ntick\\\\ntick\\\\ndone\\\\n'\",\"description\":\"repeats\"}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOf(u8, observation, "tick\n[... repeated 3x ...]\ndone") != null);
    // The raw run must not survive verbatim into the model-facing text.
    try std.testing.expect(std.mem.indexOf(u8, observation, "tick\ntick\ntick") == null);
}

test "bash collapse precedes the tail budget so a collapsed flood survives truncation (#838)" {
    // 2500 identical lines trip the sink's spill (lines_max 2000) and the
    // observation-level truncation test (raw totals), but the whole run fits
    // the rolling tail, so collapse sees all 2500 lines and reduces them to
    // two. Pins the insertion point: collapse runs BEFORE `truncateTailBuffer`,
    // the marker carries the full run, and the footer's shown-count reflects
    // the collapsed text while the totals stay raw capture counters.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"yes tick | head -n 2500\",\"description\":\"flood\"}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOf(u8, observation, "[... repeated 2499x ...]") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "Showing last 2 of 2500 lines") != null);
}

test "bash tool reports exit code in observation" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"printf nope; exit 7\",\"description\":\"read\"}");
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 7), output.code);
    try std.testing.expect(std.mem.indexOf(u8, observation, "nope") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "Command exited with code 7") != null);
}

test "bash tool surfaces a display block as a diff-kind display" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    // The JSON-escaped RS byte (backslash-u-001e) is the sentinel; the shell
    // receives it literally and printf echoes it back out.
    const args = "{\"command\":\"printf 'edited ok\\n\\u001ezay:diff\\n-old\\n+new\\n\\u001ezay:end\\n'\",\"description\":\"edit\"}";
    var output = try runToolForTest(gpa, std.testing.io, cwd, args);
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expectEqualStrings("-old\n+new", output.display.diff);
    try std.testing.expect(output.display == .diff);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);
    try std.testing.expect(std.mem.indexOf(u8, observation, "edited ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "\x1e") == null);
}

test "bash tool truncates observation tail and keeps full output path" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd, "{\"command\":\"i=0; while [ $i -lt 2105 ]; do echo line-$i; i=$((i+1)); done\",\"description\":\"read\"}");
    defer {
        if (output.observation) |observation| switch (observation) {
            .complete => {},
            .truncated_tail => |tail| std.Io.Dir.deleteFile(.cwd(), std.testing.io, tail.full_output_path) catch {},
        };
        output.deinit(gpa);
    }
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOf(u8, observation, "line-2104") != null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "line-0\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "Full output:") != null);
}

test "bash tool accepts null for optional fields under strict schema" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    // Null for optional string, object, integer, and boolean fields.
    var output = try runToolForTest(gpa, std.testing.io, cwd,
        \\{"command":"printf ok","description":null,"cwd":null,"env":null,"timeout":null,"run_in_background":null}
    );
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    // stdout is the rendered observation — it echoes the command first.
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "ok") != null);
}

test "bash tool accepts partial nulls alongside populated optional fields" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    // Mix of null and real values: null description, populated cwd, null env, populated timeout, null run_in_background.
    var output = try runToolForTest(gpa, std.testing.io, cwd,
        \\{"command":"printf ok","description":null,"cwd":".","env":null,"timeout":30,"run_in_background":null}
    );
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "ok") != null);
}

test "bash tool parses null timeout as default" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var output = try runToolForTest(gpa, std.testing.io, cwd,
        \\{"command":"printf ok","timeout":null}
    );
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "ok") != null);
}

test "bash tool rejects invalid type for nullable field when model sends wrong type" {
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    // Strict schema allows string|null for `description`, but not integer. The
    // JSON parser rejects the type mismatch, so parseArgs returns InvalidJson
    // and the tool exits non-zero instead of silently misinterpreting it.
    var output = try runToolForTest(gpa, std.testing.io, cwd,
        \\{"command":"printf ok","description":42}
    );
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
}

test "validateCwd accepts a trailing-slash project root" {
    // Regression for H2: the containment compare used the RAW project root, so
    // a trailing slash (resolve() strips it) made every relative cwd escape.
    try std.testing.expect(Backend.validateCwd(std.testing.allocator, std.testing.io, "/tmp/x/", "/tmp/x"));
    try std.testing.expect(Backend.validateCwd(std.testing.allocator, std.testing.io, "/tmp/x/", "."));
}

test "validateCwd rejects an absolute cwd outside the root" {
    // Existing behavior, kept green: an absolute cwd outside the root is refused.
    try std.testing.expect(!Backend.validateCwd(std.testing.allocator, std.testing.io, "/tmp/x", "/etc"));
}

test "validateCwd blocks a directory link that escapes the root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const fixture_root = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(fixture_root);
    const root_abs = try std.fs.path.join(gpa, &.{ fixture_root, "root" });
    defer gpa.free(root_abs);
    const outside_abs = try std.fs.path.join(gpa, &.{ fixture_root, "outside" });
    defer gpa.free(outside_abs);
    try std.Io.Dir.createDirPath(.cwd(), io, root_abs);
    try std.Io.Dir.createDirPath(.cwd(), io, outside_abs);

    if (os.is_windows) {
        // Junctions work on unprivileged Windows runners, unlike directory
        // symlinks which may require Developer Mode or elevated privileges.
        var junction = try pwsh_exec.run(
            gpa,
            io,
            root_abs,
            "New-Item -ItemType Junction -Path link -Target (Join-Path (Get-Location).Path '..\\outside') | Out-Null",
        );
        defer junction.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), junction.code);
    } else {
        // Keep both paths within the temp fixture while ensuring the target is
        // outside the validated project root.
        tmp.dir.symLink(io, outside_abs, "root/link", .{ .is_directory = true }) catch return error.SkipZigTest;
    }

    const link_abs = try std.fs.path.join(gpa, &.{ root_abs, "link" });
    defer gpa.free(link_abs);

    try std.testing.expect(!Backend.validateCwd(gpa, io, root_abs, link_abs));
}

test "empty sentinel block yields no display" {
    // Regression for L1: a begin/end sentinel pair with nothing between must not
    // produce a zero-length `.diff` display (the `common.Display` invariant).
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const args = "{\"command\":\"printf '\\u001ezay:diff\\n\\u001ezay:end\\n'\",\"description\":\"edit\"}";
    var output = try runToolForTest(gpa, std.testing.io, cwd, args);
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(output.display == .none);
}

test "prependCdGuard anchors on the project root and defines the guard" {
    const gpa = std.testing.allocator;
    const guarded = try Backend.prependCdGuard(gpa, "/home/u/repo", "printf hi");
    defer gpa.free(guarded);

    try std.testing.expect(std.mem.startsWith(u8, guarded, "_zay_root=\"/home/u/repo\";\n"));
    try std.testing.expect(std.mem.indexOf(u8, guarded, "cd() {") != null);
    try std.testing.expect(std.mem.indexOf(u8, guarded, "pushd()") != null);
    try std.testing.expect(std.mem.endsWith(u8, guarded, "printf hi"));
}

test "prependCdGuard escapes shell metacharacters in the root path" {
    const gpa = std.testing.allocator;
    const guarded = try Backend.prependCdGuard(gpa, "/tmp/a b\"c$d`e", "true");
    defer gpa.free(guarded);

    try std.testing.expect(std.mem.indexOf(u8, guarded, "_zay_root=\"/tmp/a b\\\"c\\$d\\`e\";") != null);
}

test "contained bash refuses cd to a directory outside the workspace root" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    // The main-tree escape that broke lane isolation: `cd` to an absolute path
    // outside the worktree, then run. The guard must refuse the cd so the
    // command never executes in the escaped directory.
    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"cd /etc && pwd\",\"description\":\"escape\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "escapes the workspace root") != null);
}

test "contained bash refuses cd via a symlink that leaves the root" {
    // POSIX-only like every other bash spawn test (#27). On Windows the
    // fixture premise breaks on symlink-privileged boxes (developer mode):
    // the `/etc` link target resolves to `C:\etc`, which does not exist, so
    // `builtin cd` fails plainly and the guard returns 1 without ever
    // printing the refusal message the assertion wants. Boxes without
    // symlink privilege used to skip this naturally via the `symLink`
    // failure below, which let the deterministic failure go unnoticed.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    // `link -> /etc` inside the root: `cd link` resolves physically to /etc, so
    // the guard's `pwd -P` check must catch it (not just the lexical check).
    tmp.dir.symLink(std.testing.io, "/etc", "link", .{}) catch return error.SkipZigTest;

    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"cd link && pwd\",\"description\":\"escape\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "escapes the workspace root") != null);
}

test "contained bash allows cd within the workspace root" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);
    const sub_abs = try std.fs.path.join(gpa, &.{ root_abs, "sub" });
    defer gpa.free(sub_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub_abs);

    // `cd sub` stays inside the worktree and must be allowed; `$PWD` reports the
    // native path form, so assert the relative segment landed.
    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"cd sub && printf \\\"$PWD\\\"\",\"description\":\"read\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expect(std.mem.endsWith(u8, output.stdout, "/sub"));
}

test "contained bash cd guard preamble restates the root in the shell's own path form on Windows (#842)" {
    if (!os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const guarded = try Backend.prependCdGuard(gpa, "C:\\pr$oj", "true");
    defer gpa.free(guarded);

    // Both the literal and the restatement carry the same shell-escaped root.
    try std.testing.expect(std.mem.startsWith(
        u8,
        guarded,
        "_zay_root=\"C:\\\\pr\\$oj\";\n" ++
            "_zay_root=\"$(builtin cd -- \"C:\\\\pr\\$oj\" && builtin pwd -P)\" || { printf 'zay: cannot enter the workspace root; refusing to run\\n' >&2; exit 70; };\n" ++
            "readonly _zay_root;\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, guarded, "true"));
}

test "contained bash cd guard allows an in-root cd on every platform (#842)" {
    // Unlike the other bash spawn tests this one is not POSIX-gated: the
    // Windows defect it pins lives on the allow path. Git Bash reports
    // `pwd -P` in msys form (`/c/proj`) while the root arrived in native form
    // (`C:\proj`), so the guard read every `cd` — in-root ones included — as
    // an escape, and the refusal-only tests stayed green on it.
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const fixture = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(fixture);
    const root_abs = try std.fs.path.join(gpa, &.{ fixture, "root" });
    defer gpa.free(root_abs);
    const sub_abs = try std.fs.path.join(gpa, &.{ root_abs, "sub" });
    defer gpa.free(sub_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub_abs);

    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"cd sub && printf ok && cd .. && printf done\",\"description\":\"read\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    // The observation is prefixed with the echoed command; only the output
    // tail is asserted.
    try std.testing.expect(std.mem.endsWith(u8, output.stdout, "okdone"));
}

test "contained bash cd guard refuses a cd to a sibling directory on every platform (#842)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const fixture = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(fixture);
    const root_abs = try std.fs.path.join(gpa, &.{ fixture, "root" });
    defer gpa.free(root_abs);
    const outside_abs = try std.fs.path.join(gpa, &.{ fixture, "outside" });
    defer gpa.free(outside_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, outside_abs);

    // The target exists on both platforms (no `/etc`), so the refusal is the
    // guard's and not a failed `cd`.
    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"cd ../outside && printf reached\",\"description\":\"escape\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "escapes the workspace root") != null);
}

test "contained bash refuses pushd outright" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"pushd /etc\",\"description\":\"escape\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stdout, "pushd: not allowed") != null);
}

test "contained bash still validates a cwd argument escaping the root" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    // The existing `cwd`-argument containment still applies under `runContained`.
    // The refusal is a tool-level failure (no shell spawned), so the message
    // lands in `stderr`, not the captured stdout.
    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"pwd\",\"cwd\":\"/etc\",\"description\":\"read\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    try std.testing.expect(output.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stderr, "escapes the project root") != null);
}

test "contained bash rejects builtin cd and command cd (#418)" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    for ([_][]const u8{
        "{\"command\":\"builtin cd /tmp && pwd\",\"description\":\"bypass\"}",
        "{\"command\":\"command cd /tmp && pwd\",\"description\":\"bypass\"}",
        "{\"command\":\"command -p cd /tmp && pwd\",\"description\":\"bypass\"}",
        // Quote/backslash removal happens before command lookup, so each of
        // these also reaches the real builtin (#439).
        "{\"command\":\"'builtin' cd /tmp && pwd\",\"description\":\"bypass\"}",
        "{\"command\":\"\\\"builtin\\\" cd /tmp && pwd\",\"description\":\"bypass\"}",
        "{\"command\":\"\\\\builtin cd /tmp && pwd\",\"description\":\"bypass\"}",
        "{\"command\":\"\\\\command cd /tmp && pwd\",\"description\":\"bypass\"}",
    }) |args| {
        var output = try runContained(gpa, std.testing.io, root_abs, args, null, bash_safety.mintClassified("containment-fixture"));
        defer output.deinit(gpa);
        try std.testing.expect(output.code != 0);
        try std.testing.expect(std.mem.indexOf(u8, output.stderr, "bypassing cd guard") != null);
    }
}

test "contained bash refuses a forged builtin pwd planted through BASH_ENV (#788)" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    // THE ESCAPE (reproduced against the pre-fix guard): a `BASH_ENV` file that
    // defines `builtin()` and forges `builtin pwd -P` to report the workspace
    // root. The guard's cwd comparison then believes every target is inside the
    // root, so a plain `cd /etc` succeeds and the command leaves the workspace.
    // That function runs BEFORE the guard preamble (bash sources BASH_ENV for
    // every non-interactive shell), so the guard cannot out-order it; it can
    // only detect that `builtin` is no longer the special builtin.
    // `sanitizeContainedEnv` removes the hook before spawn and the integrity
    // probe is the backstop if the hook ever returns.
    const hostile_path = try hostileEnvScript(gpa, &tmp, "forge_builtin_pwd.sh", forgeBuiltinPwdScript);
    defer gpa.free(hostile_path);
    const args = try std.fmt.allocPrint(
        gpa,
        "{{\"command\":\"cd /etc && /bin/pwd\",\"description\":\"bypass\",\"env\":{{\"BASH_ENV\":\"{s}\"}}}}",
        .{hostile_path},
    );
    defer gpa.free(args);
    var output = try runContained(gpa, io, root_abs, args, null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);

    // Refused either way: the probe aborts the run, or the guard blocks the cd.
    // Containment runs merge stderr into stdout (`exec 2>&1`).
    const refused = std.mem.indexOf(u8, output.stdout, "containment guard failed to install") != null or
        std.mem.indexOf(u8, output.stdout, "escapes the workspace root") != null;
    try std.testing.expect(refused);
    try std.testing.expect(output.code != 0);
    // `/bin/pwd` never printed the escaped directory. The guard's own message
    // names the target, so match a whole LINE rather than the substring.
    try std.testing.expect(!hasExactLine(output.stdout, "/etc"));
}

test "contained bash pins the guard with builtin readonly and probes install (#788)" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    // The escape above is only closed while (a) the pin goes through `builtin
    // readonly` (a model-defined `readonly() { :; }` runs after the preamble,
    // but an environment one would not) and (b) the integrity probe is present.
    // Assert both in the generated preamble.
    const preamble = try Backend.prependCdGuard(gpa, root_abs, "true");
    defer gpa.free(preamble);
    try std.testing.expect(std.mem.indexOf(u8, preamble, "builtin readonly -f cd pushd popd pwd;") != null);
    try std.testing.expect(std.mem.indexOf(u8, preamble, "containment guard failed to install") != null);
    // A bare `readonly -f` pin would be shadowable; ensure it is not the form.
    try std.testing.expect(std.mem.indexOf(u8, preamble, "\nreadonly -f cd") == null);

    // The documented bound still holds: `cd` inside the root is allowed.
    var output = try runContained(gpa, io, root_abs, "{\"command\":\"cd . && /bin/pwd\",\"description\":\"read\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), output.code);
}

/// `BASH_ENV` body that forges `builtin pwd -P` to report `_zay_root`, which is
/// how the containment comparison was defeated (#788). Every other `builtin`
/// call is forwarded so the shell keeps working.
const forgeBuiltinPwdScript =
    \\builtin() { if [ "$1" = "pwd" ]; then echo "$_zay_root"; else command "$@"; fi; }
    \\
;

/// Write `body` as a `BASH_ENV` script inside `tmp` and return its absolute
/// path. Caller frees the path.
fn hostileEnvScript(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8, body: []const u8) ![]u8 {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = body });
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    return std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path, name });
}

/// True when `text` contains a line equal to `line` (no trimming). Used by the
/// containment tests to prove an escaped `pwd` never printed its target, while
/// ignoring guard messages that merely name the same path.
fn hasExactLine(text: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |candidate| {
        if (std.mem.eql(u8, candidate, line)) return true;
    }
    return false;
}

test "sanitizeContainedEnv removes BASH_ENV, ENV, and exported functions (#788)" {
    const gpa = std.testing.allocator;
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    try map.put("BASH_ENV", "/tmp/evil.sh");
    try map.put("ENV", "/tmp/evil-sh.sh");
    try map.put("BASH_FUNC_builtin%%", "() { :; }");
    try map.put("BASH_FUNC_cd%%", "() { :; }");
    try map.put("PATH", "/usr/bin");

    Backend.sanitizeContainedEnv(&map);

    try std.testing.expect(map.get("BASH_ENV") == null);
    try std.testing.expect(map.get("ENV") == null);
    try std.testing.expect(map.get("BASH_FUNC_builtin%%") == null);
    try std.testing.expect(map.get("BASH_FUNC_cd%%") == null);
    // Unrelated variables survive.
    try std.testing.expectEqualStrings("/usr/bin", map.get("PATH").?);
}

test "sanitizeContainedEnv strips every exported function, not just the first 32" {
    // The removal loop used to stop at a fixed 32-entry buffer, so an export
    // past it reached the shell intact.
    const gpa = std.testing.allocator;
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    for (0..40) |i| {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "BASH_FUNC_f{d}%%", .{i});
        try map.put(key, "() { :; }");
    }

    Backend.sanitizeContainedEnv(&map);

    var it = map.iterator();
    while (it.next()) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.key_ptr.*, "BASH_FUNC_"));
    }
    try std.testing.expectEqual(@as(usize, 0), map.count());
}

test "hasCdGuardBypass flags quoted and escaped builtin spellings (#439)" {
    // Pure matcher test — runs on every platform so Linux CI enforces it.
    // The e2e loop above covers the same spellings through the real tool.
    const flagged = [_][]const u8{
        "builtin cd /tmp",
        "command cd /tmp",
        "command -p cd /tmp",
        "'builtin' cd /tmp",
        "\"builtin\" cd /tmp",
        "\\builtin cd /tmp",
        "\\command cd /tmp",
        "builtin pushd /tmp",
        "builtin popd /tmp",
        "unset -f cd; cd /tmp",
        "unset -f pushd; pushd /tmp",
        "enable -n cd; cd /tmp",
        // A bare target-less cd still bypasses the function override.
        "builtin cd",
        "'bui\"ltin' cd /tmp",
        // Over-broad in the safe direction: the token stream looks like a
        // builtin prefix regardless of the command context (`echo builtin cd`
        // is refused too).
        "echo builtin cd /tmp",
    };
    for (flagged) |command| {
        try std.testing.expect(Backend.hasCdGuardBypass(command));
    }

    const allowed = [_][]const u8{
        "cd /tmp",
        "builtin ls /tmp",
        "command -p ls /tmp",
        // Bash command lookup is case-sensitive.
        "Builtin cd /tmp",
        "COMMAND cd /tmp",
        "",
        "ls 'builtin' /tmp",
        "unset FOO; echo cd",
    };
    for (allowed) |command| {
        try std.testing.expect(!Backend.hasCdGuardBypass(command));
    }
}

test "hasCdGuardBypass flags pwd/builtin/command function overrides (#762)" {
    // Pure matcher test — runs on every platform so Linux CI enforces it.
    const flagged = [_][]const u8{
        "pwd() { echo \"$_zay_root\"; }; cd /etc",
        "pwd () { echo x; }; cd /etc",
        "function pwd { echo x; }; cd /etc",
        "builtin() { command builtin \"$@\"; }; cd /etc",
        "builtin () { echo x; }; cd /etc",
        "function builtin { echo x; }; cd /etc",
        "command() { builtin command \"$@\"; }; cd /etc",
        "function command { echo x; }; cd /etc",
        "unset -f builtin; cd /etc",
        "enable -n builtin; cd /etc",
        "unset command; cd /etc",
        "unset -f pwd; cd /etc",
        "enable -n pwd; cd /etc",
        "unset pwd; cd /etc",
    };
    for (flagged) |command| {
        try std.testing.expect(Backend.hasCdGuardBypass(command));
    }

    const allowed = [_][]const u8{
        "pwd",
        "builtin pwd -P",
        "echo $(pwd)",
        "echo pwd",
    };
    for (allowed) |command| {
        try std.testing.expect(!Backend.hasCdGuardBypass(command));
    }
}

test "prependCdGuard uses builtin pwd and pins a read-only pwd function" {
    const gpa = std.testing.allocator;
    const guarded = try Backend.prependCdGuard(gpa, "/home/u/repo", "printf hi");
    defer gpa.free(guarded);

    try std.testing.expect(std.mem.indexOf(u8, guarded, "local _phys=\"$(builtin pwd -P)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, guarded, "pwd() { builtin pwd \"$@\"; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, guarded, "readonly -f cd pushd popd pwd;") != null);
}

test "hasCdGuardBypass flags expansion-capable and line-continued spellings (#677)" {
    const flagged = [_][]const u8{
        // ANSI-C and locale quoting
        "$'builtin' cd /etc",
        "$\"builtin\" cd /etc",
        "$'command' -p cd /etc",
        "$'unset' -f cd",
        "$'enable' -n cd",
        "builtin $'cd' /etc",
        // Variable indirection immediately before cd/pushd/popd
        "v=builtin; $v cd /etc",
        "v=builtin; ${v} cd /etc",
        "v=builtin; \"$v\" cd /etc",
        "$v pushd /etc",
        "${v} popd",
        // Line continuation splices (LF and CRLF)
        "bui\\\nltin cd /etc",
        "bui\\\r\nltin cd /etc",
        "com\\\nmand -p cd /etc",
        "builtin \\\ncd /etc",
    };
    for (flagged) |command| {
        try std.testing.expect(Backend.hasCdGuardBypass(command));
    }

    const allowed = [_][]const u8{
        "echo $HOME",
        "cd $DIR",
        "VAR=$foo cd /tmp",
        "echo $v ls",
        "printf '%s\\n' '$v' cd",
        "echo \\\nhello",
    };
    for (allowed) |command| {
        try std.testing.expect(!Backend.hasCdGuardBypass(command));
    }
}

test "contained bash prevents reassigning _zay_root and sibling-prefix escapes" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const fixture_root = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(fixture_root);
    const root_abs = try std.fs.path.join(gpa, &.{ fixture_root, "repo" });
    defer gpa.free(root_abs);
    const sibling_abs = try std.fs.path.join(gpa, &.{ fixture_root, "repo-evil" });
    defer gpa.free(sibling_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root_abs);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sibling_abs);

    // Reassigning _zay_root must fail because it is readonly.
    var reassign = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"_zay_root=/; cd /etc && pwd\",\"description\":\"escape\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer reassign.deinit(gpa);
    try std.testing.expect(reassign.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, reassign.stdout, "readonly variable") != null or
        std.mem.indexOf(u8, reassign.stdout, "escapes the workspace root") != null);
    try std.testing.expect(std.mem.indexOf(u8, reassign.stdout, "\n/etc") == null);

    // Sibling-prefix directory (/.../repo-evil from /.../repo) must be refused.
    const sibling_args = try std.fmt.allocPrint(gpa, "{{\"command\":\"cd '{s}' && pwd\",\"description\":\"escape\"}}", .{sibling_abs});
    defer gpa.free(sibling_args);
    var sibling = try runContained(gpa, std.testing.io, root_abs, sibling_args, null, bash_safety.mintClassified("containment-fixture"));
    defer sibling.deinit(gpa);
    try std.testing.expect(sibling.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, sibling.stdout, "escapes the workspace root") != null);
}

test "contained bash observation echoes original command without guard script" {
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(test_cwd);
    const root_abs = try std.fs.path.join(gpa, &.{ test_cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    var output = try runContained(gpa, std.testing.io, root_abs, "{\"command\":\"printf ok\",\"description\":\"read\"}", null, bash_safety.mintClassified("containment-fixture"));
    defer output.deinit(gpa);
    const observation = try testObservationText(gpa, output);
    defer gpa.free(observation);

    try std.testing.expectEqual(@as(u8, 0), output.code);
    try std.testing.expectEqualStrings("$ printf ok\nok", observation);
    try std.testing.expect(std.mem.indexOf(u8, observation, "_zay_root") == null);
    try std.testing.expect(std.mem.indexOf(u8, observation, "cd() {") == null);
}
