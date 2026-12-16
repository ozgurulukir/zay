//! System clipboard integration for Zay.
//!
//! Provides cross-platform copy and paste functionality:
//!   - Copying uses OSC 52 terminal escape sequences as the primary mechanism
//!     (works seamlessly over SSH, tmux, kitty, alacritty, wezterm, iTerm2,
//!     foot, Windows Terminal) with native OS utility fallback (`wl-copy`,
//!     `xclip`, `xsel`, `pbcopy`, or the `pwsh` backend's `Set-Clipboard`
//!     cmdlet on Windows).
//!   - Pasting queries OS system clipboard tools (`wl-paste`, `xclip`, `xsel`,
//!     `pbpaste`, or the `pwsh` backend's `Get-Clipboard` cmdlet on Windows)
//!     and processes terminal bracketed paste events.

const std = @import("std");
const builtin = @import("builtin");
const bash = @import("tools/bash_exec.zig");
const pwsh_exec = @import("tools/pwsh_exec.zig");
const capture_sink = @import("tools/capture_sink.zig");
const platform = @import("platform");

const assert = std.debug.assert;
const log = std.log.scoped(.clipboard);

// Maximum bytes allowed for clipboard copy/paste (10 MB sanity limit).
pub const max_clipboard_bytes: usize = 10 * 1024 * 1024;

/// Clipboard helpers are interactive: a missing or hung OS utility must not
/// stall the TUI event loop for the shell tools' 30 s default.
pub const clipboard_timeout_seconds: u32 = 2;

/// OSC 52 payload cap. Terminals accept roughly 64-100 KB; base64-encoding the
/// full 10 MB clipboard (~13 MB) risks a short write that drops the BEL
/// terminator and leaves the terminal in an unterminated OSC state. The native
/// OS copy still receives the full text.
pub const osc52_text_max: usize = 64 * 1024;

fn clipboardTimeout() std.Io.Timeout {
    return bash.timeoutFromSeconds(clipboard_timeout_seconds);
}

pub const CopyResult = struct {
    /// Bytes actually delivered to at least one clipboard backend.
    copied_bytes: usize,
    /// True when the original text exceeded the backend that received it.
    truncated: bool,
    /// Cap of the backend that received the bytes, for an accurate notice.
    limit_bytes: usize,

    /// Notice suffix describing what was dropped. The OSC 52 cap only matters
    /// when the native clipboard write failed (e.g. headless SSH): otherwise
    /// the full text still reached the OS clipboard and OSC 52 is a bonus.
    pub fn truncationNote(self: CopyResult) []const u8 {
        if (!self.truncated) return "";
        if (self.copied_bytes == 0) return " (clipboard unavailable)";
        return if (self.limit_bytes == osc52_text_max)
            " (truncated at 64 KB OSC 52 limit)"
        else
            " (truncated at 10 MB limit)";
    }
};

/// Pure combination of the two backend outcomes. Kept separate so the
/// reporting logic is testable without spawning OS clipboard helpers.
fn makeCopyResult(text_len: usize, send_len: usize, osc_len: usize, native_ok: bool) CopyResult {
    const copied: usize = if (native_ok) send_len else osc_len;
    return .{
        .copied_bytes = copied,
        .truncated = text_len > copied,
        .limit_bytes = if (native_ok) max_clipboard_bytes else osc52_text_max,
    };
}

/// Copy `text` to the system clipboard.
///
/// Sends an OSC 52 sequence to the terminal and attempts to invoke native
/// OS clipboard tools (`wl-copy`, `xclip`, `pbcopy`, etc.) so external
/// desktop applications also receive the text.
pub fn copyToClipboard(gpa: std.mem.Allocator, io: std.Io, text: []const u8) CopyResult {
    if (text.len == 0) return .{ .copied_bytes = 0, .truncated = false, .limit_bytes = max_clipboard_bytes };
    const send_len = @min(text.len, max_clipboard_bytes);
    const slice = text[0..send_len];

    // 1. Terminal OSC 52 escape sequence (capped, returns source bytes sent).
    const osc_len = sendOsc52(gpa, slice) orelse 0;

    // 2. Native OS clipboard command (full slice, reports success).
    const native_ok = copyToOsClipboard(gpa, io, slice);

    return makeCopyResult(text.len, send_len, osc_len, native_ok);
}

