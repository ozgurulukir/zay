const std = @import("std");
const builtin = @import("builtin");
const logger = @import("logger");
const log = std.log.scoped(.root);

pub const agent = @import("agent.zig");
pub const ai = @import("ai.zig");
pub const at_mention = @import("at_mention.zig");
pub const auth = @import("auth/store.zig");
pub const background = @import("background.zig");
pub const bash = @import("tools/bash_exec.zig");
pub const bash_safety = @import("tools/bash_safety.zig");
pub const clipboard = @import("clipboard.zig");
pub const codex = @import("auth/codex.zig");
pub const compaction = @import("context/compaction.zig");
pub const config = @import("config/config.zig");
pub const context = @import("context/manager.zig");
pub const context_assembly = @import("context/assembly.zig");
pub const skill_context = @import("context/skill_context.zig");
pub const db = @import("db.zig");
pub const executor = @import("executor.zig");
pub const image_resize = @import("image_resize.zig");
pub const os = @import("os.zig");
pub const paths = @import("paths.zig");
pub const models = @import("models/registry.zig");
pub const plugin_store = @import("plugin_store.zig");
pub const result_cache = @import("tools/result_cache.zig");
pub const search = @import("search.zig");
pub const session = @import("session.zig");
pub const session_writer = @import("session/writer.zig");
pub const skill = @import("skill.zig");
pub const symbols = @import("symbols.zig");
pub const terminal_markdown = @import("terminal_markdown");
pub const mcp = @import("mcp/manager.zig");
pub const mcp_client = @import("mcp/client.zig");
pub const mcp_transport = @import("mcp/transport.zig");
// Pure decoders driven by the fuzz targets in tests/fuzz/. Exported so the
// fuzz test module can reach them through the `zay` module instead of
// relative-importing outside its own module path.
pub const ai_stream_parser = @import("ai/stream_parser.zig");
pub const ai_responses_events = @import("ai/responses_events.zig");
pub const ai_tool_call_args = @import("ai/tool_call_args.zig");
pub const config_parse = @import("config/parse.zig");
pub const plugin_package = @import("plugin_package.zig");
pub const lua_manifest = @import("lua/manifest.zig");
pub const session_serialize = @import("session/serialize.zig");
pub const runtime = @import("runtime.zig");
pub const parts = @import("tools/parts.zig");
pub const vcs = @import("vcs.zig");
pub const transcript = @import("transcript.zig");
pub const tools = @import("tools.zig");
pub const lua = @import("lua/root.zig");
pub const lua_test_runner = @import("lua/test_runner.zig");
pub const tui = @import("tui.zig");
pub const thread = @import("tui/thread.zig");
pub const lane_recovery = @import("tui/lanes/recovery.zig");
pub const toast = @import("tui/toast.zig");

/// Build-time version, embedded from the git tag via `-Dversion` in build.zig
/// (fallback: `git describe` / `dev`). Convenience alias for the `--version`
/// handler; the settings panel reads `@import("build").version` directly. Both
/// resolve to the same single build option, so they can never diverge.
pub const build_version = @import("build").version;

/// Logger → toast-bus adapter. Installed as the logger's `toast_sink` so warn+
/// messages surface as TUI toasts instead of tearing the frame on stderr. The
/// bus's `initialized` guard makes this a no-op before `tui.run` inits it.
fn toastSink(level: std.log.Level, msg: []const u8) void {
    const toast_level: toast.Level = switch (level) {
        .err => .err,
        .warn => .warn,
        else => .info,
    };
    toast.global.push(toast_level, msg);
}

