//! Background models.dev registry refresh. `openProviderPicker` installs the
//! disk-cached registry synchronously (never network — a blocking HTTP fetch
//! on the UI thread froze the whole TUI on slow networks) and starts this job
//! so newly added providers still appear without waiting for the 24h cache
//! TTL. Structurally cloned from the model_loader_job pattern: job struct,
//! `done` atomic polled by the tick, future owned by App state.

const std = @import("std");
const log = std.log.scoped(.tui);
const modelsdev = @import("../models/registry.zig");
const provider_model = @import("provider_model.zig");
const tui = @import("../tui.zig");

const App = tui.App;

/// Worker context for the registry fetch. Heap-allocated; `run` owns it and
/// frees it (and the home_dir copy) before returning.
pub const Worker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Owned copy: the focused lane's runtime may park mid-fetch, and the
    /// registry load reads/writes the cache under home_dir.
    home_dir: []u8,
};

/// Worker entry point for `Job(modelsdev.Registry).spawn`. `loadOrFetchRegistry`
/// never errors (it falls back to cache/vendored/builtins), so the job's
/// result is always a fully-initialized Registry.
pub fn run(worker: *Worker) modelsdev.Registry {
    const registry = modelsdev.loadOrFetchRegistry(worker.gpa, worker.io, worker.home_dir);
    const gpa = worker.gpa;
    gpa.free(worker.home_dir);
    gpa.destroy(worker);
    return registry;
}

/// Kick off a background refresh. No-op when one is already running or there
/// is no live runtime / home dir (headless tests, idle lanes).
pub fn start(app: *App) !void {
    if (app.provider_state.registry_refresh == .loading) return;
    const runtime = app.liveRuntime() orelse return;
    if (runtime.home_dir.len == 0) return;

    const worker = try app.gpa.create(Worker);
    errdefer app.gpa.destroy(worker);
    const home = try app.gpa.dupe(u8, runtime.home_dir);
    errdefer app.gpa.free(home);
    worker.* = .{ .gpa = app.gpa, .io = app.io, .home_dir = home };

    // Arm the union first (Job's spawn captures `&job.done` inside it), then
    // spawn. On spawn failure the errdefers above free home + worker exactly
    // once — no manual frees here (the AGENTS.md double-free rule) — and the
    // union resets to `.idle` so no `.loading` state survives with a
    // disarmed job (the cancelModelLoad UB class).
    app.provider_state.registry_refresh = .{ .loading = .{ .job = .{} } };
    app.provider_state.registry_refresh.loading.job.spawn(app.io, worker, run) catch |err| {
        app.provider_state.registry_refresh = .idle;
        return err;
    };
}

/// Poll the job; once it signals completion, adopt the fresh registry.
/// Returns true when a redraw is needed.
pub fn drain(app: *App) !bool {
    if (app.provider_state.registry_refresh != .loading) return false;
    if (!app.provider_state.registry_refresh.loading.job.isDone()) return false;

    const registry = app.provider_state.registry_refresh.loading.job.adopt(app.io);
    app.provider_state.registry_refresh = .idle;
    adoptRefreshedRegistry(app, registry);
    return true;
}

/// Swap in a freshly fetched registry. The adoption protocol is three named
/// steps, in a fixed order, each guarding one borrow hazard:
///
///     install → rebindDynamicFormHandle → rebuild entries → free old registry
///
/// (1) rebind: an open `.dynamic` form handle holds a Provider by value whose
///     strings point into the OLD registry — re-resolve against the new one;
/// (2) rebuild BEFORE the free: the merged picker entries borrow the old
///     registry's string storage too;
/// (3) free old LAST — and if the rebuild failed (OOM), invalidate the
///     still-installed old entries first, or they would dangle here.
pub fn adoptRefreshedRegistry(app: *App, registry: modelsdev.Registry) void {
    var old = app.provider_state.modelsdev_registry;
    app.provider_state.modelsdev_registry = registry;

    rebindDynamicFormHandle(app);

    provider_model.rebuildProviderEntries(app) catch |err| {
        log.warn("registry.refresh.rebuild_failed err={s}", .{@errorName(err)});
        provider_model.invalidateProviderEntries(app);
    };
    if (old) |*o| o.deinit(app.gpa);
}

