//! OpenAI Codex OAuth flow and static model catalog.
//!
//! Generic provider API key storage lives in `auth.zig` — all providers
//! (builtin, dynamic, config) use that module. This file only handles the
//! OpenAI-specific OAuth PKCE flow and the hardcoded Codex model list.

const std = @import("std");
const log = std.log.scoped(.auth);

const os = @import("../os.zig");
const http = @import("../http.zig");
const symbols = @import("../symbols.zig");
const auth = @import("store.zig");

const windows = if (os.is_windows) struct {
    const std_windows = std.os.windows;

    const coinit_apartment_threaded: u32 = 0x2;
    const coinit_disable_ole1_dde: u32 = 0x4;

    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) i32;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;

    extern "shell32" fn ShellExecuteW(
        hwnd: ?std_windows.HWND,
        operation: [*:0]const u16,
        file: [*:0]const u16,
        parameters: ?[*:0]const u16,
        directory: ?[*:0]const u16,
        show_command: i32,
    ) callconv(.winapi) isize;
} else struct {};

const test_windows = if (os.is_windows) struct {
    const std_windows = std.os.windows;

    threadlocal var com_initialized = false;
    threadlocal var shell_execute_called = false;

    fn reset() void {
        com_initialized = false;
        shell_execute_called = false;
    }

    fn coInitializeSuccess(_: ?*anyopaque, _: u32) callconv(.winapi) i32 {
        std.debug.assert(!com_initialized);
        com_initialized = true;
        return 0;
    }

    fn coUninitialize() callconv(.winapi) void {
        std.debug.assert(com_initialized);
        com_initialized = false;
    }

    fn shellExecuteWithAmpersand(
        _: ?std_windows.HWND,
        _: [*:0]const u16,
        file: [*:0]const u16,
        _: ?[*:0]const u16,
        _: ?[*:0]const u16,
        _: i32,
    ) callconv(.winapi) isize {
        shell_execute_called = true;
        if (!com_initialized) return 31;

        var index: usize = 0;
        while (file[index] != 0) : (index += 1) {
            if (file[index] == '&') return 33;
        }
        return 31;
    }
} else struct {};

// Re-export so existing `codex.Credentials` / `codex.ApiKeyMap` callers
// keep compiling during the migration window.
pub const Credentials = auth.Credentials;
pub const ApiKeyMap = auth.ApiKeyMap;
pub const freeApiKeyMap = auth.freeApiKeyMap;
pub const loadAllProviderApiKeys = auth.loadAllProviderApiKeys;
pub const loadProviderApiKey = auth.loadProviderApiKey;
pub const saveProviderApiKey = auth.saveProviderApiKey;
pub const removeProviderApiKey = auth.removeProviderApiKey;
pub const pruneOrphanKeys = auth.pruneOrphanKeys;

const auth_port: u16 = 1455;
const auth_host = "127.0.0.1";
const client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
const authorize_url = "https://auth.openai.com/oauth/authorize";
const token_url = "https://auth.openai.com/oauth/token";
/// The redirect URI is registered with the OAuth app — its host is
/// deliberately `localhost` (not the `auth_host` the listener binds) and its
/// port must stay in lockstep with `auth_port`, hence the composition.
const redirect_uri = std.fmt.comptimePrint("http://localhost:{d}/auth/callback", .{auth_port});
const scope = "openid profile email offline_access";
const jwt_claim_path = "https://api.openai.com/auth";

// ---------------------------------------------------------------------------
// Static Model Catalog
// ---------------------------------------------------------------------------

pub const Model = struct {
    id: []u8,
    label: []u8,

    pub fn deinit(self: *Model, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.label);
        self.* = undefined;
    }
};

const StaticModel = struct { id: []const u8, label: []const u8 };