pub fn run(init: std.process.Init, gpa: std.mem.Allocator) !void {
    if (try handleVersionFlag(init, gpa)) return;
    os.initConsoleUtf8();
    @import("tools/bash_exec.zig").disablePseudoConsole();

    if (resolveLogPath(gpa, init.environ_map)) |log_path| {
        defer gpa.free(log_path);
        const stderr_level = resolveStderrLevel(init.environ_map);
        logger.init(.{
            .io = init.io,
            .log_path = log_path,
            .stderr_level = stderr_level orelse switch (builtin.mode) {
                .Debug => .err,
                else => .warn,
            },
            .stderr_explicit = stderr_level != null,
            .toast_sink = toastSink,
            .max_bytes = resolveMaxBytes(init.environ_map),
        }) catch {};
    } else |_| {}
    defer logger.deinit();

    const cwd = try std.process.currentPathAlloc(init.io, gpa);
    defer gpa.free(cwd);

    const home_dir = try resolveHome(gpa, init.environ_map) orelse {
        // No usable home (none set, or set to a relative path): the global
        // tree (config, sessions DB, worktrees, logs) has nowhere safe to go.
        // Fail with an actionable message instead of letting a stray
        // `AppData/` (or `.config/`) sprout in the launch directory.
        return error.HomeNotSet;
    };
    defer gpa.free(home_dir);

    // `zay --strict`: skill-conformance scan for CI. Runs before config
    // loading (a lint pass shouldn't pay for it); the logger is already
    // live so the loader's warnings surface normally.
    if (try handleStrictScanFlag(init, gpa, home_dir, cwd)) return;

    var load_result = try config.load(gpa, init.io, cwd, home_dir, init.environ_map);

    // The TUI is long-running and streams unbounded content. `SmpAllocator`
    // (Zig 0.16) has a known multi-threaded free-list corruption bug that
    // panics with "incorrect alignment"; `PageAllocator` is the safe fallback:
    // thread-safe, actually frees memory, but each allocation maps a whole page.
    const tui_gpa = gpa;
    const runtime_gpa = gpa;

    defer search.deinit(runtime_gpa, init.io);

    const system_prompt = if (load_result.config.model_selection) |ms|
        (ms.systemPrompt() orelse load_result.config.system_prompt orelse defaultSystemPrompt())
    else
        (load_result.config.system_prompt orelse defaultSystemPrompt());
    const agent_runtime = try tui_gpa.create(runtime.AgentRuntime);
    errdefer tui_gpa.destroy(agent_runtime);

    // Auth integrity: prune orphan keys that no longer correspond to any
    // known provider. Builtin labels are always valid; config provider
    // names, current provider_name/dynamic_provider_id, and dynamic providers
    // from the models.dev registry are collected as the valid set.
    // Idempotent — running again after a prune removes nothing. The prune is
    // skipped rather than run against a partially-built allowlist: a short
    // list would make a live provider's stored key look like an orphan.
    {
        var pruned_names: std.ArrayList([]const u8) = .empty;
        defer {
            for (pruned_names.items) |name| runtime_gpa.free(name);
            pruned_names.deinit(runtime_gpa);
        }
        var pruned: u32 = 0;
        if (pruneOrphanKeysAtStartup(runtime_gpa, init.io, home_dir, load_result.config, &pruned_names)) |count| {
            pruned = count;
        } else |err| {
            log.warn("auth.integrity.prune_skipped err={s}", .{@errorName(err)});
        }
        if (pruned > 0) {
            // Report which keys went, not just how many: a destructive prune
            // must be distinguishable from an allowlist accident. A join
            // failure (OOM) still reports the count, and only the owned
            // buffer is freed — never the literal fallback.
            const joined: ?[]u8 = std.mem.join(runtime_gpa, ",", pruned_names.items) catch null;
            defer if (joined) |text| runtime_gpa.free(text);
            log.warn("auth.integrity.pruned count={d} keys={s}", .{ pruned, joined orelse "<join-failed>" });
        }
    }

    // Temp hygiene: drop stale spill (`zay-bash-*`) and background-log
    // (`zay-bg_*`) files older than the retention window. Startup is the one
    // moment no session can be mid-read of a previous process's output.
    bash.pruneStaleTempFiles(init.io, gpa, bash.temp_retention_ns);

    // Crash-recovery marker protocol: a marker with this repo's key already
    // on disk means the previous run in THIS repo died hard (segfault, abort,
    // kill — anything that skips defers). (Re)arm it for this run; the
    // deferred delete below runs on any normal unwind, so a hard crash is
    // exactly what leaves the marker behind. This defer is registered BEFORE
    // the hygiene join defer, so the claimed lanes/keep-names it guards are
    // freed only AFTER the hygiene thread is joined (LIFO discipline, same
    // class as the borrowed `home_dir`/`cwd` buffers).
    // Store + host identity are resolved ONCE at the process boundary and
    // carried through the manifest claim, auto-resume, runtime creation, and
    // shutdown sweep (INV-BACKEND / INV-HOST-ID). The store's string slices
    // borrow `load_result.config`, so it stays live until that arena is freed.
    const db_store = session.SessionStore.fromDatabase(
        load_result.config.effectiveDatabaseBackend(),
        load_result.config.effectiveDatabaseUrl(),
        load_result.config.effectiveDatabaseAuthToken(),
        load_result.config.effectiveDatabasePath(),
    ).withTimeout(load_result.config.effectiveDatabaseTimeoutSeconds());
    const resolved_host: ?[]u8 = session.resolveHostId(runtime_gpa, init.io, init.environ_map) catch blk: {
        log.warn("session.host_id.resolve_failed; using default-host", .{});
        break :blk null;
    };
    defer if (resolved_host) |h| runtime_gpa.free(h);
    const host_id: []const u8 = resolved_host orelse "default-host";

    const crashed_before = lane_recovery.markStartup(runtime_gpa, init.io, home_dir, cwd);
    defer lane_recovery.removeStartupMarker(runtime_gpa, init.io, home_dir, cwd);

    // Claim crash-recovery targets BEFORE the hygiene thread spawns, so the
    // claimed worktree directory names become the GC keep-set — the 7-day
    // TTL must never delete a worktree this launch is about to restore.
    // Crash-path-only cost: one sqlite read + one `git worktree list`. The
    // keep names live in a FIXED buffer (claims are capped at the grid's
    // worker capacity) and borrow `recovered`'s strings, so no allocation
    // can fail here and the free below must stay ordered AFTER the hygiene
    // join defer (LIFO).
    var recovered: ?[]lane_recovery.RecoveredLane = null;
    var gc_keep_names: [lane_recovery.restore_lane_cap][]const u8 = undefined;
    var gc_keep_count: usize = 0;
    if (crashed_before) {
        recovered = lane_recovery.claimRecoveredLanes(runtime_gpa, init.io, home_dir, cwd, db_store, host_id, init.environ_map);
        if (recovered) |lanes| {
            for (lanes) |lane| {
                if (gc_keep_count == gc_keep_names.len) break;
                gc_keep_names[gc_keep_count] = std.fs.path.basename(lane.path);
                gc_keep_count += 1;
            }
        }
    }
    defer if (recovered) |lanes| lane_recovery.freeRecovered(runtime_gpa, lanes);
    const gc_keep: []const []const u8 = gc_keep_names[0..gc_keep_count];

    // Worktree hygiene runs OFF the startup critical path: `git worktree
    // prune` is a blocking subprocess (tens of ms on Windows, worse on a
    // cold git), and the 7-day TTL tolerates deferral by design — nothing
    // before the first frame reads its result. The thread borrows
    // `home_dir`/`cwd`/`gc_keep`; the join defer is registered after their
    // free defers, so it runs FIRST on return and the thread is always
    // joined before its borrowed buffers die. On spawn failure run it
    // inline — skipping hygiene entirely would let orphaned checkouts and
    // stale git metadata accumulate for the whole session.
    const hygiene_thread: ?std.Thread = blk: {
        const t = std.Thread.spawn(.{}, runWorktreeHygiene, .{ gpa, init.io, home_dir, cwd, gc_keep }) catch {
            runWorktreeHygiene(gpa, init.io, home_dir, cwd, gc_keep);
            break :blk null;
        };
        break :blk t;
    };
    defer if (hygiene_thread) |t| t.join();

    // Auto-resume: the driver's pinned session when it still resolves, then
    // the newest session of an already-bound launch project across hosts, and
    // finally the legacy exact-cwd query when no project binding exists (or
    // has no sessions). Startup stays non-interactive: an unbound root starts
    // a new session rather than prompting for a project root. Every degraded
    // lookup logs — "no resume" must stay distinguishable from "resume
    // lookup failed" in zay.log.
    const resume_session_id = blk: {
        var manager = session.SessionManager.initStore(
            runtime_gpa,
            init.io,
            home_dir,
            db_store,
            host_id,
            true,
        ) catch |err| {
            log.warn("session.autoresume.store_open_failed err={s}", .{@errorName(err)});
            break :blk null;
        };
        defer manager.deinit();
        manager.addHostAliasesFromEnv(init.environ_map) catch |err| {
            log.warn("session.autoresume.host_aliases_failed err={s}", .{@errorName(err)});
        };
        // 1. Validated driver pin. A non-null result's allocation passes to
        // the caller (freed with `resume_session_id`) — never deferred-freed
        // here.
        const pinned = lane_recovery.resolveStartupDriverPin(runtime_gpa, &manager, cwd) catch |err| resume_fallback: {
            log.warn("session.autoresume.pin_lookup_failed err={s}", .{@errorName(err)});
            break :resume_fallback null;
        };
        if (pinned) |id| break :blk id;
        // 2. Project-scoped latest — only when the launch root is already
        // bound on this host (never a speculative bind at startup).
        const project_key_opt = manager.projectKeyForCwd(runtime_gpa, cwd) catch |err| resume_fallback: {
            log.warn("session.autoresume.project_lookup_failed err={s}", .{@errorName(err)});
            break :resume_fallback null;
        };
        if (project_key_opt) |project_key| {
            defer runtime_gpa.free(project_key);
            const latest = manager.findLatestByProject(runtime_gpa, project_key) catch |err| resume_fallback: {
                log.warn("session.autoresume.project_latest_failed err={s}", .{@errorName(err)});
                break :resume_fallback null;
            };
            if (latest) |id| break :blk id;
        }
        // 3. Legacy exact-cwd fallback for rows that predate project keys or
        // for a bound project with no completed session yet.
        const legacy = manager.findLatest(runtime_gpa, cwd) catch |err| resume_fallback: {
            log.warn("session.autoresume.legacy_latest_failed err={s}", .{@errorName(err)});
            break :resume_fallback null;
        };
        break :blk legacy;
    };
    const diagnostics = load_result.takeDiagnostics();
    var diagnostics_owned = true;
    errdefer if (diagnostics_owned) {
        for (diagnostics) |*d| d.deinit(runtime_gpa);
        runtime_gpa.free(diagnostics);
    };
    if (resume_session_id) |id| {
        defer runtime_gpa.free(id);
        agent_runtime.initResume(.{
            .gpa = runtime_gpa,
            .io = init.io,
            .cwd = cwd,
            .session_dir = cwd,
            .home_dir = home_dir,
            .base_system_prompt = system_prompt,
            .config = load_result.config,
            .config_arena = load_result.arena_state.allocator(),
            .diagnostics = diagnostics,
            .host_id = host_id,
            .session_id = id,
        }) catch |err| {
            log.warn("session.resume.failed err={s}, starting new session", .{@errorName(err)});
            try agent_runtime.initNew(.{
                .gpa = runtime_gpa,
                .io = init.io,
                .cwd = cwd,
                .session_dir = cwd,
                .home_dir = home_dir,
                .base_system_prompt = system_prompt,
                .config = load_result.config,
                .diagnostics = diagnostics,
                .host_id = host_id,
                .environ_map = init.environ_map,
            });
        };
    } else {
        try agent_runtime.initNew(.{
            .gpa = runtime_gpa,
            .io = init.io,
            .cwd = cwd,
            .session_dir = cwd,
            .home_dir = home_dir,
            .base_system_prompt = system_prompt,
            .config = load_result.config,
            .diagnostics = diagnostics,
            .host_id = host_id,
            .environ_map = init.environ_map,
        });
    }
    diagnostics_owned = false;
    // The TUI borrows the merged config and its backing arena for its whole
    // lifetime (`App.config_arena` is a non-owning pointer): provider/theme/
    // settings/plugin mutations overwrite slices in the arena and a
    // cross-project resume merges the reloaded tree into it. Keep the load
    // result alive until after `tui.run` — and therefore App teardown — has
    // completed, then release the whole arena-backed tree in one shot (see
    // parse.zig loadInto). takeDiagnostics above already detached the
    // gpa-owned diagnostics, so this only tears down the arena. Ordering is
    // pinned by the tui arena-hand-off regression test.
    //
    // The manifest must follow the store the session actually landed in. A
    // remote session that silently degrades to the local fallback would park
    // (and pin) in a store that holds none of this run's rows.
    const manifest_fallback_ok = agent_runtime.session_writer.manager.backend.kind == .local_sqlite;
    {
        errdefer load_result.deinit(gpa);

        // Record this run's driver session so the NEXT launch resumes it. The
        // session row is already inserted synchronously by initSession; the pin
        // is kept fresh mid-run by installRuntime (via recovery.syncDriverPin).
        lane_recovery.recordStartupDriverPin(runtime_gpa, init.io, db_store, home_dir, host_id, cwd, &agent_runtime.session_writer, manifest_fallback_ok);

        try tui.run(init, agent_runtime, load_result.config, load_result.arena_state, tui_gpa, host_id, recovered);
    }

    // Clean exit: park every still-'open' manifest row, so `state='open'`
    // later can only mean "open when the crash hit" — never a lane from an
    // older, cleanly-finished run. Best-effort. Must run while `db_store`'s
    // config-backed strings are still alive (before load_result.deinit).
    session.lane_manifest.parkAllOpenBestEffort(runtime_gpa, init.io, db_store, home_dir, host_id, cwd, manifest_fallback_ok);
    load_result.deinit(gpa);

    // Data loss outranks a tidy exit: if session teardown could not persist
    // queued entries, the toast told the human and this error tells the
    // process boundary, so scripts and CI wrapping zay see a non-zero exit
    // (#806). Checked after the parking above so cleanup runs either way;
    // the flag is sticky, covering every writer this process retired.
    if (session_writer.unsaved_writes_at_teardown) return error.UnsavedSessionWrites;
}