/// Read text from the system clipboard using OS clipboard tools.
/// Caller owns the returned memory slice. Returns `null` if clipboard reading
/// is unavailable or empty.
pub fn readFromClipboard(gpa: std.mem.Allocator, io: std.Io) ?[]u8 {
    return readFromOsClipboard(gpa, io);
}

// ---------------------------------------------------------------------------
// OSC 52 Terminal Escape Sequence
// ---------------------------------------------------------------------------

const osc52_prefix = "\x1b]52;c;";
const osc52_suffix = "\x07";

/// Build a capped OSC 52 sequence. Kept separate from the fd write so the
/// encoding/cap behavior is unit-testable.
fn buildOsc52(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const Encoder = std.base64.standard.Encoder;
    const slice = text[0..@min(text.len, osc52_text_max)];
    const b64_len = Encoder.calcSize(slice.len);
    const buf = try gpa.alloc(u8, osc52_prefix.len + b64_len + osc52_suffix.len);
    errdefer gpa.free(buf);

    @memcpy(buf[0..osc52_prefix.len], osc52_prefix);
    _ = Encoder.encode(buf[osc52_prefix.len .. osc52_prefix.len + b64_len], slice);
    buf[buf.len - osc52_suffix.len] = 0x07; // BEL terminator
    return buf;
}

/// Send OSC 52 sequence to stdout (`\x1b]52;c;<base64>\x07`).
/// Returns the number of source bytes actually encoded, or null on OOM.
fn sendOsc52(gpa: std.mem.Allocator, text: []const u8) ?usize {
    const buf = buildOsc52(gpa, text) catch return null;
    defer gpa.free(buf);
    platform.writeToFd(1, buf);
    return @min(text.len, osc52_text_max);
}

// ---------------------------------------------------------------------------
// Native OS Clipboard Execution via the platform shell executor
// (pwsh cmdlets on Windows, bash elsewhere)
// ---------------------------------------------------------------------------

/// The exec layer that runs OS-clipboard commands on this platform.
/// Windows uses the native PowerShell backend (`pwsh_exec`) — clipboard
/// commands are PowerShell cmdlets, and `bash` may resolve to the WSL
/// launcher stub on hosts where Git lives outside the standard install dir.
/// POSIX/macOS keep the bash executor (pbpaste/wl-*/xclip/xsel are POSIX
/// shell commands).
const clipboard_exec = if (builtin.os.tag == .windows) pwsh_exec else bash;

/// Windows has exactly one clipboard command per direction, so a non-zero
/// exit is always a real failure worth a toast. POSIX/macOS chain
/// intentional fallbacks (wl-* → xclip → xsel): a missing first-choice tool
/// exits 127 — an expected miss, kept at `log.debug` to avoid toast spam.
const warn_on_failure = builtin.os.tag == .windows;

/// Exit-code failure where it is a real failure (Windows: single command, no
/// fallback) vs an expected POSIX fallback miss.
fn logClipboardFailure(kind: []const u8, code: u8, cmd: []const u8) void {
    if (warn_on_failure) {
        log.warn("clipboard: {s} command failed (exit {d}): {s}", .{ kind, code, cmd });
    } else {
        log.debug("clipboard: {s} fallback miss (exit {d}): {s}", .{ kind, code, cmd });
    }
}

/// Windows clipboard commands, run INSIDE the pwsh exec process
/// (`pwsh_exec`): no `powershell.exe -Command` wrapper (it would re-spawn a
/// child pwsh) and no bash (may resolve to the WSL launcher stub). POSIX and
/// macOS command strings stay inline in the callers — their fallback chains
/// (wl → xclip → xsel) are load-bearing and must not be collapsed.
fn windowsReadCommand() []const u8 {
    return "Get-Clipboard";
}

fn windowsWriteCommand() []const u8 {
    // Pipeline binding, NOT `-Value $input`: under `-File`, `$input` is an
    // IEnumerator, and `Set-Clipboard -Value $input` binds it through
    // `[string[]]$input`, coercing a multi-line copy to ONE space-joined string.
    // The pipeline enumerates it element-by-element, preserving newlines.
    return "$input | Set-Clipboard";
}