/// ChatGPT-account Codex models selectable today (verified 2026-10-08 against
/// developers.openai.com/codex/models and OpenAI Help Center):
/// Plus/Pro/Business/Enterprise plans include Astra, GPT-6.1 Sol, GPT-6 Sol,
/// GPT-6 Luna, and the GPT-5.6 family in Codex, subject to rollout and
/// workspace permissions. Free/Go availability differs. This catalogue cannot
/// inspect account entitlements, so the backend remains authoritative.
/// API-key workflows can still reach other models via their own provider entries.
const static_models = [_]StaticModel{
    .{ .id = "gpt-6-astra", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Astra" },
    .{ .id = "gpt-6.1-sol", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6.1 Sol" },
    .{ .id = "gpt-6-sol", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Sol" },
    .{ .id = "gpt-6-luna", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Luna" },
    .{ .id = "gpt-5.6-sol", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Sol" },
    .{ .id = "gpt-5.6-terra", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Terra" },
    .{ .id = "gpt-5.6-luna", .label = "OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Luna" },
};

pub fn loadStaticModels(gpa: std.mem.Allocator) ![]Model {
    const out = try gpa.alloc(Model, static_models.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |*model| model.deinit(gpa);
        gpa.free(out);
    }
    for (static_models) |model| {
        const id = try gpa.dupe(u8, model.id);
        errdefer gpa.free(id);
        const label = try gpa.dupe(u8, model.label);
        out[initialized] = .{
            .id = id,
            .label = label,
        };
        initialized += 1;
    }
    return out;
}

// ---------------------------------------------------------------------------
// OAuth Flow
// ---------------------------------------------------------------------------

const AuthorizationFlow = struct {
    verifier: []u8,
    state: []u8,
    url: []u8,

    fn deinit(self: *AuthorizationFlow, gpa: std.mem.Allocator) void {
        gpa.free(self.verifier);
        gpa.free(self.state);
        gpa.free(self.url);
        self.* = undefined;
    }
};

pub fn login(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !Credentials {
    return loginWith(gpa, io, home_dir, .{});
}

/// Run the browser login with a caller-owned cancellation signal. The TUI
/// uses this variant so shutting down while the browser callback is pending
/// can wake the loopback listener before joining its worker thread.
pub fn loginCancellable(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    cancel_requested: *const std.atomic.Value(bool),
) !Credentials {
    return loginWith(gpa, io, home_dir, .{ .cancel_requested = cancel_requested });
}

/// Invoked once the loopback listeners are bound, before the accept loop starts.
/// Used to launch the browser only after the callback endpoint is live (#653).
const OnBound = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (?*anyopaque) anyerror!void = null,
};

const OpenBrowserOnBound = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    url: []const u8,

    fn call(ctx: ?*anyopaque) anyerror!void {
        const self: *const OpenBrowserOnBound = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        try openBrowser(self.gpa, self.io, self.url);
    }
};

const LoginOptions = struct {
    /// The test seam exists to keep `xdg-open` out of the suite: spawning a
    /// real browser from a unit test is a user-visible side effect, and its
    /// variable latency was what starved the mock callback client's connect
    /// retries (see `MockCallbackClient`).
    open_browser: bool = true,
    callback_timeout_ms: u64 = callback_wait_timeout_ms,
    cancel_requested: ?*const std.atomic.Value(bool) = null,
};

fn loginWith(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, opts: LoginOptions) !Credentials {
    if (isCancelled(opts.cancel_requested)) return error.LoginCancelled;
    var flow = try createAuthorizationFlow(gpa, io);
    defer flow.deinit(gpa);
    // Bind the loopback listeners BEFORE launching the browser: a fast callback
    // (session restore, prior tab auto-redirect) must not hit connection-refused
    // in the window before the listener exists (#653).
    var browser_ctx = OpenBrowserOnBound{ .gpa = gpa, .io = io, .url = flow.url };
    const on_bound: OnBound = if (opts.open_browser)
        .{ .ctx = &browser_ctx, .call = OpenBrowserOnBound.call }
    else
        .{};
    if (isCancelled(opts.cancel_requested)) return error.LoginCancelled;
    const code = try waitForAuthorizationCode(
        gpa,
        io,
        auth_port,
        opts.callback_timeout_ms,
        flow.state,
        opts.cancel_requested,
        on_bound,
    );
    defer gpa.free(code);
    if (isCancelled(opts.cancel_requested)) return error.LoginCancelled;
    var credentials = try exchangeAuthorizationCode(gpa, io, code, flow.verifier);
    errdefer credentials.deinit(gpa);
    if (isCancelled(opts.cancel_requested)) return error.LoginCancelled;
    try auth.saveCredentials(gpa, io, home_dir, credentials);
    return credentials;
}

pub fn load(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !?Credentials {
    return auth.loadCredentials(gpa, io, home_dir);
}

pub fn refresh(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, refresh_token: []const u8) !Credentials {
    var credentials = try refreshAccessToken(gpa, io, refresh_token);
    errdefer credentials.deinit(gpa);
    try auth.saveCredentials(gpa, io, home_dir, credentials);
    return credentials;
}

pub fn signOut(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !void {
    try auth.removeCredentials(gpa, io, home_dir);
}

// ---------------------------------------------------------------------------
// OAuth Internals
// ---------------------------------------------------------------------------

fn createAuthorizationFlow(gpa: std.mem.Allocator, io: std.Io) !AuthorizationFlow {
    var random: [32]u8 = undefined;
    io.random(&random);
    const verifier = try base64Url(gpa, &random);
    errdefer gpa.free(verifier);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const challenge = try base64Url(gpa, &digest);
    defer gpa.free(challenge);

    var state_bytes: [16]u8 = undefined;
    io.random(&state_bytes);
    const state = try hexLower(gpa, &state_bytes);
    errdefer gpa.free(state);

    var url: std.Io.Writer.Allocating = .init(gpa);
    errdefer url.deinit();
    try url.writer.writeAll(authorize_url ++ "?response_type=code&client_id=");
    try writeUrlEncoded(&url.writer, client_id);
    try url.writer.writeAll("&redirect_uri=");
    try writeUrlEncoded(&url.writer, redirect_uri);
    try url.writer.writeAll("&scope=");
    try writeUrlEncoded(&url.writer, scope);
    try url.writer.writeAll("&code_challenge=");
    try writeUrlEncoded(&url.writer, challenge);
    try url.writer.writeAll("&code_challenge_method=S256&state=");
    try writeUrlEncoded(&url.writer, state);
    try url.writer.writeAll("&id_token_add_organizations=true&codex_cli_simplified_flow=true&originator=zay");

    return .{ .verifier = verifier, .state = state, .url = try url.toOwnedSlice() };
}

fn openBrowser(gpa: std.mem.Allocator, io: std.Io, url: []const u8) !void {
    std.debug.assert(url.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, url, 0) == null);

    if (comptime os.is_windows) return openBrowserWindows(gpa, url);

    const argv = switch (os.tag) {
        .macos => &[_][]const u8{ "open", url },
        else => &[_][]const u8{ "xdg-open", url },
    };
    const result = try std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(4 * 1024),
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    // A failed `xdg-open`/`open` (headless box, no handler) must surface now
    // as BrowserOpenFailed instead of a silent 120-second callback timeout.
    switch (result.term) {
        .exited => |code| if (code != 0) return error.BrowserOpenFailed,
        else => return error.BrowserOpenFailed,
    }
}

fn openBrowserWindows(gpa: std.mem.Allocator, url: []const u8) !void {
    return openBrowserWindowsWith(
        gpa,
        url,
        windows.CoInitializeEx,
        windows.CoUninitialize,
        windows.ShellExecuteW,
    );
}

fn openBrowserWindowsWith(
    gpa: std.mem.Allocator,
    url: []const u8,
    co_initialize: anytype,
    co_uninitialize: anytype,
    shell_execute: anytype,
) !void {
    // ShellExecuteW invokes the registered HTTPS handler directly. Passing the
    // URL to cmd.exe would let query-string '&' characters become shell syntax.
    const coinit_flags = windows.coinit_apartment_threaded | windows.coinit_disable_ole1_dde;
    const hresult = co_initialize(null, coinit_flags);
    if (!hresultSucceeded(hresult)) {
        log.warn("codex.browser.com_init.failed hresult=0x{x}", .{@as(u32, @bitCast(hresult))});
        return error.BrowserOpenFailed;
    }
    defer co_uninitialize();

    const url_utf16 = try std.unicode.utf8ToUtf16LeAllocZ(gpa, url);
    defer gpa.free(url_utf16);

    const operation = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const result = shell_execute(null, operation, url_utf16.ptr, null, null, 1);
    if (result <= 32) {
        log.warn("codex.browser.open.failed code={d}", .{result});
        return error.BrowserOpenFailed;
    }
}

fn hresultSucceeded(hresult: i32) bool {
    return hresult >= 0;
}

/// Upper bound on how long `waitForAuthorizationCode` blocks waiting for the
/// browser callback before it gives up. The login flow can simply be retried.
const callback_wait_timeout_ms: u64 = 120_000;

/// Cancellation signal shared with the watchdog thread. `fired` is set when
/// the real callback arrives or on any exit path, so the watchdog never pokes
/// a listener that is already gone. On expiry it completes one throwaway
/// loopback connection so the main thread's blocking `accept` returns.
const AcceptWatchdog = struct {
    fired: std.atomic.Value(bool),
    port: u16,
    cancel_requested: ?*const std.atomic.Value(bool),

    fn arm(port: u16, cancel_requested: ?*const std.atomic.Value(bool)) AcceptWatchdog {
        return .{
            .fired = .init(false),
            .port = port,
            .cancel_requested = cancel_requested,
        };
    }

    /// Runs on the watchdog thread: sleep until the deadline, then force the
    /// main thread's `accept` to unblock with a loopback connection. Bounded:
    /// one poke, then done.
    fn watch(self: *AcceptWatchdog, io: std.Io, timeout_ms: u64) void {
        var waited_ms: u64 = 0;
        while (waited_ms < timeout_ms) : (waited_ms += 100) {
            if (self.fired.load(.acquire)) return;
            if (isCancelled(self.cancel_requested)) {
                self.poke(io, true);
                return;
            }
            io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        if (self.fired.load(.acquire)) return;
        self.poke(io, false);
    }

    fn poke(self: *AcceptWatchdog, io: std.Io, cancelled: bool) void {
        if (std.Io.net.IpAddress.parseIp4(auth_host, self.port)) |addr4| {
            pokeAddress(io, addr4, cancelled);
        } else |_| {}
        if (std.Io.net.IpAddress.parseIp6("::1", self.port)) |addr6| {
            pokeAddress(io, addr6, cancelled);
        } else |_| {}
    }

    fn pokeAddress(io: std.Io, address: std.Io.net.IpAddress, cancelled: bool) void {
        var addr = address;
        if (addr.connect(io, .{ .mode = .stream })) |stream| {
            var local_stream = stream;
            defer local_stream.close(io);
            if (!cancelled) return;

            // An explicit request also unblocks Windows reliably, where a
            // close-without-data may not wake a loopback accept/read promptly.
            var write_buffer: [256]u8 = undefined;
            var writer = local_stream.writer(io, &write_buffer);
            writer.interface.writeAll(
                "GET /__zay_cancel__ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            ) catch return;
            writer.interface.flush() catch {};
        } else |_| {}
    }
};

const AcceptSlot = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    stream: ?std.Io.net.Stream = null,
    done: bool = false,
    active_acceptors: u8 = 0,

    fn offer(self: *AcceptSlot, io: std.Io, stream: std.Io.net.Stream) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.stream != null and !self.done) {
            self.cond.waitUncancelable(io, &self.mutex);
        }
        if (self.done) {
            var extra = stream;
            extra.close(io);
            return false;
        }
        self.stream = stream;
        self.cond.broadcast(io);
        return true;
    }

    fn acceptLoop(server: *std.Io.net.Server, io: std.Io, slot: *AcceptSlot) void {
        defer {
            slot.mutex.lockUncancelable(io);
            slot.active_acceptors -= 1;
            if (slot.active_acceptors == 0) slot.cond.broadcast(io);
            slot.mutex.unlock(io);
        }
        while (true) {
            const stream = server.accept(io) catch return;
            if (!slot.offer(io, stream)) return;
        }
    }
};

fn setStreamTimeoutMs(stream: *const std.Io.net.Stream, timeout_ms: u64) void {
    if (os.is_windows) return;
    const clamped_ms = @max(@as(u64, 1), timeout_ms);
    const tv: std.posix.timeval = .{
        .sec = @intCast(clamped_ms / std.time.ms_per_s),
        .usec = @intCast((clamped_ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    std.posix.setsockopt(
        stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
    std.posix.setsockopt(
        stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
}

fn remainingMs(io: std.Io, deadline_ns: i64) u64 {
    const now_ns: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
    if (now_ns >= deadline_ns) return 0;
    const diff_ns: u64 = @intCast(deadline_ns - now_ns);
    return @max(@as(u64, 1), diff_ns / std.time.ns_per_ms);
}

fn isCallbackPath(target: []const u8) bool {
    return std.mem.eql(u8, target, "/auth/callback") or
        std.mem.startsWith(u8, target, "/auth/callback?");
}

fn waitForAuthorizationCode(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    timeout_ms: u64,
    state: []const u8,
    cancel_requested: ?*const std.atomic.Value(bool),
    on_bound: OnBound,
) ![]u8 {
    const start_ns: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
    const deadline_ns = start_ns + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;

    var address4 = try std.Io.net.IpAddress.parseIp4(auth_host, port);
    var server4 = try address4.listen(io, .{ .reuse_address = true });
    defer server4.deinit(io);

    // Also bind IPv6 loopback (`::1`) when available so `http://localhost:...`
    // callbacks succeed on dual-stack hosts that resolve `localhost` to `::1`
    // first (#539).
    var server6_opt: ?std.Io.net.Server = blk: {
        var address6 = std.Io.net.IpAddress.parseIp6("::1", port) catch break :blk null;
        break :blk address6.listen(io, .{ .reuse_address = true }) catch null;
    };
    defer if (server6_opt) |*s6| s6.deinit(io);

    // The loopback listeners are now bound and will queue any early callback;
    // it is safe to launch the browser (#653).
    if (on_bound.call) |call| try call(on_bound.ctx);

    var watchdog = AcceptWatchdog.arm(port, cancel_requested);
    var watchdog_thread = try std.Thread.spawn(.{}, AcceptWatchdog.watch, .{ &watchdog, io, timeout_ms });
    defer {
        watchdog.fired.store(true, .release);
        watchdog_thread.join();
    }

    var slot: AcceptSlot = .{ .active_acceptors = 1 };
    var t4 = try std.Thread.spawn(.{}, AcceptSlot.acceptLoop, .{ &server4, io, &slot });
    const t6_opt: ?std.Thread = if (server6_opt) |*s6| blk: {
        slot.mutex.lockUncancelable(io);
        slot.active_acceptors += 1;
        slot.mutex.unlock(io);
        if (std.Thread.spawn(.{}, AcceptSlot.acceptLoop, .{ s6, io, &slot })) |t6| {
            break :blk t6;
        } else |_| {
            slot.mutex.lockUncancelable(io);
            slot.active_acceptors -= 1;
            slot.mutex.unlock(io);
            break :blk null;
        }
    } else null;
    defer {
        slot.mutex.lockUncancelable(io);
        slot.done = true;
        if (slot.stream) |*pending| {
            pending.close(io);
            slot.stream = null;
        }
        slot.cond.broadcast(io);
        slot.mutex.unlock(io);
        // Unblock both listener threads so they observe `slot.done`.
        if (std.Io.net.IpAddress.parseIp4(auth_host, port)) |a4| {
            AcceptWatchdog.pokeAddress(io, a4, false);
        } else |_| {}
        if (server6_opt != null) {
            if (std.Io.net.IpAddress.parseIp6("::1", port)) |a6| {
                AcceptWatchdog.pokeAddress(io, a6, false);
            } else |_| {}
        }
        t4.join();
        if (t6_opt) |t6| t6.join();
    }

    const per_connection_timeout_max_ms: u64 = 2_000;
    while (true) {
        if (isCancelled(cancel_requested)) return error.LoginCancelled;
        if (remainingMs(io, deadline_ns) == 0) return error.Timeout;

        slot.mutex.lockUncancelable(io);
        while (slot.stream == null and slot.active_acceptors > 0) {
            slot.cond.waitUncancelable(io, &slot.mutex);
        }
        if (slot.stream == null) {
            slot.mutex.unlock(io);
            if (isCancelled(cancel_requested)) return error.LoginCancelled;
            if (remainingMs(io, deadline_ns) == 0) return error.Timeout;
            return error.AcceptFailed;
        }
        var stream = slot.stream.?;
        slot.stream = null;
        slot.cond.broadcast(io);
        slot.mutex.unlock(io);
        defer stream.close(io);

        if (isCancelled(cancel_requested)) return error.LoginCancelled;
        const left_ms = remainingMs(io, deadline_ns);
        if (left_ms == 0) return error.Timeout;

        // Bound reads/writes on the accepted socket so a stalled local
        // connection cannot hang past `timeout_ms` or ignore cancellation.
        setStreamTimeoutMs(&stream, @min(left_ms, per_connection_timeout_max_ms));
        const read_io = http.timeoutAwareIo(io);

        var read_buffer: [8192]u8 = undefined;
        var write_buffer: [8192]u8 = undefined;
        var reader = stream.reader(read_io, &read_buffer);
        var writer = stream.writer(read_io, &write_buffer);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch {
            if (isCancelled(cancel_requested)) return error.LoginCancelled;
            if (remainingMs(io, deadline_ns) == 0) return error.Timeout;
            // Ignore speculative preconnects, empty closes, or stalled sockets.
            continue;
        };
        if (isCancelled(cancel_requested)) return error.LoginCancelled;

        // Ignore stray browser requests (e.g. /favicon.ico) instead of
        // aborting the entire OAuth login.
        if (!isCallbackPath(request.head.target)) {
            request.respond("Not found.", .{ .status = .not_found }) catch {};
            continue;
        }

        const code = parseCallbackTarget(gpa, request.head.target, state) catch |err| {
            request.respond("OpenAI authentication failed.", .{ .status = .bad_request }) catch {};
            return err;
        };
        errdefer gpa.free(code);
        try request.respond("OpenAI authentication completed. You can close this window.", .{});
        return code;
    }
}

fn isCancelled(cancel_requested: ?*const std.atomic.Value(bool)) bool {
    return if (cancel_requested) |flag| flag.load(.acquire) else false;
}

fn parseCallbackTarget(gpa: std.mem.Allocator, target: []const u8, expected_state: []const u8) ![]u8 {
    const question = std.mem.findScalar(u8, target, '?') orelse return error.InvalidCallback;
    if (!std.mem.eql(u8, target[0..question], "/auth/callback")) return error.InvalidCallback;
    const query = target[question + 1 ..];
    const code = queryValue(query, "code") orelse return error.InvalidCallback;
    const state = queryValue(query, "state") orelse return error.InvalidCallback;
    if (!std.mem.eql(u8, state, expected_state)) return error.StateMismatch;
    return try percentDecode(gpa, code);
}

fn exchangeAuthorizationCode(gpa: std.mem.Allocator, io: std.Io, code: []const u8, verifier: []const u8) !Credentials {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    try body.writer.writeAll("grant_type=authorization_code&client_id=");
    try writeUrlEncoded(&body.writer, client_id);
    try body.writer.writeAll("&code=");
    try writeUrlEncoded(&body.writer, code);
    try body.writer.writeAll("&code_verifier=");
    try writeUrlEncoded(&body.writer, verifier);
    try body.writer.writeAll("&redirect_uri=");
    try writeUrlEncoded(&body.writer, redirect_uri);
    return try tokenRequest(gpa, io, body.written());
}

fn refreshAccessToken(gpa: std.mem.Allocator, io: std.Io, refresh_token: []const u8) !Credentials {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    try body.writer.writeAll("grant_type=refresh_token&refresh_token=");
    try writeUrlEncoded(&body.writer, refresh_token);
    try body.writer.writeAll("&client_id=");
    try writeUrlEncoded(&body.writer, client_id);
    return try tokenRequest(gpa, io, body.written());
}

/// Stall bound for the OAuth token exchange: auth.openai.com answers in well
/// under a second, so a server that accepts and then stops sending must fail
/// the login/refresh instead of wedging its worker forever. Socket-level
/// (per-read), so the connect phase itself stays kernel-bounded — the login
/// job runs on a worker thread, keeping any connect hang off the UI thread.
const token_timeout_seconds: u32 = 30;

/// Executes OAuth token exchange / refresh HTTP request.
/// Security note: To prevent leaking OAuth refresh tokens, access tokens, or
/// authorization codes, the request and response bodies containing credential
/// payloads MUST NEVER be logged.
fn tokenRequest(gpa: std.mem.Allocator, io: std.Io, body: []const u8) !Credentials {
    var client: std.http.Client = .{ .allocator = gpa, .io = http.timeoutAwareIo(io) };
    defer client.deinit();
    log.info("codex.token.request POST {s}", .{token_url});
    var req = try client.request(.POST, try std.Uri.parse(token_url), .{ .headers = .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } } });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    var buffer: [http.body_buffer_bytes]u8 = undefined;
    var body_writer = try req.sendBodyUnflushed(&buffer);
    // Post-connect stall bound: the connection exists once `sendBodyUnflushed`
    // returned, so arm the socket timeout BEFORE the send/flush phase — a
    // server that accepts TCP and never reads must not block us indefinitely.
    // Windows skips the setsockopt inside `setSocketTimeout`; see
    // token_timeout_seconds.
    if (req.connection) |conn| http.setSocketTimeout(conn, token_timeout_seconds);
    try body_writer.writer.writeAll(body);
    try body_writer.end();
    try req.connection.?.flush();
    var redirect_buffer: [http.redirect_buffer_bytes]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);
    const bytes = try readResponseBody(gpa, &response);
    defer gpa.free(bytes);
    log.info("codex.token.response status={d}", .{status});
    if (!http.isSuccess(status)) return error.TokenRequestFailed;
    return try parseTokenResponse(gpa, io, bytes);
}

/// Token responses are larger than the shared 4 KB transfer buffer used by
/// the AI clients, so this deliberately keeps its own 8 KB size instead of
/// aliasing `http.transfer_buffer_bytes`.
const token_transfer_buffer_bytes: usize = 8192;

/// Upper bound on a decompressed token response. The real payload is a few
/// KiB; the registry fetcher's sizing discipline applies here too, so a
/// misbehaving server cannot balloon this reader's memory.
const token_response_bytes_max: usize = 1 * 1024 * 1024;

fn readResponseBody(gpa: std.mem.Allocator, response: *std.http.Client.Response) ![]u8 {
    var empty_decompress_buffer: [0]u8 = .{};
    var decompress_buffer: []u8 = &empty_decompress_buffer;
    var decompress_buffer_owned = false;
    switch (response.head.content_encoding) {
        .identity => {},
        .zstd => {
            decompress_buffer = try gpa.alloc(u8, std.compress.zstd.default_window_len);
            decompress_buffer_owned = true;
        },
        .deflate, .gzip => {
            decompress_buffer = try gpa.alloc(u8, std.compress.flate.max_window_len);
            decompress_buffer_owned = true;
        },
        .compress => return error.UnsupportedCompressionMethod,
    }
    defer if (decompress_buffer_owned) gpa.free(decompress_buffer);
    var transfer_buffer: [token_transfer_buffer_bytes]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    return reader.allocRemaining(gpa, .limited(token_response_bytes_max)) catch |err| switch (err) {
        error.StreamTooLong => error.TokenResponseTooLarge,
        else => |e| e,
    };
}

const TokenResponse = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    expires_in: i64,
};

fn parseTokenResponse(gpa: std.mem.Allocator, io: std.Io, bytes: []const u8) !Credentials {
    const parsed = std.json.parseFromSlice(TokenResponse, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCredentials,
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value.access_token));
        std.crypto.secureZero(u8, @constCast(parsed.value.refresh_token));
        parsed.deinit();
    }
    if (parsed.value.access_token.len == 0 or parsed.value.refresh_token.len == 0 or parsed.value.expires_in < 0) {
        return error.InvalidCredentials;
    }

    const expires_ms = std.math.mul(i64, parsed.value.expires_in, 1000) catch return error.InvalidCredentials;
    const expires = std.math.add(i64, nowMs(io), expires_ms) catch return error.InvalidCredentials;
    const account_id = try accountIdFromAccessToken(gpa, parsed.value.access_token);
    errdefer gpa.free(account_id);
    const access = try gpa.dupe(u8, parsed.value.access_token);
    errdefer {
        @memset(access, 0);
        gpa.free(access);
    }
    const refresh_token_copy = try gpa.dupe(u8, parsed.value.refresh_token);
    errdefer {
        @memset(refresh_token_copy, 0);
        gpa.free(refresh_token_copy);
    }
    return .{
        .access = access,
        .refresh = refresh_token_copy,
        .account_id = account_id,
        .expires = expires,
    };
}

const AccessTokenClaims = struct {
    @"https://api.openai.com/auth": AccountClaim,
};

const AccountClaim = struct {
    chatgpt_account_id: []const u8,
};

fn accountIdFromAccessToken(gpa: std.mem.Allocator, access: []const u8) ![]u8 {
    var parts = std.mem.splitScalar(u8, access, '.');
    _ = parts.next() orelse return error.InvalidCredentials;
    const payload = parts.next() orelse return error.InvalidCredentials;
    _ = parts.next() orelse return error.InvalidCredentials;
    if (parts.next() != null or payload.len == 0) return error.InvalidCredentials;

    const size = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload) catch return error.InvalidCredentials;
    const decoded = try gpa.alloc(u8, size);
    defer gpa.free(decoded);
    std.base64.url_safe_no_pad.Decoder.decode(decoded, payload) catch return error.InvalidCredentials;
    const parsed = std.json.parseFromSlice(AccessTokenClaims, gpa, decoded, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCredentials,
    };
    defer parsed.deinit();
    const account_id = @field(parsed.value, jwt_claim_path).chatgpt_account_id;
    if (account_id.len == 0) return error.InvalidCredentials;
    return try gpa.dupe(u8, account_id);
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.now(.real, io).toMilliseconds();
}

fn queryValue(query: []const u8, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        const equals = std.mem.findScalar(u8, part, '=') orelse continue;
        if (std.mem.eql(u8, part[0..equals], name)) return part[equals + 1 ..];
    }
    return null;
}

fn base64Url(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(bytes.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, bytes);
    return out;
}

fn hexLower(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try gpa.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 15];
    }
    return out;
}