/// Worktree hygiene: drop orphaned worktree checkouts (> 7 days, except the
/// GC keep-list of claimed crash-recovery targets) and sync git metadata in
/// the current workspace. Fire-and-forget — every step is already
/// best-effort, so the caller only decides WHERE it runs (background thread
/// during startup, inline when the thread cannot spawn). `keep` lists
/// worktree DIRECTORY NAMES borrowed from `recovered` in `run` — the caller
/// joins this thread before freeing them.
fn runWorktreeHygiene(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, cwd: []const u8, keep: []const []const u8) void {
    vcs.gcOrphanedWorktrees(gpa, io, home_dir, vcs.worktree_retention_ns, if (keep.len > 0) keep else null);
    if (vcs.isRepo(gpa, io, cwd)) {
        vcs.worktreePrune(gpa, io, cwd) catch |err| {
            log.warn("vcs.startup_prune.failed err={s}", .{@errorName(err)});
        };
    }
}

/// Run the startup orphan-key prune against a fully-built deletion allowlist.
/// Every allowlist append is a `try`: the list is the fail-closed side of the
/// prune — one swallowed allocation failure would shorten it, and a provider
/// missing from the list has its stored key treated as an orphan and deleted.
/// Returns the removed key names (gpa-owned, appended to `removed_names`).
fn pruneOrphanKeysAtStartup(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    loaded: config.Config,
    removed_names: *std.ArrayList([]const u8),
) !u32 {
    var valid_names: std.ArrayList([]const u8) = .empty;
    defer valid_names.deinit(gpa);
    for (config.allBuiltinLabels()) |label| {
        try valid_names.append(gpa, label);
    }
    for (loaded.providers) |p| {
        try valid_names.append(gpa, p.name);
    }
    if (loaded.provider_name) |name| {
        try valid_names.append(gpa, name);
    }
    if (loaded.dynamic_provider_id) |id| {
        try valid_names.append(gpa, id);
    }
    var reg = models.loadRegistryCached(gpa, io, home_dir);
    defer reg.deinit(gpa);
    for (reg.providers) |p| {
        try valid_names.append(gpa, p.id);
    }
    return auth.pruneOrphanKeys(gpa, io, home_dir, valid_names.items, removed_names);
}