fn isWayland() bool {
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) return false;
    return std.c.getenv("WAYLAND_DISPLAY") != null;
}

fn copyToOsClipboard(gpa: std.mem.Allocator, io: std.Io, text: []const u8) bool {
    return switch (builtin.os.tag) {
        .macos => execWithStdin(gpa, io, "pbcopy", text),
        .windows => execWithStdin(gpa, io, windowsWriteCommand(), text),
        else => blk: {
            // Linux / BSD / POSIX — check Wayland (wl-copy) then X11 (xclip / xsel).
            if (isWayland()) {
                if (execWithStdin(gpa, io, "wl-copy", text)) break :blk true;
            }
            if (execWithStdin(gpa, io, "xclip -selection clipboard", text)) break :blk true;
            break :blk execWithStdin(gpa, io, "xsel --clipboard --input", text);
        },
    };
}

fn readFromOsClipboard(gpa: std.mem.Allocator, io: std.Io) ?[]u8 {
    return switch (builtin.os.tag) {
        .macos => runCaptureStdout(gpa, io, "pbpaste"),
        .windows => runCaptureStdout(gpa, io, windowsReadCommand()),
        else => blk: {
            if (isWayland()) {
                if (runCaptureStdout(gpa, io, "wl-paste -n")) |res| break :blk res;
            }
            if (runCaptureStdout(gpa, io, "xclip -selection clipboard -o")) |res| break :blk res;
            break :blk runCaptureStdout(gpa, io, "xsel --clipboard --output");
        },
    };
}

/// Whether a clipboard write helper needs the daemon-safe exec path.
///
/// Linux/BSD helpers (`xclip`, `wl-copy`, `xsel`) fork a selection daemon that
/// inherits stdout/stderr; the generic run path's bounded group teardown would
/// kill that daemon and clear the selection, so they need `runClipboardWrite`,
/// which discards those pipes and reaps only the direct child.
///
/// macOS `pbcopy` and Windows `Set-Clipboard` do NOT fork such a daemon — they
/// exit promptly — so they take the bounded `runWithOptions` path instead. That
/// path is also required for correctness on macOS: the daemon-safe path's
/// child-exit probe is Linux-only (`childExitedBounded` returns true at once
/// elsewhere), so routing macOS through it drops the write timeout entirely
/// and blocks forever on a hung `pbcopy`.
fn clipboardWriteNeedsDaemonPath(comptime tag: std.Target.Os.Tag) bool {
    return switch (tag) {
        .macos, .windows => false,
        else => true,
    };
}

fn execWithStdin(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8, stdin_data: []const u8) bool {
    const timeout = clipboardTimeout();
    if (comptime !clipboardWriteNeedsDaemonPath(builtin.os.tag)) {
        // macOS/Windows: no selection daemon to preserve, so the bounded run
        // path keeps a hung helper under the clipboard timeout (see helper
        // comment above). `clipboard_exec` is pwsh on Windows, bash on macOS;
        // both share the same RunOptions shape.
        var result = clipboard_exec.runWithOptions(gpa, io, .{
            .cwd = ".",
            .command = cmd,
            .stdin = stdin_data,
            .timeout = timeout,
        }) catch |err| {
            log.warn("clipboard: executor failed to spawn {s} ({s})", .{ cmd, @errorName(err) });
            return false;
        };
        defer result.deinit(gpa);
        if (result.code != 0) {
            logClipboardFailure("write", result.code, cmd);
            return false;
        }
        return true;
    }
    // Linux/BSD: xclip/wl-copy fork a daemon that inherits stdout/stderr. Use
    // the dedicated path that discards those pipes and leaves the daemon alive.
    const code = bash.runClipboardWrite(io, ".", cmd, stdin_data, timeout) catch |err| {
        log.warn("clipboard: executor failed to spawn {s} ({s})", .{ cmd, @errorName(err) });
        return false;
    };
    if (code != 0) {
        logClipboardFailure("write", code, cmd);
        return false;
    }
    return true;
}

