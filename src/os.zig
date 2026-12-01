//! The host operating system, resolved once at comptime. A single place for the
//! rest of the program to branch on (`is_windows`, `tag`) or label (`label`) the
//! OS, instead of reaching for `builtin.os.tag` — and re-deriving the human name —
//! in scattered spots.

const std = @import("std");
const builtin = @import("builtin");

const assert = std.debug.assert;

/// Host OS tag. Prefer this over `builtin.os.tag` so every OS check shares one source.
pub const tag = builtin.os.tag;

/// Whether the host is Windows — Zay's most common OS branch.
pub const is_windows = tag == .windows;

/// Human-facing OS name, e.g. for the system prompt's `${OS}` placeholder.
pub const label: []const u8 = switch (tag) {
    .windows => "Windows",
    .linux => "Linux",
    .macos => "macOS",
    .freebsd => "FreeBSD",
    .netbsd => "NetBSD",
    .openbsd => "OpenBSD",
    else => @tagName(tag),
};

/// Extract the exit code from a child process termination. Non-exit
/// terminations (signal, stop, unknown) map to 255 so callers always see a
/// u8. Shared by `vcs.zig` and `background.zig` — the single source of truth.
pub fn termCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |value| value,
        .signal, .stopped, .unknown => 255,
    };
}

/// Signal number if the child was terminated by a signal; null otherwise.
pub fn termSignal(term: std.process.Child.Term) ?u32 {
    return switch (term) {
        .signal => |sig| @intFromEnum(sig),
        .exited, .stopped, .unknown => null,
    };
}

/// Correct `File.flags.nonblocking` for a handle opened with
/// `Dir.OpenFileOptions{ .follow_symlinks = false }`.
///
/// Zig 0.16.0's Windows `openFile` pairs `OPEN_REPARSE_POINT` with
/// `.IO = .ASYNCHRONOUS` (std/Io/Threaded.zig `dirOpenFileWtf16`) but still
/// records the returned `File` as blocking. Every read then takes the
/// synchronous `NtReadFile` path, where an asynchronous handle legitimately
/// returns `STATUS_PENDING` — std treats that as unreachable: a panic in
/// Debug and undefined behavior in ReleaseFast, observed in the wild as
/// `error.ReadFailed` failing every remote plugin-store install at the
/// staged-manifest read. Setting the flag routes reads to std's APC-based
/// nonblocking path, which waits out PENDING. No-op on POSIX, where the
/// option only adds `O_NOFOLLOW`.
pub fn repairNoFollowFileFlags(file: *std.Io.File) void {
    if (is_windows) file.flags.nonblocking = true;
}

// The workaround above is keyed to the pinned 0.16.x std: a newer toolchain
// may fix the flag mislabeling by opening no-follow handles synchronously,
// which would turn this APC-path routing into a hang. Fail the build rather
// than let the workaround silently misapply — build.zig.zon's
// minimum_zig_version only gates older toolchains.
comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 16) {
        @compileError("Zig is not 0.16.x: re-audit os.repairNoFollowFileFlags against the new std Windows openFile path");
    }
}

/// Milliseconds `terminateChildBounded` waits after SIGTERM before escalating
/// to SIGKILL: long enough for graceful-shutdown handlers, short enough that a
/// stuck tool call feels interruptible.
pub const child_term_grace_ms: u64 = 5_000;

const child_term_poll_ms: u64 = 10;

/// Bounded teardown of a spawned child's process tree (POSIX): SIGTERM the
/// process group, poll for exit up to `grace_ms`, then SIGKILL the group.
///
/// NEVER reaps — signals and liveness polls only. The caller's existing
/// `child.wait`/`child.kill` stays the single reap point; a second reap panics
/// in std's `childWaitPosix` (ECHILD maps to `errnoBug`). Liveness uses
/// `waitid(NOHANG | NOWAIT)`, which observes an exit without consuming it:
/// `kill(pid, 0)` cannot distinguish a live child from an unreaped zombie and
/// would burn the whole grace on every instant-TERM death. The spawn must pass
/// `.pgid = 0` so the group signal reaches shell grandchildren; `kill(-pid)`
/// falling back to `kill(pid)` covers the window before the child ran
/// `setpgid` (the `background.terminateTreeSync` shape). No-op on Windows,
/// where the call site's `child.kill` is kernel-enforced and fast. Best-effort
/// by contract: no error escapes (this runs in defers during unwind).
pub fn terminateChildBounded(child: *std.process.Child, io: std.Io, grace_ms: u64) void {
    // Branch guard, not a comptime early return: docs/PATTERNS.md requires
    // POSIX syscalls (`std.posix.kill`) inside the untaken branch so the
    // Windows target never analyzes them.
    if (!is_windows) {
        const pid = child.id orelse return; // already reaped (the success path)
        assert(pid > 1); // never signal init or the reaper
        signalTree(pid, .TERM);
        if (awaitExit(io, pid, grace_ms)) return;
        signalTree(pid, .KILL);
    }
}