fn resolveLogPath(gpa: std.mem.Allocator, env: anytype) ![]u8 {
    if (env.get("ZAY_LOG_FILE")) |path| return gpa.dupe(u8, path);
    const home = try resolveHome(gpa, env) orelse return error.HomeNotSet;
    // Platform-correct base: Windows -> %APPDATA%\zay, POSIX -> ~/.config/zay.
    const base = try paths.platformConfigDir(gpa, home);
    errdefer gpa.free(base);
    const log_path = try std.fs.path.join(gpa, &.{ base, "zay.log" });
    gpa.free(base);
    return log_path;
}

/// G1a: parse `ZAY_LOG_STDERR_LEVEL` (err|warn|info|debug). Defaults to
/// `warn` in release, `err` in debug — stderr is the TUI-adjacent stream, so
/// G1a: parse `ZAY_LOG_STDERR_LEVEL` (err|warn|info|debug). Returns null when
/// the env var is absent — the caller distinguishes "explicitly set" (which
/// restores full stderr output even when a toast sink is installed) from the
/// default. The default level is `warn` in release, `err` in debug — stderr is
/// the TUI-adjacent stream, so `warn` is the highest default that won't
/// routinely tear a frame.
fn resolveStderrLevel(env: anytype) ?std.log.Level {
    if (env.get("ZAY_LOG_STDERR_LEVEL")) |raw| {
        const LevelMap = struct { name: []const u8, level: std.log.Level };
        const map = [_]LevelMap{
            .{ .name = "debug", .level = .debug },
            .{ .name = "info", .level = .info },
            .{ .name = "warn", .level = .warn },
            .{ .name = "err", .level = .err },
        };
        for (map) |m| {
            if (std.ascii.eqlIgnoreCase(raw, m.name)) return m.level;
        }
    }
    return null;
}