fn runCaptureStdout(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8) ?[]u8 {
    var result = clipboard_exec.runWithOptions(gpa, io, .{
        .cwd = ".",
        .command = cmd,
        .timeout = clipboardTimeout(),
        .stdout_bytes_limit = capture_sink.clipboard_stdout_bytes_limit,
    }) catch |err| {
        log.warn("clipboard: executor failed to spawn {s} ({s})", .{ cmd, @errorName(err) });
        return null;
    };
    defer result.deinit(gpa);
    if (result.code != 0) {
        logClipboardFailure("read", result.code, cmd);
        return null;
    }
    if (result.stdout.len == 0) return null; // benign: empty clipboard — no warn
    return gpa.dupe(u8, result.stdout) catch null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "base64 encoding for OSC 52 helper" {
    const gpa = std.testing.allocator;
    const sample = "Hello Zay Clipboard!";
    const Encoder = std.base64.standard.Encoder;
    const b64_len = Encoder.calcSize(sample.len);
    const buf = try gpa.alloc(u8, b64_len);
    defer gpa.free(buf);
    _ = Encoder.encode(buf, sample);

    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(buf);
    const decoded_buf = try gpa.alloc(u8, decoded_len);
    defer gpa.free(decoded_buf);
    try std.base64.standard.Decoder.decode(decoded_buf, buf);

    try std.testing.expectEqualStrings(sample, decoded_buf);
}

test "windows clipboard commands are bare PowerShell cmdlets" {
    // Platform-independent: the helpers are constants, testable everywhere.
    try std.testing.expectEqualStrings("Get-Clipboard", windowsReadCommand());
    try std.testing.expectEqualStrings("$input | Set-Clipboard", windowsWriteCommand());
    // No shell wrapper, no WSL-stub-exposed bash.
    try std.testing.expect(std.mem.indexOf(u8, windowsReadCommand(), "bash") == null);
    try std.testing.expect(std.mem.indexOf(u8, windowsWriteCommand(), "powershell.exe") == null);
}

test "windows clipboard executor is the pwsh exec layer" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expect(clipboard_exec == pwsh_exec);
}

test "posix/macOS clipboard executor stays bash" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expect(clipboard_exec == bash);
}

test "clipboard executors keep an identical exec contract" {
    // Coercion-based pin. Do NOT use `@TypeOf(a) != @TypeOf(b)` here: both
    // run/runWithStdin return INFERRED error sets (`!Result`), and Zig 0.16
    // compares two distinct functions' inferred-error-set types as unequal
    // regardless of structural identity — the check would be true on every
    // platform and hard-break `zig build test`. Coercion to an explicit
    // `anyerror!Result` fn pointer is the correct pin: it fails to compile
    // if either signature (param order/types or error set) diverges.
    // Parameter types verified against pwsh_exec.zig:66/76 and
    // bash_exec.zig:41/56 (gpa, io, cwd, command[, stdin]).
    const ExecFn = *const fn (std.mem.Allocator, std.Io, []const u8, []const u8) anyerror!bash.Result;
    const ExecStdinFn = *const fn (std.mem.Allocator, std.Io, []const u8, []const u8, []const u8) anyerror!bash.Result;
    comptime {
        // Legitimately true today (both alias capture_sink.Result) — keep as
        // a guard against a future per-module Result split.
        if (bash.Result != pwsh_exec.Result) @compileError("clipboard exec Result types diverged — clipboard needs an adapter");
        _ = @as(ExecFn, &pwsh_exec.run);
        _ = @as(ExecFn, &bash.run);
        _ = @as(ExecStdinFn, &pwsh_exec.runWithStdin);
        _ = @as(ExecStdinFn, &bash.runWithStdin);
    }
}

test "clipboard timeout is tightly bounded below the shell default" {
    // Regression for #856 findings 1 & 2: the 30 s shell default let a hung
    // helper — or xclip's pipe-holding daemon — block the UI event loop.
    try std.testing.expect(clipboard_timeout_seconds > 0);
    try std.testing.expect(clipboard_timeout_seconds <= 2);
    try std.testing.expect(clipboard_timeout_seconds < bash.timeout_seconds_default);
}