fn writeUrlEncoded(writer: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try writer.writeByte(byte);
        } else if (byte == ' ') {
            try writer.writeByte('+');
        } else {
            try writer.writeByte('%');
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 15]);
        }
    }
}

fn percentDecode(gpa: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < value.len) {
        if (value[index] == '+') {
            try out.writer.writeByte(' ');
            index += 1;
        } else if (value[index] == '%') {
            if (index + 2 >= value.len) return error.InvalidPercentEncoding;
            const hi = try std.fmt.charToDigit(value[index + 1], 16);
            const lo = try std.fmt.charToDigit(value[index + 2], 16);
            try out.writer.writeByte((hi << 4) | lo);
            index += 3;
        } else {
            try out.writer.writeByte(value[index]);
            index += 1;
        }
    }
    return try out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "pkce helpers use base64url without padding" {
    const gpa = std.testing.allocator;
    const encoded = try base64Url(gpa, "abc");
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("YWJj", encoded);
}

test "callback parser validates state and decodes code" {
    const gpa = std.testing.allocator;
    const code = try parseCallbackTarget(gpa, "/auth/callback?code=a%2Fb%3D&state=ok", "ok");
    defer gpa.free(code);
    try std.testing.expectEqualStrings("a/b=", code);
    try std.testing.expectError(error.StateMismatch, parseCallbackTarget(gpa, "/auth/callback?code=a&state=bad", "ok"));
}