/// P2: parse `ZAY_LOG_MAX_BYTES` (decimal). Defaults to the logger's built-in
/// cap (`logger.default_max_bytes`) so the env fallback and the API default can
/// never diverge. Bad input falls back to the default rather than disabling
/// rotation silently.
fn resolveMaxBytes(env: anytype) u64 {
    if (env.get("ZAY_LOG_MAX_BYTES")) |raw| {
        if (std.fmt.parseInt(u64, raw, 10)) |n| {
            if (n > 0) return n;
        } else |_| {}
    }
    return logger.default_max_bytes;
}

/// Resolve the home directory that anchors Zay's global tree (config,
/// sessions DB, worktrees, logs). Returns null when no usable home exists —
/// `run` then fails fast with `error.HomeNotSet` instead of letting a bogus
/// home plant the global tree inside the user's project.
///
/// Env precedence is platform-correct:
///   - Windows: USERPROFILE first (the canonical home; %APPDATA% is derived
///     from it). HOME is a foreign variable — it only appears in git-bash /
///     MSYS2 / CI-style environments, and an override pointing at the project
///     root used to plant `AppData/Roaming/zay/` inside the user's repo.
///   - POSIX: HOME first, as is conventional.
/// A set-but-relative value is rejected: it would resolve against the launch
/// directory and anchor the global tree inside the user's project.
fn resolveHome(
    gpa: std.mem.Allocator,
    env: anytype,
) std.mem.Allocator.Error!?[]u8 {
    const primary: ?[]const u8 = if (os.is_windows)
        env.get("USERPROFILE")
    else
        env.get("HOME");
    const candidate: ?[]const u8 = if (primary != null)
        primary
    else
        (if (os.is_windows) env.get("HOME") else env.get("USERPROFILE"));
    if (candidate) |home| {
        if (std.fs.path.isAbsolute(home)) {
            const dup = try gpa.dupe(u8, home);
            return dup;
        }
    }
    return null;
}

test "runWorktreeHygiene: empty home and missing cwd are safe no-ops" {
    const gpa = std.testing.allocator;
    // Empty home: gcOrphanedWorktrees returns before touching the FS. A
    // missing cwd makes the `git rev-parse` probe fail closed (isRepo ->
    // false), so worktreePrune never spawns — the startup thread body's idle
    // path is fully hermetic here (crash + leak coverage, no git effects).
    runWorktreeHygiene(gpa, std.testing.io, "", "zay-hygiene-nonexistent-dir", &.{});
}

test "resolveHome: platform-canonical var wins, relative rejected" {
    const gpa = std.testing.allocator;
    // resolveHome is platform-branched at compile time (os.is_windows), so
    // only the active host's branch runs; both are still type-checked.
    if (os.is_windows) {
        // USERPROFILE (canonical) beats a foreign, project-root HOME override —
        // the exact scenario that planted AppData/Roaming/zay in a repo.
        var map = std.process.Environ.Map.init(gpa);
        defer map.deinit();
        try map.put("USERPROFILE", "C:/Users/tester");
        try map.put("HOME", "C:/Github/zay");
        const home = try resolveHome(gpa, map);
        defer if (home) |h| gpa.free(h);
        try std.testing.expect(home != null);
        try std.testing.expect(paths.pathsEqual(home.?, "C:/Users/tester"));

        // A set-but-relative USERPROFILE is rejected fail-closed, even when
        // HOME looks valid: a broken canonical var must not be silently
        // second-guessed.
        var map2 = std.process.Environ.Map.init(gpa);
        defer map2.deinit();
        try map2.put("USERPROFILE", "relative/path");
        try map2.put("HOME", "C:/Users/tester");
        try std.testing.expect(try resolveHome(gpa, map2) == null);
    } else {
        // HOME is canonical on POSIX.
        var map = std.process.Environ.Map.init(gpa);
        defer map.deinit();
        try map.put("HOME", "/home/tester");
        const home = try resolveHome(gpa, map);
        defer if (home) |h| gpa.free(h);
        try std.testing.expect(home != null);
        try std.testing.expect(paths.pathsEqual(home.?, "/home/tester"));

        // A set-but-relative HOME is rejected fail-closed.
        var map2 = std.process.Environ.Map.init(gpa);
        defer map2.deinit();
        try map2.put("HOME", "relative/path");
        try map2.put("USERPROFILE", "/home/tester");
        try std.testing.expect(try resolveHome(gpa, map2) == null);
    }

    // Neither variable set: no home at all.
    var empty = std.process.Environ.Map.init(gpa);
    defer empty.deinit();
    try std.testing.expect(try resolveHome(gpa, empty) == null);
}