test "macOS and Windows clipboard writes use the bounded exec path" {
    // Regression: the daemon-safe path's child-exit probe is Linux-only, so
    // routing macOS through it dropped the write timeout and hung on pbcopy.
    try std.testing.expect(!clipboardWriteNeedsDaemonPath(.macos));
    try std.testing.expect(!clipboardWriteNeedsDaemonPath(.windows));
    try std.testing.expect(clipboardWriteNeedsDaemonPath(.linux));
    try std.testing.expect(clipboardWriteNeedsDaemonPath(.freebsd));
    try std.testing.expect(clipboardWriteNeedsDaemonPath(.netbsd));
    try std.testing.expect(clipboardWriteNeedsDaemonPath(.openbsd));
    try std.testing.expect(clipboardWriteNeedsDaemonPath(.dragonfly));
}

test "OSC 52 encoding caps the payload and keeps the BEL terminator" {
    const gpa = std.testing.allocator;
    const Encoder = std.base64.standard.Encoder;

    // Small text: full round-trip through prefix/base64/BEL.
    const small = "Hello Zay Clipboard!";
    const small_buf = try buildOsc52(gpa, small);
    defer gpa.free(small_buf);
    try std.testing.expect(std.mem.startsWith(u8, small_buf, osc52_prefix));
    try std.testing.expectEqual(@as(u8, 0x07), small_buf[small_buf.len - osc52_suffix.len]);
    const small_b64 = small_buf[osc52_prefix.len .. small_buf.len - osc52_suffix.len];
    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(small_b64);
    const dec = try gpa.alloc(u8, dec_len);
    defer gpa.free(dec);
    try std.base64.standard.Decoder.decode(dec, small_b64);
    try std.testing.expectEqualStrings(small, dec);

    // Oversized text: capped to osc52_text_max, never the full 10 MB (~13 MB
    // of base64). The BEL terminator is still present.
    const huge = try gpa.alloc(u8, max_clipboard_bytes);
    defer gpa.free(huge);
    @memset(huge, 'A');
    const capped = try buildOsc52(gpa, huge);
    defer gpa.free(capped);
    const expected_b64 = Encoder.calcSize(osc52_text_max);
    try std.testing.expectEqual(osc52_prefix.len + expected_b64 + osc52_suffix.len, capped.len);
    try std.testing.expect(capped.len < 100 * 1024); // terminals accept ~64-100 KB
    try std.testing.expectEqual(@as(u8, 0x07), capped[capped.len - osc52_suffix.len]);
}

test "clipboard read limit aligns with the 10 MB clipboard contract" {
    // Regression for #856 finding 4: a 512 KB drain limit rejected larger
    // clipboards as StreamTooLong, so paste silently appeared empty.
    try std.testing.expect(capture_sink.clipboard_stdout_bytes_limit >= max_clipboard_bytes);
    // The default shell/plugin bound must stay small so broad output still
    // narrows; only clipboard reads opt into the larger limit.
    try std.testing.expect(capture_sink.stdout_bytes_limit < capture_sink.clipboard_stdout_bytes_limit);
}

test "copy result reports the OSC 52 cap when the native clipboard is unavailable" {
    // Regression for #856: capping OSC 52 at 64 KB while reporting the full
    // 10 MB copy silently lost data on headless sessions (no xclip/wl-copy).
    const two_mb = 2 * 1024 * 1024;

    const capped = makeCopyResult(two_mb, two_mb, osc52_text_max, false);
    try std.testing.expectEqual(osc52_text_max, capped.copied_bytes);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqualStrings(" (truncated at 64 KB OSC 52 limit)", capped.truncationNote());

    // Native success: the full text is in the OS clipboard, so the OSC 52
    // convenience copy being capped is not a truncation for the user.
    const native = makeCopyResult(two_mb, two_mb, osc52_text_max, true);
    try std.testing.expectEqual(two_mb, native.copied_bytes);
    try std.testing.expect(!native.truncated);
    try std.testing.expectEqualStrings("", native.truncationNote());

    const none = makeCopyResult(1024, 1024, 0, false);
    try std.testing.expectEqual(@as(usize, 0), none.copied_bytes);
    try std.testing.expectEqualStrings(" (clipboard unavailable)", none.truncationNote());

    const huge = makeCopyResult(max_clipboard_bytes + 1, max_clipboard_bytes, osc52_text_max, true);
    try std.testing.expect(huge.truncated);
    try std.testing.expectEqualStrings(" (truncated at 10 MB limit)", huge.truncationNote());
}