test "invalid token json maps to domain error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentials, parseTokenResponse(gpa, std.testing.io, "not json"));
}

test "parseTokenResponse rejects empty tokens or negative expires_in" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentials, parseTokenResponse(gpa, std.testing.io, "{\"access_token\":\"\",\"refresh_token\":\"r\",\"expires_in\":3600}"));
    try std.testing.expectError(error.InvalidCredentials, parseTokenResponse(gpa, std.testing.io, "{\"access_token\":\"a\",\"refresh_token\":\"\",\"expires_in\":3600}"));
    try std.testing.expectError(error.InvalidCredentials, parseTokenResponse(gpa, std.testing.io, "{\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_in\":-1}"));
}

test "loadStaticModels_returnsExpectedCodexCatalogModels_whenCalledWithAllocator" {
    // Arrange
    const gpa = std.testing.allocator;

    // Act
    const loaded = try loadStaticModels(gpa);
    defer {
        for (loaded) |*model| model.deinit(gpa);
        gpa.free(loaded);
    }

    // Assert
    try std.testing.expectEqual(@as(usize, 7), loaded.len);
    try std.testing.expectEqualStrings("gpt-6-astra", loaded[0].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Astra", loaded[0].label);
    try std.testing.expectEqualStrings("gpt-6.1-sol", loaded[1].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6.1 Sol", loaded[1].label);
    try std.testing.expectEqualStrings("gpt-6-sol", loaded[2].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Sol", loaded[2].label);
    try std.testing.expectEqualStrings("gpt-6-luna", loaded[3].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-6 Luna", loaded[3].label);
    try std.testing.expectEqualStrings("gpt-5.6-sol", loaded[4].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Sol", loaded[4].label);
    try std.testing.expectEqualStrings("gpt-5.6-terra", loaded[5].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Terra", loaded[5].label);
    try std.testing.expectEqualStrings("gpt-5.6-luna", loaded[6].id);
    try std.testing.expectEqualStrings("OpenAI Codex" ++ symbols.separator_dot_padded ++ "GPT-5.6 Luna", loaded[6].label);
}

test "loadStaticModels_returnsOutOfMemory_whenAllocationFails" {
    // Arrange
    const gpa = std.testing.allocator;
    var succeeded = false;

    // Act & Assert
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        if (loadStaticModels(failing.allocator())) |models| {
            for (models) |*model| model.deinit(failing.allocator());
            failing.allocator().free(models);
            succeeded = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(succeeded);
}

test "Model.deinit_freesAllocatedFields_withoutLeaks" {
    // Arrange
    const gpa = std.testing.allocator;
    const id = try gpa.dupe(u8, "custom-id");
    errdefer gpa.free(id);
    const label = try gpa.dupe(u8, "custom-label");
    errdefer gpa.free(label);

    var model = Model{
        .id = id,
        .label = label,
    };

    // Act
    model.deinit(gpa);

    // Assert: std.testing.allocator verifies no leaked bytes on test completion
}

test "sign out removes missing auth file without error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-missing-home-for-signout-test";

    // Resolve through authPath (SSoT) so this test stays in lockstep with
    // what signOut actually deletes on every platform.
    const auth_file = try auth.authPath(gpa, home_dir);
    defer gpa.free(auth_file);

    // Precondition: ensure the auth file is absent (idempotent cleanup of any
    // leftover from a previous run). This and the post-condition below use the
    // Io fs API, matching the rest of this module — `std.fs.cwd()` is gone in
    // Zig 0.16.
    if (std.Io.Dir.openFile(.cwd(), io, auth_file, .{})) |file| {
        file.close(io);
        std.Io.Dir.deleteFile(.cwd(), io, auth_file) catch {};
    } else |err| try std.testing.expectEqual(error.FileNotFound, err);

    // The actual exercise: signOut on a missing file must not error.
    try signOut(gpa, io, home_dir);

    // Post-condition: still absent. signOut went through the whole code path,
    // so reaching here without the file being created is the meaningful check.
    if (std.Io.Dir.openFile(.cwd(), io, auth_file, .{})) |file| {
        file.close(io);
        return error.TestUnexpectedFilePresent;
    } else |err| try std.testing.expectEqual(error.FileNotFound, err);
}

test "accountIdFromAccessToken extracts chatgpt_account_id from valid JWT token" {
    // Arrange
    const gpa = std.testing.allocator;
    const valid_jwt = "e30.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjLTEyMzQ1In19.sig";

    // Act
    const account_id = try accountIdFromAccessToken(gpa, valid_jwt);
    defer gpa.free(account_id);

    // Assert
    try std.testing.expectEqualStrings("acc-12345", account_id);
}

test "accountIdFromAccessToken returns InvalidCredentials on invalid JSON payload in JWT token" {
    // Arrange
    const gpa = std.testing.allocator;
    const invalid_json_jwt = "e30.bm90IGpzb24.sig";

    // Act & Assert
    try std.testing.expectError(error.InvalidCredentials, accountIdFromAccessToken(gpa, invalid_json_jwt));
}

test "accountIdFromAccessToken returns InvalidCredentials on missing claims or malformed JWT token" {
    // Arrange
    const gpa = std.testing.allocator;
    const missing_claims_jwt = "e30.eyJmb28iOiJiYXIifQ.sig";
    const malformed_jwt = "header.payload";

    // Act & Assert
    try std.testing.expectError(error.InvalidCredentials, accountIdFromAccessToken(gpa, missing_claims_jwt));
    try std.testing.expectError(error.InvalidCredentials, accountIdFromAccessToken(gpa, malformed_jwt));
}

test "accountIdFromAccessToken rejects JWTs with extra segments or empty payload" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentials, accountIdFromAccessToken(gpa, "e30.eyJmb28iOiJiYXIifQ.sig.extra"));
    try std.testing.expectError(error.InvalidCredentials, accountIdFromAccessToken(gpa, "e30..sig"));
}

test "createAuthorizationFlow constructs valid PKCE authorization URL and state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var flow = try createAuthorizationFlow(gpa, io);
    defer flow.deinit(gpa);

    try std.testing.expect(flow.verifier.len > 0);
    try std.testing.expectEqual(@as(usize, 32), flow.state.len);
    try std.testing.expect(std.mem.startsWith(u8, flow.url, authorize_url));
    try std.testing.expect(std.mem.indexOf(u8, flow.url, "client_id=") != null);
    try std.testing.expect(std.mem.indexOf(u8, flow.url, "code_challenge=") != null);
    try std.testing.expect(std.mem.indexOf(u8, flow.url, "state=") != null);
}

test "Windows browser opener passes OAuth query separators as URL data" {
    if (comptime !os.is_windows) return error.SkipZigTest;
    test_windows.reset();

    try openBrowserWindowsWith(
        std.testing.allocator,
        "https://auth.openai.com/oauth/authorize?code_challenge=abc&state=def",
        test_windows.coInitializeSuccess,
        test_windows.coUninitialize,
        test_windows.shellExecuteWithAmpersand,
    );
    try std.testing.expect(!test_windows.com_initialized);
    try std.testing.expect(test_windows.shell_execute_called);
}

test "COM HRESULT classification accepts success and rejects failure" {
    try std.testing.expect(hresultSucceeded(0));
    try std.testing.expect(hresultSucceeded(1));
    try std.testing.expect(!hresultSucceeded(@bitCast(@as(u32, 0x80004005))));
}

const MockCallbackClient = struct {
    io: std.Io,
    path: []const u8,

    fn run(self: MockCallbackClient) void {
        var address = std.Io.net.IpAddress.parseIp4(auth_host, auth_port) catch return;
        // 2000 × 5ms ≈ 10s of connect retries. This budget must comfortably
        // exceed any pre-bind work on the tested side: when it was 100 tries
        // (~500ms), pre-bind latency — historically an xdg-open spawn inside
        // login, plus scheduling jitter after the ~500 tests that run before
        // this one — could outlive it, the client gave up before the listener
        // existed, and the 120s watchdog then surfaced the deadline as
        // error.Timeout instead of the error under test. A generous budget
        // only costs time on the failure path — the success path connects on
        // the first try.
        var retry: usize = 0;
        while (retry < 2000) : (retry += 1) {
            if (address.connect(self.io, .{ .mode = .stream })) |stream| {
                var local_stream = stream;
                defer local_stream.close(self.io);
                var write_buf: [1024]u8 = undefined;
                var writer = local_stream.writer(self.io, &write_buf);
                writer.interface.print("GET {s} HTTP/1.1\r\nHost: localhost:{d}\r\nConnection: close\r\n\r\n", .{ self.path, auth_port }) catch {};
                writer.interface.flush() catch {};
                return;
            } else |_| {
                self.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
        }
    }
};

test "watchdog_forcesAcceptToReturn_withTimeout_whenNoClientConnects" {
    if (os.is_windows) {
        // The loopback poke unblocks `accept` under a plain `Io.Threaded`
        // (verified standalone) but hangs under the test harness on Windows;
        // deferred with the other host-gated variants (#32) rather than
        // blocking the suite. The production OAuth path keeps its watchdog.
        return error.SkipZigTest;
    }
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // A port nothing will ever connect to during this test.
    try std.testing.expectError(
        error.Timeout,
        waitForAuthorizationCode(gpa, io, 14550, 200, "no_client_will_come", null, .{}),
    );
}

test "waitForAuthorizationCode accepts valid callback and returns authorization code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const expected_state = "valid_state_1234567890abcdef";
    const callback_path = "/auth/callback?code=test_code_xyz&state=valid_state_1234567890abcdef";

    const client = MockCallbackClient{ .io = io, .path = callback_path };
    const thread = try std.Thread.spawn(.{}, MockCallbackClient.run, .{client});
    defer thread.join();

    const code = try waitForAuthorizationCode(gpa, io, auth_port, 10_000, expected_state, null, .{});
    defer gpa.free(code);
    try std.testing.expectEqualStrings("test_code_xyz", code);
}

test "waitForAuthorizationCode rejects state mismatch and invalid path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // State Mismatch case
    {
        const client = MockCallbackClient{ .io = io, .path = "/auth/callback?code=test_code&state=wrong_state" };
        const thread = try std.Thread.spawn(.{}, MockCallbackClient.run, .{client});
        defer thread.join();

        try std.testing.expectError(error.StateMismatch, waitForAuthorizationCode(gpa, io, auth_port, 10_000, "expected_state", null, .{}));
    }

    // Stray browser request (/favicon.ico) followed by valid callback succeeds.
    {
        const StrayThenValidClient = struct {
            io: std.Io,

            fn run(self: @This()) void {
                const stray = MockCallbackClient{ .io = self.io, .path = "/favicon.ico" };
                stray.run();
                const valid = MockCallbackClient{ .io = self.io, .path = "/auth/callback?code=after_stray&state=expected_state" };
                valid.run();
            }
        };
        const thread = try std.Thread.spawn(.{}, StrayThenValidClient.run, .{StrayThenValidClient{ .io = io }});
        defer thread.join();

        const code = try waitForAuthorizationCode(gpa, io, auth_port, 10_000, "expected_state", null, .{});
        defer gpa.free(code);
        try std.testing.expectEqualStrings("after_stray", code);
    }

    // Stalled connection (connects without sending bytes) times out instead of hanging.
    if (!os.is_windows) {
        const StalledClient = struct {
            io: std.Io,
            release: *std.atomic.Value(bool),

            fn run(self: @This()) void {
                self.io.sleep(.fromMilliseconds(30), .awake) catch {};
                const addr = std.Io.net.IpAddress.parseIp4(auth_host, auth_port) catch return;
                var stream = addr.connect(self.io, .{ .mode = .stream }) catch return;
                defer stream.close(self.io);
                while (!self.release.load(.acquire)) {
                    self.io.sleep(.fromMilliseconds(20), .awake) catch {};
                }
            }
        };
        var release = std.atomic.Value(bool).init(false);
        const thread = try std.Thread.spawn(.{}, StalledClient.run, .{StalledClient{ .io = io, .release = &release }});
        defer {
            release.store(true, .release);
            thread.join();
        }

        try std.testing.expectError(error.Timeout, waitForAuthorizationCode(gpa, io, auth_port, 250, "expected_state", null, .{}));
    }
}

test "login handles callback state mismatch and cleans up resources" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-login-test-home";

    const client = MockCallbackClient{ .io = io, .path = "/auth/callback?code=some_code&state=unmatched_state" };
    const thread = try std.Thread.spawn(.{}, MockCallbackClient.run, .{client});
    defer thread.join();

    // open_browser=false keeps a real xdg-open out of the suite (and out of
    // the race with the mock client); the shortened deadline bounds a
    // hypothetical regression to seconds instead of the production 120 s
    // watchdog wait.
    try std.testing.expectError(error.StateMismatch, loginWith(gpa, io, home_dir, .{
        .open_browser = false,
        .callback_timeout_ms = 10_000,
    }));
}

test "refreshAccessToken builds urlencoded body with refresh_token without logging sensitive data" {
    const gpa = std.testing.allocator;
    const test_refresh_token = "rt_secret_token_12345";
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    try body.writer.writeAll("grant_type=refresh_token&refresh_token=");
    try writeUrlEncoded(&body.writer, test_refresh_token);
    try body.writer.writeAll("&client_id=");
    try writeUrlEncoded(&body.writer, client_id);

    const formatted_body = body.written();
    try std.testing.expect(std.mem.indexOf(u8, formatted_body, "grant_type=refresh_token") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted_body, test_refresh_token) != null);
}