/// The default system prompt, composed at comptime from the shared
/// system-common.md template and the platform shell fragment (system-pwsh.md
/// on Windows, system-bash.md elsewhere).
pub fn defaultSystemPrompt() []const u8 {
    return comptime @embedFile("prompts/system-common.md") ++ "\n\n" ++
        (if (os.is_windows)
            @embedFile("prompts/system-pwsh.md")
        else
            @embedFile("prompts/system-bash.md"));
}

/// Handle `zay --version`. Returns true when the flag was present and the
/// version was printed (the caller returns immediately). Iterates args via the
/// cross-platform `iterateAllocator` wrapper on `Args` (WTF-8 on Windows,
/// UTF-8 elsewhere). `--version` is matched on ANY arg, so `zay some-cmd
/// --version` also prints the version — a deliberate deviation from
/// first-arg-only conventions (see plan note).
fn handleVersionFlag(init: std.process.Init, gpa: std.mem.Allocator) !bool {
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version")) {
            var buf: [256]u8 = undefined;
            var writer = std.Io.File.stdout().writer(init.io, &buf);
            defer writer.interface.flush() catch {};
            try writer.interface.print("zay {s}\n", .{build_version});
            return true;
        }
    }
    return false;
}

/// Handle `zay --strict`: scan both skill roots (global + project) with the
/// production loader, print one line per violation plus a summary to stdout,
/// and exit 1 when any violation was found (0 otherwise). The TUI never
/// starts, so this doubles as a CI lint for a repo's `.agents/skills` tree.
fn handleStrictScanFlag(init: std.process.Init, gpa: std.mem.Allocator, home_dir: []const u8, cwd: []const u8) !bool {
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    var found = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--strict")) {
            found = true;
            break;
        }
    }
    if (!found) return false;

    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buf);
    defer writer.interface.flush() catch {};

    var report: skill.ScanReport = .{ .writer = &writer.interface };
    const skills = try skill.loadProjectReported(gpa, init.io, home_dir, cwd, &report);
    defer skill.deinitAll(gpa, skills);

    try writer.interface.print("skill scan: {d} violation(s)\n", .{report.count});
    // `process.exit` is noreturn and skips defers — flush BEFORE exiting or
    // the violation lines are lost exactly when they matter.
    writer.interface.flush() catch {};
    if (report.count > 0) std.process.exit(1);
    return true;
}