/// Adoption step 1: re-resolve an open `.dynamic` form handle against the
/// freshly installed registry, or drop the form when the provider vanished
/// from it (same cleanup as cancelMode's form branch). `.builtin` handles
/// are enum values and `.config` handles borrow cached_config — both pass
/// through untouched.
fn rebindDynamicFormHandle(app: *App) void {
    if (app.provider_state.picker.stage != .form) return;
    const handle = app.provider_state.picker.form_handle orelse return;
    if (handle != .dynamic) return;

    const rebound: ?modelsdev.Provider = if (app.provider_state.modelsdev_registry) |*reg|
        reg.lookup(handle.dynamic.id)
    else
        null;
    if (rebound) |fresh| {
        app.provider_state.picker.form_handle = .{ .dynamic = fresh };
    } else {
        app.provider_state.picker.stage = .list;
        app.provider_state.picker.form_handle = null;
        app.provider_state.key_input.clearRetainingCapacity();
    }
}

/// Cancel + join an in-flight refresh (app teardown). `Future.cancel` is
/// "await with a cancelation request" — it blocks until the task returns, so
/// the registry it hands back is fully initialized and owned by us; nobody
/// will drain it, so free it wholesale.
pub fn cancel(app: *App) void {
    if (app.provider_state.registry_refresh == .loading) {
        var registry = app.provider_state.registry_refresh.loading.job.cancel(app.io);
        registry.deinit(app.gpa);
        app.provider_state.registry_refresh = .idle;
    }
}

pub fn active(app: *const App) bool {
    return app.provider_state.registry_refresh == .loading;
}

test "start no-ops without a live runtime" {
    const test_helpers = @import("test_helpers.zig");
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Focused idle lane: no runtime, so start must arm nothing.
    try test_helpers.addIdleFocusedLane(gpa, &app, "regjob");
    try start(&app);
    try std.testing.expect(app.provider_state.registry_refresh == .idle);
}

test "cancel on idle state is a no-op" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    cancel(&app);
    try std.testing.expect(app.provider_state.registry_refresh == .idle);
}

test "drain returns false when idle" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try std.testing.expect(!try drain(&app));
    try std.testing.expect(!active(&app));
}

test "adoptRefreshedRegistry rebinds or drops a stale dynamic form handle" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Two independent registries: the open form handle borrows the first
    // one's string storage, the adopt must never leave it dangling.
    const reg_a = modelsdev.loadRegistryCached(gpa, std.testing.io, "");
    app.provider_state.modelsdev_registry = reg_a;
    try std.testing.expect(reg_a.providers.len > 0);
    const stale = reg_a.providers[0];
    var id_buf: [64]u8 = undefined;
    const id_len = @min(stale.id.len, id_buf.len);
    @memcpy(id_buf[0..id_len], stale.id[0..id_len]);
    const original_id = id_buf[0..id_len];

    app.provider_state.picker.stage = .form;
    app.provider_state.picker.form_handle = .{ .dynamic = stale };

    // Fresh registry still has the provider: the form rebinds into the NEW
    // storage and stays open.
    const reg_b = modelsdev.loadRegistryCached(gpa, std.testing.io, "");
    adoptRefreshedRegistry(&app, reg_b);
    try std.testing.expectEqual(@import("widgets/provider_picker.zig").Stage.form, app.provider_state.picker.stage);
    const handle = app.provider_state.picker.form_handle.?;
    try std.testing.expectEqualStrings(original_id, handle.dynamic.id);

    // Registry without the provider: the form is dropped back to the list.
    adoptRefreshedRegistry(&app, .{ .providers = &.{}, .models = &.{}, .strings = .empty });
    try std.testing.expectEqual(@import("widgets/provider_picker.zig").Stage.list, app.provider_state.picker.stage);
    try std.testing.expect(app.provider_state.picker.form_handle == null);
}

test "adoptRefreshedRegistry invalidates entries when the rebuild fails" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try tui.App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Installed entries that would dangle once the old registry is freed.
    app.provider_state.modelsdev_registry = modelsdev.loadRegistryCached(gpa, std.testing.io, "");
    try provider_model.rebuildProviderEntries(&app);
    try std.testing.expect(app.provider_state.picker.entries.len > 0);

    // Every rebuild failure must leave entries INVALIDATED (empty), never the
    // stale installed slice — it borrows the old registry being freed.
    var succeeded = false;
    var i: usize = 0;
    while (i < 128) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        app.gpa = failing.allocator();
        adoptRefreshedRegistry(&app, .{ .providers = &.{}, .models = &.{}, .strings = .empty });
        app.gpa = gpa;
        if (app.provider_state.picker.entries.len == 0) continue;
        succeeded = true;
        break;
    }
    try std.testing.expect(succeeded);
}
