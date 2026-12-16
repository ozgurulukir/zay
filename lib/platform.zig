//! Portable platform abstractions. One place for OS-adaptive behavior
//! (clock, environment, raw fd writes) so the rest of the codebase stays
//! clean of `builtin.os.tag` switches.

const std = @import("std");
const builtin = @import("builtin");

/// Retry budget for a failed raw fd write. EINTR/transient failures need a
/// retry; a permanent error (EPIPE/EBADF) just burns a few cheap iterations.
const write_retry_max: usize = 16;

/// Write a chunk once and return bytes accepted (or <= 0 on failure).
const FdWriter = struct {
    fd: u2,

    fn writeOnce(self: @This(), chunk: []const u8) isize {
        if (builtin.os.tag == .windows) {
            // SAFETY: @ptrFromInt(2) produces a dangling pointer by design —
            // it must only be used for the pre-init stderr/stdout escape hatch
            // where fd_t is HANDLE but the C runtime's _write expects an int.
            return std.c.write(@ptrFromInt(self.fd), chunk.ptr, chunk.len);
        }
        return std.c.write(self.fd, chunk.ptr, chunk.len);
    }
};

/// Loop on short writes and retry interrupted ones until `buf` is fully
/// written or the retry budget is spent. Generic over the writer so the
/// partial-write/EINTR behavior is unit-testable without a real fd.
fn writeAllLoop(writer: anytype, buf: []const u8) void {
    var written: usize = 0;
    var retries: usize = 0;
    while (written < buf.len and retries < write_retry_max) {
        const rc = writer.writeOnce(buf[written..]);
        if (rc > 0) {
            written += @intCast(rc);
            retries = 0; // progress resets the budget
            continue;
        }
        // No progress: EINTR or a transient failure may clear on a retry; a
        // permanent one never will. Either way the bound prevents a spin.
        retries += 1;
    }
}

/// Write all raw bytes to a file descriptor (1 = stdout, 2 = stderr).
/// Works before the Io is set up (pre-init escape hatch). A single unchecked
/// `write` can accept only part of a buffer (PTYs, non-blocking fds), which
/// would silently drop the tail of an OSC 52 sequence — including its BEL
/// terminator — and leave the terminal stuck in an unterminated OSC state.
pub fn writeToFd(fd: u2, buf: []const u8) void {
    writeAllLoop(FdWriter{ .fd = fd }, buf);
}

/// Realtime clock in nanoseconds since Unix epoch.
/// Returns 0 if the clock is unavailable.
pub fn realtimeNowNs() i128 {
    if (builtin.os.tag == .windows) {
        var tv: std.c.timeval = undefined;
        if (std.c.gettimeofday(&tv, null) != 0) return 0;
        return @as(i128, tv.sec) * std.time.ns_per_s +
            @as(i128, tv.usec) * std.time.ns_per_us;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

/// Monotonic clock in nanoseconds (never goes backward).
/// Returns 0 if the clock is unavailable.
pub fn monotonicNowNs() i128 {
    if (builtin.os.tag == .windows) {
        // RtlQueryPerformanceCounter from ntdll gives high-resolution
        // monotonic ticks. Call RtlQueryPerformanceFrequency each time
        // (~20ns) instead of caching — the Lua instruction hook can run
        // on multiple threads, and a static cache is a data race.
        var freq: i64 = undefined;
        if (std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq) == .FALSE) return 0;
        var counter: i64 = undefined;
        if (std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter) == .FALSE) return 0;
        return @divTrunc(@as(i128, counter) * std.time.ns_per_s, @as(i128, freq));
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

/// Get the process environment as an Environ.Map.
/// On POSIX: reads from std.c.environ (null-safe via std.mem.span).
/// On Windows: uses the global block.
pub fn getEnvMap(gpa: std.mem.Allocator) !std.process.Environ.Map {
    if (builtin.os.tag == .windows) {
        return std.process.Environ.createMap(.{ .block = .global }, gpa);
    }
    const env_slice = std.mem.span(std.c.environ);
    return std.process.Environ.createMap(.{ .block = .{ .slice = env_slice } }, gpa);
}

// --- Tests ----------------------------------------------------------------

test "realtimeNowNs returns positive non-zero value" {
    const ns = realtimeNowNs();
    try std.testing.expect(ns > 0);
}

test "monotonicNowNs is non-decreasing across consecutive calls" {
    const a = monotonicNowNs();
    const b = monotonicNowNs();
    try std.testing.expect(b >= a);
}

test "getEnvMap contains PATH" {
    const allocator = std.testing.allocator;
    var map = try getEnvMap(allocator);
    defer map.deinit();
    try std.testing.expect(map.get("PATH") != null);
}

test "writeToFd does not crash writing to stderr" {
    const msg = "platform_test_ok\n";
    writeToFd(2, msg);
}

test "writeAllLoop writes every byte across short writes and EINTR retries" {
    // Models a PTY/non-blocking fd: at most 3 bytes accepted per call, with a
    // simulated EINTR (-1) on every third call. The loop must still deliver the
    // full buffer — including the trailing BEL — rather than dropping the tail.
    const FakeWriter = struct {
        sink: [64]u8 = undefined,
        written: usize = 0,
        call: usize = 0,

        fn writeOnce(self: *@This(), chunk: []const u8) isize {
            self.call += 1;
            if (self.call % 3 == 2) return -1; // simulated EINTR
            const n = @min(chunk.len, 3);
            if (n == 0) return 0;
            @memcpy(self.sink[self.written .. self.written + n], chunk[0..n]);
            self.written += n;
            return @intCast(n);
        }
    };

    const msg = "\x1b]52;c;QUJD\x07";
    var fake: FakeWriter = .{};
    writeAllLoop(&fake, msg);
    try std.testing.expectEqual(msg.len, fake.written);
    try std.testing.expectEqualStrings(msg, fake.sink[0..fake.written]);
}