// Guards the test-root listing below: a file whose `test` blocks are not
// reachable from a test binary is compiled (or not) with its tests silently
// never running — the suite reports success for work it did not do. This
// test walks `src/`, computes the transitive `@import` closure of both test
// roots (`src/root.zig` here, `src/main.zig` for the executable's own test
// binary in build.zig), and fails — naming the file — when a test-bearing
// file is outside it. Adding a file with tests then FORCES the registration
// that the listing alone left to memory. Named-module imports (`@import("zay")`)
// and std imports do not resolve under `src/` and are skipped.
test "every file with test blocks under src/ is reachable from a test root" {
    const io = std.testing.io;

    // Scratch memory for the walk, closure, and file texts: freed in one
    // shot, no per-container bookkeeping. (An arena over the page allocator
    // keeps the testing allocator's leak check free of transient noise.)
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The module's root directory is `src/` (build.zig roots the module at
    // src/root.zig), so this file's compiler path carries no directory
    // component. Walking "src" relative to the process cwd matches the same
    // build-root assumption src/tui/test_fixture.zig already makes when it
    // parks fixtures under .zig-cache/tmp.
    const src_dir_path = "src";

    var test_bearing: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var imports_of: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    var reachable: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;

    try stack.append(arena, src_dir_path);
    while (stack.pop()) |dir_path| {
        var dir = try std.Io.Dir.openDir(.cwd(), io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            switch (entry.kind) {
                .directory => try stack.append(arena, try std.fs.path.join(arena, &.{ dir_path, entry.name })),
                .file => if (std.mem.endsWith(u8, entry.name, ".zig")) {
                    try files.append(arena, try std.fs.path.join(arena, &.{ dir_path, entry.name }));
                },
                else => {},
            }
        }
    }

    // Read every file once, remember which bear `test` blocks, and collect
    // their literal imports (all @import calls in src/ are string literals).
    for (files.items) |path| {
        const text = try std.Io.Dir.readFileAlloc(.cwd(), io, path, arena, .limited(4 << 20));
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const trimmed = std.mem.trim(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "test ") or std.mem.eql(u8, trimmed, "test {")) {
                try test_bearing.append(arena, path);
                break;
            }
        }
        var list: std.ArrayList([]const u8) = .empty;
        var cursor: usize = 0;
        while (std.mem.indexOfPos(u8, text, cursor, "@import(\"")) |at| {
            const name_start = at + "@import(\"".len;
            const name_end = std.mem.indexOfScalarPos(u8, text, name_start, '"') orelse break;
            try list.append(arena, text[name_start..name_end]);
            cursor = name_end + 1;
        }
        try imports_of.put(arena, path, list);
    }

    // Transitive closure over the two test-binary roots in build.zig. The
    // seeds go through the same `join` as the walked keys: map keys compare
    // bytes, so the literal "src/root.zig" would miss the Windows key
    // "src\root.zig" and the closure would silently be empty.
    const seed_stems = [_][]const u8{ "root.zig", "main.zig" };
    for (seed_stems) |stem| {
        const seed = try std.fs.path.join(arena, &.{ src_dir_path, stem });
        if (!imports_of.contains(seed)) {
            std.debug.print("test root not walked under src/: {s} (build.zig and this guard disagree)\n", .{seed});
            return error.TestUnexpectedResult;
        }
        try queue.append(arena, seed);
    }
    while (queue.pop()) |path| {
        if (reachable.contains(path)) continue;
        try reachable.put(arena, path, {});
        const file_imports = imports_of.get(path) orelse continue;
        // A file import always resolves against the importing file's own
        // directory (Zig's import rule); `dirname` of a file at the src/
        // root is `src` itself, so root-file imports like
        // "mcp/mock_server.zig" land identically. `resolve` normalizes `..`
        // so imports like "../test_util.zig" (src/context/rules.zig) or
        // "../mcp/registry_bridge.zig" (src/tools/registry.zig) map onto the
        // walked file keys. Resolving against `src` first instead would
        // mis-credit a same-named root file over the real sibling (e.g.
        // tools/registry.zig's "skill.zig").
        const dir_of_file = std.fs.path.dirname(path) orelse src_dir_path;
        for (file_imports.items) |import_name| {
            const target = try std.fs.path.resolve(arena, &.{ dir_of_file, import_name });
            if (imports_of.contains(target) and !reachable.contains(target)) {
                try queue.append(arena, target);
            }
        }
    }

    // Every test-bearing file must be in the closure.
    for (test_bearing.items) |path| {
        if (!reachable.contains(path)) {
            try missing.append(arena, path);
        }
    }
    if (missing.items.len > 0) {
        for (missing.items) |path| {
            std.debug.print("unreachable test file: {s} (add it to src/root.zig's test root or a module in its import closure)\n", .{path});
        }
        return error.TestUnexpectedResult;
    }
}