fn signalTree(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    // ESRCH means "already dead"; swallow it along with any other failure so
    // the escalation loop (and the caller's defer) can never panic.
    std.posix.kill(-pid, sig) catch {
        std.posix.kill(pid, sig) catch {};
    };
}

fn awaitExit(io: std.Io, pid: std.posix.pid_t, grace_ms: u64) bool {
    if (comptime tag != .linux) {
        // No portable zombie-aware liveness probe: the signal-0 trick does not
        // typecheck against libc's translated SIG enum (comptime_int is not a
        // SIG), and getpgid cannot distinguish exit either. Assume alive for
        // the full grace — the SIGKILL then settles it. Correct, just slower.
        io.sleep(.fromMilliseconds(@intCast(grace_ms)), .awake) catch {};
        return false;
    }
    var waited_ms: u64 = 0;
    while (true) {
        if (processExited(pid)) return true;
        if (waited_ms >= grace_ms) return false;
        const step_ms = @min(child_term_poll_ms, grace_ms - waited_ms);
        // A cancel landing inside the grace has already been consumed by the
        // aborted read upstream; treat it as "poll once more, then escalate"
        // so a defer can never be interrupted mid-teardown.
        io.sleep(.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
        waited_ms += step_ms;
    }
}

/// Exit check that leaves the reap to the caller. The kernel fills `siginfo`
/// only when the child is in a waitable state, so the pid field is pre-zeroed
/// to make the "no status" answer distinguishable; any waitid error (ECHILD
/// among them) is reported as exited — nothing is left to signal.
/// Linux only: `awaitExit` never probes on the other POSIX targets. Shared
/// with `capture_sink.childExitedBounded`'s post-EOF bounded wait (#440).
pub fn processExited(pid: std.posix.pid_t) bool {
    comptime assert(tag == .linux);
    var info: std.os.linux.siginfo_t = std.mem.zeroes(std.os.linux.siginfo_t);
    const rc = std.os.linux.waitid(
        .PID,
        pid,
        &info,
        std.os.linux.W.EXITED | std.os.linux.W.NOHANG | std.os.linux.W.NOWAIT,
        null,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return true;
    // The kernel fills `siginfo` (with the child's pid) only when the
    // child is in a waitable state — a zombie counts as exited here.
    return info.fields.common.first.piduid.pid != 0;
}

/// Windows Job Object configured with KILL_ON_JOB_CLOSE for a spawned child.
/// Returns a handle the caller must `terminateChildTree` (or `closeWin32Handle`)
/// later, or null when the kernel refused (child already exited, job limit
/// reached). POSIX: always null — POSIX teardown already reaches
/// grandchildren via process-group signals.
pub fn attachJobObjectKillOnClose(child: *const std.process.Child) ?std.os.windows.HANDLE {
    if (!is_windows) return null;
    const process_handle = child.id orelse return null;
    return createKillOnCloseJobForProcess(process_handle);
}

/// The shared Win32 Job-Object surface (#296): `os.zig` is the single FFI
/// declaration site for the kill-on-close containment contract. The attach
/// half is common to every containment site; teardown policy stays with the
/// caller (mcp/client.zig: silent-exit report; background.zig: taskkill
/// fallback) via `terminateWin32JobObject` / `closeWin32Handle`.
pub fn createKillOnCloseJobForProcess(process_handle: std.os.windows.HANDLE) ?std.os.windows.HANDLE {
    if (!is_windows) return null;
    const h = windows.CreateJobObjectW(null, null) orelse return null;
    var info: windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (windows.SetInformationJobObject(
        h,
        windows.JobObjectExtendedLimitInformation,
        &info,
        @sizeOf(windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    ) == 0) {
        _ = windows.CloseHandle(h);
        return null;
    }
    if (windows.AssignProcessToJobObject(h, process_handle) == 0) {
        _ = windows.CloseHandle(h);
        return null;
    }
    return h;
}

/// Terminate every process in the job (kill-on-close handle). Returns true
/// when the kernel accepted the termination. POSIX: always false.
pub fn terminateWin32JobObject(job_handle: std.os.windows.HANDLE, exit_code: u32) bool {
    if (!is_windows) return false;
    return windows.TerminateJobObject(job_handle, exit_code) != 0;
}

/// Close a Win32 kernel handle obtained from this module (e.g. a Job Object).
/// Returns true when the handle was closed. POSIX: always false.
pub fn closeWin32Handle(handle: std.os.windows.HANDLE) bool {
    if (!is_windows) return false;
    return windows.CloseHandle(handle) != 0;
}

/// Kill the whole process tree of a foreground capture child. On Windows,
/// terminates the Job Object (if one was attached) — the kernel kills every
/// process in the tree in one call, so a grandchild holding the stdout pipe
/// open cannot park `MultiReader.fill` past EOF (the ESC-interrupt hang the
/// POSIX group-signal path already avoids). POSIX: no-op — the caller's
/// `terminateChildBounded` handles the group there.
pub fn terminateChildTree(io: std.Io, child: *const std.process.Child, job_handle: ?std.os.windows.HANDLE) void {
    _ = io;
    if (!is_windows) return;
    if (job_handle) |h| {
        defer _ = windows.CloseHandle(h);
        if (child.id == null) return; // already reaped by `child.kill`
        _ = windows.TerminateJobObject(h, 1);
    }
}

/// Watch a child process for exit from OUTSIDE its owner: the owner keeps the
/// `std.process.Child` (and its handles); the watch answers, with a bound,
/// whether the process is gone. Test support for "no orphaned child"
/// assertions (#384): a regression that merely DROPS a child from a lifecycle
/// union — leaving the process itself running — must fail such a test, which
/// requires observing the process, not the struct that used to own it.
///
/// Platform support:
/// - Windows: duplicates the child's process handle; the duplicate stays
///   valid after the owner closes the original, and the kernel signals it
///   exactly when the process terminates.
/// - Linux: probes `processExited` (`waitid(NOHANG | NOWAIT)`), which
///   reports an already-reaped child (ECHILD) as exited.
/// - Other POSIX: no portable zombie-aware probe (see `awaitExit` above);
///   `init` returns null there so callers can skip just the death assertion.
pub const ChildExitWatch = struct {
    /// Whether this platform can observe a child's exit. Callers gate the
    /// death assertion on this instead of skipping whole tests.
    pub const supported = is_windows or tag == .linux;

    /// Windows: a duplicated process handle owned by the watch. Others: unused.
    process_handle: if (is_windows) std.os.windows.HANDLE else void,
    /// Linux: the child's pid. Others: unused.
    pid: if (is_windows) void else std.posix.pid_t,

    /// Snapshot `child`'s process identity. Null when there is nothing to
    /// watch — the child was never spawned (`id == null`) — or when the
    /// platform has no probe (`supported == false`).
    pub fn init(child: *const std.process.Child) ?ChildExitWatch {
        if (!supported) return null;
        const id = child.id orelse return null;
        if (is_windows) {
            var duplicate: std.os.windows.HANDLE = undefined;
            if (windows.DuplicateHandle(
                windows.GetCurrentProcess(),
                id,
                windows.GetCurrentProcess(),
                &duplicate,
                0,
                0, // FALSE — not inheritable
                windows.DUPLICATE_SAME_ACCESS,
            ) == 0) return null;
            return .{ .process_handle = duplicate, .pid = {} };
        } else {
            return .{ .process_handle = {}, .pid = id };
        }
    }

    /// True once the watched process has exited, waiting at most `timeout_ms`.
    /// Observing only — never signals or reaps the child. Call on supported
    /// platforms only (`init` returned a watch).
    pub fn awaitExit(self: *const ChildExitWatch, io: std.Io, timeout_ms: u32) bool {
        if (is_windows) {
            const timeout_100ns: std.os.windows.LARGE_INTEGER =
                -@divTrunc(@as(std.os.windows.LARGE_INTEGER, timeout_ms) * std.time.ns_per_ms, 100);
            switch (std.os.windows.ntdll.NtWaitForSingleObject(self.process_handle, .FALSE, &timeout_100ns)) {
                .WAIT_0 => return true,
                else => return false,
            }
        } else if (tag == .linux) {
            var waited_ms: u32 = 0;
            while (true) {
                if (processExited(self.pid)) return true;
                if (waited_ms >= timeout_ms) return false;
                const step_ms = @min(child_term_poll_ms, timeout_ms - waited_ms);
                io.sleep(.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
                waited_ms += step_ms;
            }
        } else {
            unreachable; // no probe on this platform — `init` returned null
        }
    }

    /// Release the duplicated handle (Windows). No-op elsewhere.
    pub fn deinit(self: *const ChildExitWatch) void {
        if (is_windows) _ = closeWin32Handle(self.process_handle);
    }
};

/// Spawn `bash -c <command>` in its own process group — the shape the shell
/// capture paths use — so the group-signal teardown in
/// `terminateChildBounded` reaches grandchildren. Caller reaps via
/// `child.wait`/`child.kill`.
fn spawnGrouped(command: []const u8) !std.process.Child {
    return std.process.spawn(std.testing.io, .{
        .argv = &.{ "/usr/bin/env", "bash", "-c", command },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = if (is_windows) null else 0,
    });
}

test "termCode converts Child.Term to u8 code" {
    try std.testing.expectEqual(@as(u8, 0), termCode(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(u8, 1), termCode(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(u8, 42), termCode(.{ .exited = 42 }));
    try std.testing.expectEqual(@as(u8, 255), termCode(.{ .exited = 255 }));

    try std.testing.expectEqual(@as(u8, 255), termCode(.{ .signal = @enumFromInt(9) }));
    try std.testing.expectEqual(@as(u8, 255), termCode(.{ .stopped = @enumFromInt(19) }));
    try std.testing.expectEqual(@as(u8, 255), termCode(.{ .unknown = 1 }));
}

test "terminateChildBounded escalates to SIGKILL when TERM is trapped" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try spawnGrouped("trap '' TERM; sleep 30");
    defer child.kill(io);
    assert(child.id != null);

    const start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    // A short grace keeps the test fast while still exercising both the
    // TERM-ignore window and the KILL escalation.
    terminateChildBounded(&child, io, 300);
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - start_ms;
    try std.testing.expect(elapsed_ms < 10_000);

    // The helper never reaps — the caller's kill does (and must succeed).
    _ = child.wait(io) catch {};
    try std.testing.expect(child.id == null);
}

test "terminateChildTree_isNoOp_onPosixPlatforms" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    // Arrange
    var child = try spawnGrouped("sleep 30");
    defer child.kill(io);

    // Act
    const job_handle = attachJobObjectKillOnClose(&child);
    terminateChildTree(io, &child, job_handle);
    terminateChildTree(io, &child, @ptrFromInt(0x12345678));

    // Assert
    try std.testing.expect(job_handle == null);
    try std.testing.expect(child.id != null);

    // Kill, do NOT wait: `wait` blocks until the child exits, and this child
    // is a 30 s sleep. `defer child.kill` alone would run only after a
    // blocking wait returned, parking the suite for the full sleep.
    // `Child.kill` reaps the child itself (it leaves `id == null`), so
    // there is nothing left to wait for.
    child.kill(io);
    try std.testing.expect(child.id == null);
}

test "attachJobObjectKillOnClose_returnsNull_onPosix" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try spawnGrouped("sleep 30");
    defer child.kill(io);

    const handle = attachJobObjectKillOnClose(&child);
    try std.testing.expect(handle == null);
}

test "attachJobObjectKillOnClose_returnsNull_whenChildIdIsNullOnWindows" {
    if (comptime !is_windows) return error.SkipZigTest;

    var mock_child: std.process.Child = undefined;
    mock_child.id = null;

    const handle = attachJobObjectKillOnClose(&mock_child);
    try std.testing.expect(handle == null);
}

test "attachJobObjectKillOnClose_attachesJobObject_whenChildIsValidOnWindows" {
    if (comptime !is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "cmd.exe", "/c", "ping", "127.0.0.1", "-n", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);

    const handle = attachJobObjectKillOnClose(&child);
    try std.testing.expect(handle != null);

    if (handle) |h| {
        _ = windows.CloseHandle(h);
    }
}

test "terminateChildTree_terminatesProcessTree_whenJobHandleProvidedOnWindows" {
    if (comptime !is_windows) return error.SkipZigTest;
    const io = std.testing.io;

    // Arrange & Act & Assert: Scenario A - Null job handle is a safe no-op
    {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", "ping", "127.0.0.1", "-n", "30" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);

        terminateChildTree(io, &child, null);
        try std.testing.expect(child.id != null);
    }

    // Arrange & Act & Assert: Scenario B - Valid job handle terminates process tree
    {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", "ping", "127.0.0.1", "-n", "30" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        const handle = attachJobObjectKillOnClose(&child);
        try std.testing.expect(handle != null);

        terminateChildTree(io, &child, handle);

        const term = try child.wait(io);
        try std.testing.expectEqual(@as(u8, 1), termCode(term));
        try std.testing.expect(child.id == null);
    }

    // Arrange & Act & Assert: Scenario C - Child already reaped (child.id == null) closes handle safely
    {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", "ping", "127.0.0.1", "-n", "30" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        const handle = attachJobObjectKillOnClose(&child);
        try std.testing.expect(handle != null);

        child.kill(io);
        try std.testing.expect(child.id == null);

        terminateChildTree(io, &child, handle);
    }
}

test "terminateChildBounded returns quickly when TERM kills instantly" {
    // Pins the Linux `waitid(NOWAIT)` fast path; the non-Linux POSIX fallback
    // is zombie-blind by design and pays the full grace here.
    if (is_windows or tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try spawnGrouped("sleep 30");
    defer child.kill(io);
    assert(child.id != null);

    const start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    // Full default grace: if the zombie-blind `kill(pid, 0)` poll ever
    // regresses in, this waits it out and fails the elapsed bound below.
    terminateChildBounded(&child, io, child_term_grace_ms);
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - start_ms;
    try std.testing.expect(elapsed_ms < child_term_grace_ms);

    _ = child.wait(io) catch {};
    try std.testing.expect(child.id == null);
}

/// A long-lived child for the watch tests: alive well past any test window.
fn spawnLongLived(io: std.Io) !std.process.Child {
    if (is_windows) {
        return std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", "ping", "127.0.0.1", "-n", "30" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }
    return spawnGrouped("sleep 30");
}

test "ChildExitWatch distinguishes a live child from an exited one" {
    // No probe on this platform — the death assertion is skipped, not vacuous.
    if (!ChildExitWatch.supported) return error.SkipZigTest;
    const io = std.testing.io;

    var child = try spawnLongLived(io);
    defer child.kill(io);

    var watch = ChildExitWatch.init(&child) orelse return error.NoChildToWatch;
    defer watch.deinit();

    // Negative space: a live child must NOT be reported as exited — otherwise
    // every orphan assertion would pass vacuously.
    try std.testing.expect(!watch.awaitExit(io, 150));

    // The owner tears the child down and closes its own handle.
    child.kill(io);
    try std.testing.expect(child.id == null);

    // The watch survives that teardown (duplicated handle / remembered pid)
    // and answers the death.
    try std.testing.expect(watch.awaitExit(io, 2_000));
}

test "ChildExitWatch.init returns null once the child is reaped" {
    const io = std.testing.io;

    var child = if (is_windows)
        try std.process.spawn(io, .{
            .argv = &.{ "cmd.exe", "/c", "echo", "done" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        })
    else
        try spawnGrouped("true");
    defer child.kill(io);

    child.kill(io);
    try std.testing.expect(child.id == null);

    // Nothing left to watch — and on probe-less platforms (no `supported`)
    // this is the null every init returns.
    try std.testing.expect(ChildExitWatch.init(&child) == null);
}

const windows = if (is_windows) struct {
    const BOOL = i32;
    const UINT = u32;
    extern "kernel32" fn SetConsoleOutputCP(wCodePageID: UINT) callconv(.winapi) BOOL;
    extern "kernel32" fn SetConsoleCP(wCodePageID: UINT) callconv(.winapi) BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) UINT;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) UINT;
    extern "kernel32" fn FlushConsoleInputBuffer(hConsoleInput: HANDLE) callconv(.winapi) BOOL;

    // Job Object surface (kill-on-close process trees). Single FFI declaration
    // site (#296); background.zig and mcp/client.zig consume it via the pub
    // wrappers above.
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = std.os.windows.DWORD;
    const LPVOID = ?*anyopaque;
    const LPCWSTR = [*:0]const u16;
    const SIZE_T = usize;
    const ULONG_PTR = usize;

    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x00002000;
    const JobObjectExtendedLimitInformation: DWORD = 9;

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64,
        WriteOperationCount: u64,
        OtherOperationCount: u64,
        ReadTransferCount: u64,
        WriteTransferCount: u64,
        OtherTransferCount: u64,
    };

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64,
        PerJobUserTimeLimit: i64,
        LimitFlags: DWORD,
        MinimumWorkingSetSize: SIZE_T,
        MaximumWorkingSetSize: SIZE_T,
        ActiveProcessLimit: DWORD,
        Affinity: ULONG_PTR,
        PriorityClass: DWORD,
        SchedulingClass: DWORD,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
        IoInfo: IO_COUNTERS,
        ProcessMemoryLimit: SIZE_T,
        JobMemoryLimit: SIZE_T,
        PeakProcessMemoryLimit: SIZE_T,
        PeakJobMemoryLimit: SIZE_T,
    };

    extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?LPCWSTR) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(
        hJob: HANDLE,
        JobObjectInformationClass: DWORD,
        lpJobObjectInformation: LPVOID,
        cbJobObjectInformationLength: DWORD,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn DuplicateHandle(
        hSourceProcessHandle: HANDLE,
        hSourceHandle: HANDLE,
        hTargetProcessHandle: HANDLE,
        lpTargetHandle: *HANDLE,
        dwDesiredAccess: DWORD,
        bInheritHandle: BOOL,
        dwOptions: DWORD,
    ) callconv(.winapi) BOOL;

    /// DuplicateHandle option: the new handle receives the same access rights
    /// as the source (a spawn's process handle already carries SYNCHRONIZE).
    const DUPLICATE_SAME_ACCESS: DWORD = 0x00000002;
} else struct {
    pub const HANDLE = std.os.windows.HANDLE;
    pub const DWORD = std.os.windows.DWORD;
    pub const BOOL = i32;
    pub const LPVOID = ?*anyopaque;
    pub const LPCWSTR = [*:0]const u16;
    pub const SIZE_T = usize;
    pub const ULONG_PTR = usize;
};
/// Ensure Windows console input/output codepage is set to UTF-8 (65001)
/// so Unicode characters render cleanly instead of falling back to legacy OEM codepages.
pub fn initConsoleUtf8() void {
    if (comptime is_windows) {
        _ = windows.SetConsoleOutputCP(65001);
        _ = windows.SetConsoleCP(65001);
    }
}

test "initConsoleUtf8_isNoOp_onPosixPlatforms" {
    if (is_windows) return error.SkipZigTest;

    // Act
    initConsoleUtf8();

    // Assert: should execute safely as a no-op on non-Windows platforms.
    try std.testing.expect(true);
}

test "initConsoleUtf8_setsConsoleCodepageToUtf8_onWindows" {
    if (comptime !is_windows) return error.SkipZigTest;

    // Arrange: capture original output and input code pages so we can restore them afterwards
    const orig_out_cp = windows.GetConsoleOutputCP();
    const orig_in_cp = windows.GetConsoleCP();
    defer {
        _ = windows.SetConsoleOutputCP(orig_out_cp);
        _ = windows.SetConsoleCP(orig_in_cp);
    }

    // Act
    initConsoleUtf8();

    // Assert: output and input code pages should now be set to UTF-8 (65001)
    try std.testing.expectEqual(@as(u32, 65001), windows.GetConsoleOutputCP());
    try std.testing.expectEqual(@as(u32, 65001), windows.GetConsoleCP());
}

/// Discard Win32 input records left over when the TUI exits on a key press.
/// Vaxis enables Win32 input mode so Windows can preserve key-release and
/// modifier information; a queued release otherwise reaches the shell as its
/// CSI-underscore encoding.
pub fn discardConsoleInput() void {
    if (comptime is_windows) {
        _ = windows.FlushConsoleInputBuffer(std.Io.File.stdin().handle);
    }
}