test {
    _ = @import("mcp/mock_server.zig");
    _ = @import("plugin_package.zig");
    _ = @import("plugin_store.zig");
    _ = @import("tui/widgets/plugins_status.zig");
    std.testing.refAllDecls(@This());
    // The TUI tests moved out of `tui.zig` into `src/tui/tests.zig`; reference
    // the file here so its test blocks are compiled into the test run (a file
    // only referenced lazily — e.g. `pub const tests` on `tui.zig` — is never
    // analyzed, and its tests silently never run).
    _ = @import("tui/tests.zig");
    // Lane crash recovery: the manifest storage leaf and the recovery
    // orchestration own inline tests; referenced here per the
    // silent-test-discovery rule.
    _ = @import("session/lane_manifest.zig");
    _ = @import("session/review_runs.zig");
    _ = @import("tui/lanes/recovery.zig");
    _ = @import("tui/bounded_list.zig");
    _ = @import("tui/style.zig");
    _ = @import("tui/text_fit.zig");
    _ = @import("tui/widgets/status_bar.zig");
    _ = @import("tui/widgets/message.zig");
    _ = @import("tui/widgets/transcript.zig");
    // The telemetry engine (token velocity EMA + context meter) is a new
    // module; reference it here so its inline tests compile into the run
    // (AGENTS.md test-runner quirk: a file only referenced lazily is never
    // analyzed and its tests silently never run).
    _ = @import("tui/telemetry.zig");
    // Queue management was extracted from `tui.zig`; reference the extracted
    // module directly so its inline mirror/steering tests cannot disappear
    // behind the lazy production import.
    _ = @import("tui/queue.zig");
    _ = @import("tui/lane_inbox.zig");
    _ = @import("lua/root.zig");
    _ = @import("lua/execution.zig");
    _ = @import("lua/state.zig");
    _ = @import("lua/bridge.zig");
    _ = @import("lua/sandbox.zig");
    _ = @import("lua/manifest.zig");
    _ = @import("lua/manager.zig");
    _ = @import("lua/concurrency_tests.zig");
    _ = @import("lua/events.zig");
    // The text-tool-call recovery module (T1). Pure module, only consumed by
    // the agent at call sites — reference it explicitly so its exhaustive
    // unit tests run (silent-drop guard per AGENTS.md §Test runner quirks).
    _ = @import("ai/text_tool_call.zig");
    _ = @import("ai/model_compat.zig");
    // Cross-dialect tool-call argument hygiene leaf; referenced explicitly so
    // its inline tests run (silent-drop guard per AGENTS.md §Test runner quirks).
    _ = @import("ai/tool_call_args.zig");
    // The scripted provider seam is imported lazily through `ai.zig`; import
    // it directly so its socket-free agent tests are part of this test root.
    _ = @import("ai/scripted_client.zig");
    _ = @import("ai/provider_headers.zig");
    _ = @import("ai/json.zig");
    _ = @import("ai/openai_request.zig");
    _ = @import("ai/responses_request.zig");
    _ = @import("ai/responses_events.zig");
    _ = @import("ai/response_policy.zig");
    _ = @import("ai/reasoning_effort.zig");
    _ = @import("ai/stream_part.zig");
    _ = @import("tools/executor_safety.zig");
    _ = @import("tools/executor_validation.zig");
    // Temp-file prefix SSOT between the spill/script writers and the startup
    // pruner; referenced explicitly so its lockstep test runs.
    _ = @import("tools/temp_files.zig");
    // Shared shell-capture machinery (bounded-tail Sink, child drainer)
    // extracted from bash_exec/pwsh_exec; referenced explicitly so its
    // inline tests run (silent-drop guard).
    _ = @import("tools/capture_sink.zig");
    // Shared shell-tool implementation (shell.Impl over the bash/pwsh
    // backends); referenced explicitly so its inline tests run
    // (silent-drop guard).
    _ = @import("tools/shell.zig");
    // Shared HTTP plumbing (buffers, media types, status predicates);
    // referenced explicitly so its inline tests run.
    _ = @import("http.zig");
    // Idle-lane notice SSOT shared by mode/turn lifecycle; referenced
    // explicitly so its byte-pinning test runs.
    _ = @import("tui/lanes.zig");
    // Platform-tolerant path comparison root leaf (extracted from
    // tui/lanes.zig); referenced explicitly so its inline tests run.
    _ = @import("paths.zig");
    // Shared `@`/`$` sigil-token scanner leaf (extracted from at_mention.zig
    // and skill.zig); referenced explicitly so its inline tests run.
    _ = @import("sigil_query.zig");
    // Mention parsing and message-assembly tests live outside the production
    // module; reference them directly so their test declarations are analyzed.
    _ = @import("at_mention_tests.zig");
    _ = @import("agent/compactor.zig");
    _ = @import("agent/queue.zig");
    // Agent-bound queue operations (enqueue/drain/steer/clear over the owner's
    // queue fields), extracted from agent.zig; referenced explicitly so its
    // inline tests run.
    _ = @import("agent/queue_ops.zig");
    // Agent workspace scoping leaf (S5 lane-worktree borrow + its mutex),
    // extracted from agent.zig; referenced explicitly so its inline tests run.
    _ = @import("agent/workspace.zig");
    // Agent per-turn continuation policy (tool-call budget + stop knobs),
    // extracted from agent.zig; referenced explicitly so its inline tests run.
    _ = @import("agent/turn_budget.zig");
    // Agent tool-batch seam (ExecutorService wiring + ToolCallObserver bridge),
    // extracted from agent.zig; referenced explicitly so its inline tests run.
    _ = @import("agent/tool_batch.zig");
    // Agent text tool-call recovery seam (T3: collect/recover/inject window),
    // extracted from agent.zig; referenced explicitly so its inline tests run.
    _ = @import("agent/text_recovery.zig");
    // Agent skill-context ops seam (dirty-flag lifecycle, persistence,
    // inventory events, skill-result admission), extracted from agent.zig;
    // referenced explicitly so its inline tests run.
    _ = @import("agent/skill_context_ops.zig");
    // Agent message ops seam (take/append/make message cluster + takeToolResults),
    // extracted from agent.zig; referenced explicitly so its inline tests run.
    _ = @import("agent/message_ops.zig");
    // Agent compaction ops seam (Env callbacks, swap/watermark compaction,
    // reload/replace conversation), extracted from agent.zig; referenced
    // explicitly so its inline tests run.
    _ = @import("agent/compaction_ops.zig");
    // Agent run-loop spoke (turn finalization policy tests, #815.7) and the
    // git-shadow snapshotter; both were reachable only transitively through
    // agent.zig, so inline tests added here would be silently dropped.
    _ = @import("agent/run_loop.zig");
    _ = @import("agent/snapshotter.zig");
    _ = @import("auth/keyring.zig");
    _ = @import("config/database_backend.zig");
    _ = @import("config/plugin_tests.zig");
    _ = @import("config/provider.zig");
    _ = @import("db.zig");
    _ = @import("db/http_transport.zig");
    _ = @import("models/registry.zig");
    _ = @import("tools/database.zig");
    // Session type leaves (id/project-key validation) and the entry payload
    // serializer; only transitively imported through session.zig before, so
    // their inline tests were never analyzed (silent-drop guard).
    _ = @import("session/types.zig");
    _ = @import("session/serialize.zig");
    // Plugin tool-metadata capture leaf; same transitive-only situation
    // through the lua subtree.
    _ = @import("lua/tool_snapshot.zig");
}
