//! App lifecycle entrypoints — deinit and the periodic tick handler.
//!
//! Pulled out of `tui.zig` (R6.3 of `_pm/Projects/tui-split`) — free functions
//! taking `*App` so the two directions of the `App`/module boundary stay clean:
//! the function reads `App` fields and calls pub methods; `tui.zig` keeps a
//! one-line delegate so existing inline tests resolve via the struct.

const std = @import("std");
const frame_geometry = @import("frame_geometry.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui = @import("../tui.zig");
const agent_mod = @import("../agent.zig");
const BoundedList = @import("bounded_list.zig").BoundedList;
const agent_worker = @import("agent_worker.zig");
const auth = @import("../auth/store.zig");
const blackhole = @import("../tui/blackhole.zig");
const provider_model = @import("provider_model.zig");
const registry_job = @import("registry_job.zig");
const diff_lifecycle = @import("diff_lifecycle.zig");
const mode_lifecycle = @import("mode_lifecycle.zig");
const compaction_lifecycle = @import("compaction_lifecycle.zig");
const lane_lifecycle = @import("lane_lifecycle.zig");
const lane_recovery = @import("lanes/recovery.zig");
const turn_lifecycle = @import("turn_lifecycle.zig");
const background_delivery = @import("background_delivery.zig");
const toast = @import("toast.zig");
const git_label_job = @import("git_label_job.zig");
const plugin_store_job = @import("plugin_store_job.zig");
const vcs = @import("../vcs.zig");
const at_search_mod = @import("at_search.zig");
const search_mod = @import("../search.zig");

const App = tui.App;

const log = std.log.scoped(.tui);

/// Heartbeat counter for `handleTick` — debug-level diagnostics only.
var tick_heartbeat: u64 = 0;
const RootWidget = tui.RootWidget;
const Thread = tui.Thread;
const max_threads = tui.max_threads;

/// Tear down every lane, background job, picker, cache, and input buffer.
/// Called once at clean exit (or when switching to a new `initRuntime` session).
pub fn deinitApp(self: *App) void {
    log.info("shutdown.app.begin", .{});
    self.input_undo.deinit(self.gpa);
    std.debug.assert(self.threads.len() > 0);
    std.debug.assert(self.threads.len() <= max_threads);

    // Stop all worker threads first; nothing below may dereference a live
    // worker while it is still running.
    deinitWorkersTop(self);
    log.info("shutdown.workers.done", .{});

    // Shared services that other teardown steps may reference during cleanup.
    deinitSharedServices(self);
    log.info("shutdown.services.done", .{});

    // Heap-owned UI and lane state. Order mirrors init: search/inputs last,
    // lanes second-to-last, bridge/limiter absolute last.
    deinitOwnedState(self);
    log.info("shutdown.app.done", .{});

    self.* = undefined;
}

/// Cancel every lane's in-flight turn and naming operation.  Background lanes
/// may still be running, so cancelling their futures joins them before the App
/// goes away.
fn deinitWorkersTop(self: *App) void {
    for (self.threads.slice()) |lane| {
        if (lane.worker_context) |*worker| worker.requestCancel();
        if (lane.cancel_job) |job| {
            // The job owns the turn future; cancelling the job task joins the
            // worker unwind (bounded by the capture teardown's SIGKILL
            // escalation) and releases both frames.
            _ = job.task.cancel(self.io);
            self.gpa.destroy(job);
            lane.cancel_job = null;
        } else if (lane.turn_future) |*future| {
            _ = future.cancel(self.io);
            lane.turn_future = null;
        }
        self.cancelLaneNaming(lane);
    }
}

/// Tear down background jobs, pickers, providers, managers, and the lane
/// bridge / request limiter.  Workers are already joined, so nothing here can
/// be blocked on a permit or a bridge response.
fn deinitSharedServices(self: *App) void {
    // Jobs hold a stable lane generation, so this is independent of
    // lane/agent teardown order.
    if (self.background) |manager| {
        manager.deinit();
        self.gpa.destroy(manager);
        self.background = null;
    }
    for (self.background_modal_state.pending.items) |*delivery| self.freeDelivery(delivery);
    self.background_modal_state.pending.deinit(self.gpa);
    // The cache holds owned copies (not manager memory), so freeing it after
    // the manager teardown is order-independent.
    if (self.background_modal_state.cache) |*c| c.deinit(self.gpa);
    self.background_modal_state.cache = null;

    log.info("shutdown.jobs.begin", .{});
    cancelAllJobs(self);
    log.info("shutdown.pickers.begin", .{});
    self.pickers.tree.deinit();
    self.pickers.search.deinit(self.gpa);
    self.pickers.links.deinit(self.gpa);
    self.pickers.models.deinit(self.gpa);

    auth.freeApiKeyMap(self.gpa, &self.provider_state.api_keys);
    if (self.provider_state.modelsdev_registry) |*r| {
        r.deinit(self.gpa);
        self.provider_state.modelsdev_registry = null;
    }
    if (self.provider_state.picker.entries.len > 0) {
        self.gpa.free(self.provider_state.picker.entries);
        self.provider_state.picker.entries = &.{};
    }

    log.info("shutdown.mcp.begin", .{});
    self.mcp_manager.deinit(self.io);
    log.info("shutdown.mcp.done", .{});
    self.plugin_store.deinit(self.gpa);
    if (self.cached_approval_command.len > 0) {
        self.gpa.free(self.cached_approval_command);
        self.cached_approval_command = &.{};
    }
    self.cached_approval = null;
    self.plugin_manager.deinit();
    self.tool_registry.deinit(self.gpa);
    self.gpa.destroy(self.tool_registry);
    self.theme_registry.deinit(self.gpa);
    // `cached_config` is arena-backed (`config_arena`) and freed by its owner
    // (root.zig) only after `tui.run` — and therefore this teardown — has
    // completed. No config deinit here: every borrow above has already been
    // released, and freeing arena slices with `gpa` would be a foreign free.

    // No worker is blocked on the bridge or holds a permit now.
    if (self.lane_bridge) |bridge| {
        self.gpa.destroy(bridge);
        self.lane_bridge = null;
    }
    if (self.request_limiter) |limiter| {
        self.gpa.destroy(limiter);
        self.request_limiter = null;
    }
    if (self.local_lane_db) |*cached| {
        cached.deinit(self.gpa);
        self.local_lane_db = null;
    }
}

/// Tear down per-lane owned data and UI input buffers.  Lanes are destroyed
/// after their dependent state (resume lists, search state) is freed.
fn deinitOwnedState(self: *App) void {
    self.closeAtSearch();
    self.clearLanesState();

    self.resumeClear();
    self.resumeClearFolds();
    // `resumeClear` only clears items (keeps capacity for the next open);
    // the backing array itself is freed here. Nothing populated the list in
    // tests before, so the missing deinit was latent.
    self.resume_summaries.deinit(self.gpa);
    self.resume_folded_projects.deinit(self.gpa);

    // Non-empty labels are always heap-allocated by `loadGitLabel`; the
    // empty default is a literal, so guard on length before freeing.
    if (self.metrics.git_label.len > 0) self.gpa.free(self.metrics.git_label);
    if (self.metrics.diff_cache()) |raw| self.gpa.free(raw);
    if (self.last_terminal_title) |title| self.gpa.free(title);

    for (self.threads.slice()) |lane| {
        lane.deinit(self.gpa);
        self.gpa.destroy(lane);
    }
    std.debug.assert(self.threads.len() <= max_threads);
    self.threads.deinit();

    self.diff.deinit(self.gpa);
    self.inputs.input.deinit();
    self.inputs.palette.deinit();
    self.inputs.comment.deinit();
    self.inputs.paste_stash.deinit(self.gpa);

    self.provider_state.key_input.deinit(self.gpa);
    self.input_buffers.settings_text.deinit(self.gpa);
    self.input_buffers.mcp_url.deinit(self.gpa);
    self.input_buffers.plugin_store_url.deinit(self.gpa);
    self.input_buffers.session_rename_text.deinit(self.gpa);
    self.input_buffers.project_root_text.deinit(self.gpa);
    if (self.host_id.len > 0) self.gpa.free(self.host_id);
    if (self.pending_resume) |*pending| pending.deinit(self.gpa);
}

/// Periodic frame-level tick: drain agent events, model loads, diff refreshes,
/// lanes naming, background completion, spinner animation, and the black-hole
/// intro. Re-schedules itself when work is still pending.
pub fn handleTick(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    std.debug.assert(root.app.threads.len() > 0);
    std.debug.assert(root.app.threads.len() <= max_threads);

    // A `/exit` command (or any confirmed quit) activates on the next tick
    // rather than waiting for a follow-up keypress. This is load-bearing on
    // Windows: some pty backends (including Windows Terminal) do not deliver
    // the trailing event after an exit command, so relying on it would leave
    // the loop running forever. The next loop iteration is always processed.
    if (root.app.quit_gate.isConfirmed()) {
        log.info("shutdown.request source=command", .{});
        ctx.quit = true;
        ctx.consume_event = true;
        return;
    }
    // An armed prompt older than the double-press window is stale: clear it
    // so the hint stops promising an exit that a late press will not perform.
    var visible_change = root.app.quit_gate.expire(std.Io.Timestamp.now(root.app.getIo(), .awake));

    // UI-thread heartbeat (~1.5s cadence at the 30ms tick): proves the event
    // loop is alive when reported alongside input breadcrumbs — see AGENTS.md
    // "vxfw Windows input-thread death".
    tick_heartbeat +%= 1;
    if (tick_heartbeat % 50 == 0) log.debug("heartbeat tick #{d} mode={s}", .{ tick_heartbeat, @tagName(root.app.mode) });
    root.app.refreshClockSnapshots();
    root.app.refreshApprovalCache();

    // A lane switch changes the active branch, so arm a debounced refresh.
    // `thread` is a pointer, so this is a cheap identity compare — no polling.
    if (root.app.git_label_thread != root.app.thread) {
        root.app.git_label_thread = root.app.thread;
        armGitLabelRefresh(root.app);
    }

    // Lazy MCP connect: trigger once after the UI is responsive so startup
    // doesn't block on subprocess spawn / handshake / tool discovery.
    if (root.mcp_connect_pending) {
        root.mcp_connect_pending = false;
        provider_model.refreshMcpTools(root.app);
    }

    visible_change = try serviceGitLabelRefresh(root.app) or visible_change;
    visible_change = try drainAgentEvents(root, ctx) or visible_change;
    // Converge interrupted turns whose async teardown finished (after events,
    // so the worker's terminal event drives the machine's own transition when
    // it wins the race; the drain then only checkpoints and restarts).
    visible_change = try turn_lifecycle.drainTurnCancels(root.app) or visible_change;
    // Update the velocity EMA + context meter on the UI tick (lockless: the UI
    // thread is the sole writer; worker threads only append to the transcript
    // via the already-synchronized event queue). `streamed_bytes / 4` is the
    // chars/4 token estimate. `.awake` is CLOCK_MONOTONIC (`.monotonic` does
    // not exist in Zig 0.16).
    {
        const now_ns = std.Io.Timestamp.now(root.app.getIo(), .awake).nanoseconds;
        const alpha = root.app.cached_config.tui.velocity_smoothing_alpha;
        root.app.metrics.telemetry.updateVelocity(now_ns, root.app.metrics.streamed_bytes / 4, alpha);
        if (root.app.liveRuntime()) |rt| {
            root.app.metrics.context_tokens_used = agent_mod.currentContextTokens(&rt.agent);
            root.app.metrics.context_tokens_max = rt.agent.context_window_tokens;
        }
        root.app.metrics.driver_workspace_path = if (root.app.threads.len() > 0)
            if (root.app.threads.at(0).agent) |a| a.workspaceBorrow() else null
        else
            null;
    }
    visible_change = try expireToasts() or visible_change;
    visible_change = try drainModelsAndMcp(root) or visible_change;
    visible_change = try drainDiffAndCompactions(root) or visible_change;
    visible_change = try drainBackgroundAndLanes(root) or visible_change;
    visible_change = try drainAtSearch(root) or visible_change;

    try advanceAnimations(root, &visible_change);
    try scheduleDiffRefreshIfPending(root, ctx);
    advanceBlackholeIfVisible(root, &visible_change);
    updateTerminalTitleAndAttention(root.app, ctx);

    if (decideShouldTick(root)) {
        try ctx.tick(decideTickIntervalMs(root), root.widget());
    } else {
        root.app.metrics.loading_tick_active = false;
    }

    if (visible_change) {
        ctx.consumeAndRedraw();
    } else {
        ctx.consumeEvent();
    }
}

pub fn updateTerminalTitleAndAttention(app: *App, ctx: *vxfw.EventContext) void {
    const is_approval = app.permissionPending();
    const cur_activity = app.thread.turn_view.activity;
    const was_busy = switch (app.last_activity) {
        .idle => false,
        else => true,
    };
    const is_busy = switch (cur_activity) {
        .idle => false,
        else => true,
    };

    if (!app.is_focused) {
        // Turn completed while unfocused
        if (was_busy and !is_busy) {
            ctx.addCmd(.{ .notify = .{ .title = "Zay", .body = "Agent completed response" } }) catch {};
        }
        // Tool approval requested while unfocused
        if (is_approval and !app.last_permission_pending) {
            ctx.addCmd(.{ .notify = .{ .title = "Zay", .body = "Tool execution requires approval" } }) catch {};
        }
    }

    app.last_activity = cur_activity;
    app.last_permission_pending = is_approval;

    // Format dynamic terminal title
    var lane_idx: usize = 1;
    for (app.threads.slice(), 0..) |lane, idx| {
        if (lane == app.thread) {
            lane_idx = idx + 1;
            break;
        }
    }
    const total_lanes = app.threads.len();

    const state_str: []const u8 = if (is_approval)
        "waiting approval"
    else switch (cur_activity) {
        .idle => "idle",
        .awaiting_model => "contacting model",
        .thinking => "thinking",
        .writing_response => "generating",
        .calling_tools => "running tool",
    };

    const raw_session_name = if (app.thread.title) |t| (if (t.len > 0) t else "new session") else "new session";
    var clean_session_buf: [128]u8 = undefined;
    var clean_len: usize = 0;
    for (raw_session_name) |b| {
        if (clean_len >= clean_session_buf.len) break;
        if (b < 0x20 or b == 0x7f or (b >= 0x80 and b <= 0x9f)) {
            clean_session_buf[clean_len] = ' ';
        } else {
            clean_session_buf[clean_len] = b;
        }
        clean_len += 1;
    }
    const session_name = clean_session_buf[0..clean_len];

    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "zay — {s} [lane {d}/{d}] ({s})", .{ session_name, lane_idx, total_lanes, state_str }) catch return;

    if (app.last_terminal_title == null or !std.mem.eql(u8, app.last_terminal_title.?, title)) {
        const owned_title = app.gpa.dupe(u8, title) catch return;
        if (app.last_terminal_title) |prev| app.gpa.free(prev);
        app.last_terminal_title = owned_title;
        ctx.setTitle(owned_title) catch {};
    }
}

/// Drain at-search async events (indexing completion, background fuzzy search).
fn drainAtSearch(root: *RootWidget) !bool {
    return at_search_mod.drainAtSearch(root.app);
}

/// Expire toasts on the UI thread. Returns true if any toast expired or remains visible.
fn expireToasts() !bool {
    return toast.global.expire();
}

/// Service the lane bridge and drain model / MCP notification state.
fn drainModelsAndMcp(root: *RootWidget) !bool {
    // A blocked worker posts no agent events, so the bridge must be serviced
    // every tick to make it progress.
    lane_lifecycle.drainParkedLanesJob(root.app);
    lane_lifecycle.serviceLaneBridge(root.app);
    var visible_change = false;
    if (try provider_model.drainModelLoad(root.app)) visible_change = true;
    if (try provider_model.drainCodexLogin(root.app)) visible_change = true;
    if (try registry_job.drain(root.app)) visible_change = true;
    if (try plugin_store_job.drain(root.app)) visible_change = true;
    if (provider_model.drainMcpNotifications(root.app)) visible_change = true;
    if (provider_model.drainMcpConnects(root.app)) visible_change = true;
    // A registry sync refused mid-turn (connect/disconnect landing while a
    // lane turn was in flight) retries on the first quiet tick.
    if (provider_model.retryPendingMcpSync(root.app)) visible_change = true;
    return visible_change;
}

/// Drain diff refresh, lane naming, and manual compaction state.
fn drainDiffAndCompactions(root: *RootWidget) !bool {
    var visible_change = false;
    if (try root.app.drainDiffRefresh()) visible_change = true;
    if (try root.app.drainLaneNaming()) visible_change = true;
    if (try compaction_lifecycle.drainManualCompactions(root.app)) visible_change = true;
    return visible_change;
}

/// Poll background jobs and deliver buffered completions to lanes / spawners.
/// Also refreshes the background modal's cached display data (the draw path
/// renders the cache verbatim — it never touches the manager or log files).
fn drainBackgroundAndLanes(root: *RootWidget) !bool {
    var visible_change = false;
    if (try root.app.pollBackgroundJobs()) visible_change = true;
    if (background_delivery.refreshBackgroundModalCache(root.app, false)) visible_change = true;
    if (try root.app.deliverPendingBackground()) visible_change = true;
    if (try lane_lifecycle.deliverPendingLaneCompletions(root.app)) visible_change = true;
    return visible_change;
}

/// Return true when `lane` is currently visible in the viewport (either the
/// active tab or one of the tiled split-pane columns).
pub fn isLaneVisible(app: *const App, lane: *const Thread) bool {
    if (lane == app.thread) return true;
    const threads = app.threads.slice();
    for (app.frame_geometry.split_rects[0..app.frame_geometry.split_rect_count]) |rect| {
        if (rect.lane_index < threads.len and threads[rect.lane_index] == lane) {
            return true;
        }
    }
    return false;
}

/// Advance spinner frames when a visible lane turn or manual compaction is active.
fn advanceAnimations(root: *RootWidget, visible_change: *bool) !void {
    if (root.app.cached_config.tui.animations == .off) {
        root.spinner_tick_accum = 0;
        return;
    }
    var visible_turn_active = false;
    for (root.app.threads.slice()) |lane| {
        if (isLaneVisible(root.app, lane) and lane.turn.isActive()) {
            visible_turn_active = true;
            break;
        }
    }
    const spinner_active = visible_turn_active or
        compaction_lifecycle.manualCompactActive(root.app) or
        lane_lifecycle.anyAsyncWorktreeActive(root.app) or
        root.app.at_search == .indexing;
    if (spinner_active) {
        root.spinner_tick_accum += RootWidget.drain_tick_ms;
        const threshold: u32 = if (root.app.cached_config.tui.animations == .reduced)
            240 // slow spinner in reduced motion mode
        else
            RootWidget.spinner_tick_threshold_ms;
        if (root.spinner_tick_accum >= threshold) {
            root.spinner_tick_accum = 0;
            root.app.advanceLoadingFrame();
            visible_change.* = true;
        }
    } else {
        root.spinner_tick_accum = 0;
    }
}

/// If a diff refresh was requested, schedule it once the debounce threshold passes.
fn scheduleDiffRefreshIfPending(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    if (root.diff_refresh_pending) {
        root.diff_tick_accum += RootWidget.drain_tick_ms;
        if (root.diff_tick_accum >= RootWidget.diff_tick_threshold_ms) {
            root.diff_tick_accum = 0;
            root.diff_refresh_pending = false;
            try root.app.scheduleDiffRefresh();
            try ensureTick(root, ctx);
        }
    } else {
        root.diff_tick_accum = 0;
    }
}

/// Advance the black-hole intro animation when it is visible.
fn advanceBlackholeIfVisible(root: *RootWidget, visible_change: *bool) void {
    if (root.app.cached_config.tui.animations != .full) {
        root.blackhole_tick_accum = 0;
        return;
    }
    if (frame_geometry.isBlackholeVisible(root.app)) {
        // Carry the remainder so the average interval tracks ~24 fps even
        // though the host tick (30 ms) is coarser than the frame interval.
        root.blackhole_tick_accum += RootWidget.drain_tick_ms;
        while (root.blackhole_tick_accum >= blackhole.frame_interval_ms) {
            root.blackhole_tick_accum -= blackhole.frame_interval_ms;
            root.app.advanceBlackholeFrame();
            visible_change.* = true;
        }
    } else {
        root.blackhole_tick_accum = 0;
    }
}

/// The App-level async-job families covered by the generic Job(T) module
/// (src/tui/job.zig). Adding a family arm without wiring its checks into the
/// switches below fails to compile — tick exhaustiveness is enforced, not
/// remembered.
pub const JobFamily = enum { diff_refresh, registry_refresh, model_load, codex_login, git_label, plugin_store, worktree_add, parked_lanes };

/// Any of the Job(T) families needs a tick to start or drain.
pub fn anyJobActive(app: *const App) bool {
    inline for (std.meta.fields(JobFamily)) |field| {
        const family: JobFamily = @enumFromInt(field.value);
        if (jobFamilyActive(app, family)) return true;
    }
    return false;
}

fn jobFamilyActive(app: *const App, comptime family: JobFamily) bool {
    return switch (family) {
        .diff_refresh => app.metrics.diff_loading(),
        .registry_refresh => registry_job.active(app),
        .model_load => app.pickers.models.load == .loading,
        .codex_login => provider_model.codexLoginActive(app),
        .git_label => gitLabelRefreshActive(app),
        .plugin_store => plugin_store_job.active(app),
        .worktree_add => lane_lifecycle.anyAsyncWorktreeActive(app),
        .parked_lanes => lane_lifecycle.anyParkedLanesRefreshActive(app),
    };
}

/// Join and dispose every Job(T) family (app teardown). The families are
/// independent — each cancel joins only its own worker.
pub fn cancelAllJobs(app: *App) void {
    inline for (std.meta.fields(JobFamily)) |field| {
        const family: JobFamily = @enumFromInt(field.value);
        log.info("shutdown.job.begin family={s}", .{field.name});
        switch (family) {
            .diff_refresh => diff_lifecycle.cancelDiffRefresh(app),
            .registry_refresh => registry_job.cancel(app),
            .model_load => provider_model.cancelModelLoad(app),
            .codex_login => provider_model.cancelCodexLogin(app),
            .git_label => cancelGitLabelJob(app),
            .plugin_store => plugin_store_job.cancel(app),
            .worktree_add => lane_lifecycle.cancelAsyncWorktreeJob(app),
            .parked_lanes => lane_lifecycle.cancelParkedLanesJob(app),
        }
        log.info("shutdown.job.done family={s}", .{field.name});
    }
}

/// Decide whether another tick should be scheduled.  Each named variable
/// corresponds to one logical reason for continued polling.
pub fn decideShouldTick(root: *RootWidget) bool {
    const turn_active = root.app.anyTurnActive();
    const turn_cancel_pending = turn_lifecycle.turnCancelActive(root.app);
    const any_job_active = anyJobActive(root.app);
    const blackhole_visible = frame_geometry.isBlackholeVisible(root.app) and (root.app.cached_config.tui.animations == .full);
    const diff_refresh_pending = root.diff_refresh_pending;
    const background_active = root.app.backgroundActive();
    const naming_active = root.app.namingActive();
    const mcp_connect_pending = root.app.mcp_manager.hasPendingConnects();
    const mcp_refresh_pending = root.app.mcp_manager.hasPendingRefreshes();
    const manual_compact_active = compaction_lifecycle.manualCompactActive(root.app);
    const toasts_visible = toast.global.hasExpiringToasts();

    const at_search_active = atSearchActive(root.app);
    const quit_active = root.app.quit_gate.isActive();

    return turn_active or
        turn_cancel_pending or
        any_job_active or
        blackhole_visible or
        diff_refresh_pending or
        background_active or
        naming_active or
        mcp_connect_pending or
        mcp_refresh_pending or
        root.app.mcp_manager.hasPendingDestroys() or
        manual_compact_active or
        toasts_visible or
        at_search_active or
        quit_active;
}

fn atSearchActive(app: *App) bool {
    return switch (app.at_search) {
        .indexing => true,
        .open => |o| blk: {
            if (!app.at_search.debounceExpired(app.io)) break :blk true;
            if (o.searching) break :blk true;
            if (o.kind == .file) {
                const current_hash = search_mod.hashQuery(o.query);
                if (o.last_query_hash == null or o.last_query_hash.? != current_hash) {
                    break :blk true;
                }
            }
            break :blk false;
        },
        .closed => false,
    };
}

/// Per-lane byte budget for drain-to-empty: events applied beyond this budget
/// wait for the next tick. Only `response_delta`/`thinking_delta` payload lengths
/// count toward this budget (they are the hot path); `tool_call_finished`,
/// `delta_end`, and `tool_delta` are infrequent and small and do not count.
const drain_byte_budget: usize = 64 * 1024;

/// Drain all agent events queued on every lane's worker and project them onto
/// the relevant lane's thread state. Returns true when any visible state changed.
pub fn drainAgentEvents(root: *RootWidget, ctx: *vxfw.EventContext) !bool {
    var visible_change = false;
    var refresh_diff = false;
    const active = root.app.thread;
    // Each lane runs its own turn: every callee below is lane-targeted
    // (applyAgentEvent, lane.turn_view), so nothing here may scope-swap
    // `app.thread` — the de-swap invariant. `active` is only the event
    // source for the visibility gate and the velocity gauge.
    for (root.app.threads.slice()) |lane| {
        const worker = if (lane.worker_context) |*wc| wc else continue;
        std.debug.assert(lane.agent != null);

        // Per-lane drain-to-empty loop: drain a bounded batch, process it,
        // then re-drain until the queue is empty or the byte budget is hit.
        // This lets a fast burst catch up in one tick rather than trickling
        // across frames.
        var lane_bytes: usize = 0;
        while (true) {
            var batch: BoundedList(*agent_mod.Agent.Event, agent_worker.event_batch_max) = .{};
            try worker.queue.drainIntoBounded(worker.io, &batch);
            if (batch.len() == 0) break;

            for (batch.slice()) |event_ptr| {
                defer worker.gpa.destroy(event_ptr);
                defer event_ptr.deinit(worker.gpa);

                // Count applied content bytes toward this lane's budget before
                // the visibility gate so background lanes also respect it.
                switch (event_ptr.*) {
                    .response_delta, .thinking_delta => |text| lane_bytes += text.len,
                    else => {},
                }

                // Accumulate the ACTIVE lane's response-delta and thinking-delta
                // bytes for the velocity gauge. The active lane is the one the
                // user watches, so only it feeds the gauge. The gauge is fed
                // `streamed_bytes / 4` (chars/4 estimate) on the tick.
                if (lane == active) {
                    switch (event_ptr.*) {
                        .response_delta => |text| root.app.metrics.streamed_bytes += text.len,
                        .thinking_delta => |text| root.app.metrics.streamed_bytes += text.len,
                        else => {},
                    }
                }

                // A discarded (interrupted) turn's events are swallowed inside
                // applyAgentEvent — the Turn machine refuses to project them.
                // A failing projection is swallowed too: the queue already
                // popped the whole batch, so an abort could neither restore it
                // nor free the untouched remainder (the drain loop is each
                // event's sole owner from the pop onward; the queue's
                // discardAll is the teardown-time analogue). The defers above
                // free this event on every path; losing one projection beats
                // losing the rest of the batch and the tick.
                const changed = root.app.applyAgentEvent(lane, event_ptr.*) catch |err| {
                    log.warn("drain: applyAgentEvent failed: {s}", .{@errorName(err)});
                    continue;
                };
                const visible = isLaneVisible(root.app, lane);
                if (changed and visible) visible_change = true;
                if (lane != active) {
                    if (visible and lane.turn_view.awaitingOutput()) {
                        ensureTick(root, ctx) catch |err| {
                            root.app.metrics.loading_tick_active = false;
                            log.warn("drain: re-tick scheduling failed: {s}", .{@errorName(err)});
                        };
                    }
                    continue;
                }
                switch (event_ptr.*) {
                    .tool_call_finished => {
                        refresh_diff = true;
                        armGitLabelRefresh(root.app);
                    },
                    else => {},
                }
                if (lane.turn_view.awaitingOutput()) {
                    ensureTick(root, ctx) catch |err| {
                        // ensureTick armed the flag before scheduling; with
                        // the tick refused it would never fire, so un-arm and
                        // let the next frame retry.
                        root.app.metrics.loading_tick_active = false;
                        log.warn("drain: re-tick scheduling failed: {s}", .{@errorName(err)});
                    };
                }
            }

            if (lane_bytes >= drain_byte_budget) break;
        }
    }
    // Reset the velocity accumulator once the active lane's turn is no longer
    // generating text or reasoning (turn end / new turn / tool call), so the
    // next turn's delta is computed from a clean base and the `-|` underflow
    // guard in updateVelocity sees a clean reset.
    const is_generating = switch (active.turn_view.activity) {
        .writing_response, .thinking => true,
        else => false,
    };
    if (!is_generating) {
        root.app.metrics.streamed_bytes = 0;
    }
    if (refresh_diff) {
        root.diff_refresh_pending = true;
    }
    return visible_change;
}

/// Pin vxfw focus to the root widget before destroying a runtime. The focused
/// TextField's userdata can point into the dying runtime's memory; once it is
/// deinit'd, FocusHandler.update can no longer find it in the surface tree,
/// leaves the focus path empty, and the next key event crashes (vendored
/// App.zig:594). Root is always drawn and
/// runtime-independent, so pinning here is safe. Best-effort: tests have no
/// framework handle wired.
pub fn pinFocusToRoot(app: *App) void {
    if (app.fw_app) |fw| {
        if (app.root_widget) |root| fw.wants_focus = root;
    }
}

/// Re-target focus to the main prompt input after a teardown + overlay close.
/// The input is App-owned (stable across runtimes) and drawn in `.normal`.
pub fn focusPrimaryInput(app: *App) void {
    if (app.fw_app) |fw| fw.wants_focus = app.inputs.input.widget();
}

/// The stock mode transitions an event wrapper can request, one arm per
/// App-level helper. Each arm's follow-up duties (input pairing inside the
/// helper, focus re-route here) are owned by `transitionMode` — call sites
/// no longer repeat the flip → syncFocus pair by hand (#292 part 2).
pub const ModeAction = enum {
    /// Ctrl+F / `/search`: open transcript search.
    open_search,
    /// Slash or Ctrl+K: open the command menu.
    open_command_menu,
    /// Esc: leave the current mode.
    cancel,
};

/// Perform a stock mode transition and its follow-up duties in one call:
/// the App-level flip (which owns the input pairing via `App.setMode`) plus
/// the focus re-route. Returns false when the action declined (Esc in
/// `.normal` has nothing to cancel), leaving the key for later handlers;
/// on true the caller consumes and redraws. Sync runs AFTER the helper
/// returns, so helper-internal re-entries (e.g. `cancelMode` reopening the
/// command menu from `.lanes`) land on the final mode's widget.
pub fn transitionMode(root: *RootWidget, ctx: *vxfw.EventContext, action: ModeAction) !bool {
    const app = root.app;
    const handled = switch (action) {
        .open_search => blk: {
            try app.openSearch();
            break :blk true;
        },
        .open_command_menu => blk: {
            try app.openCommandMenu();
            break :blk true;
        },
        .cancel => try app.cancelMode(),
    };
    if (!handled) return false;
    try syncFocus(root, ctx);
    return true;
}

/// Route focus to the correct widget for the current mode, derived from
/// `mode_lifecycle.modeTextInputSlot` so focus targeting and text-input slot
/// routing share one exhaustive classifier.
pub fn syncFocus(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    const app = root.app;
    const target = switch (mode_lifecycle.modeTextInputSlot(app)) {
        .prompt => app.inputs.input.widget(),
        .palette => if (app.mode == .session_picker and app.nav.session_action != .browsing)
            // Session sub-states (rename/delete/blocked/project-root) handle
            // keys via the command router — keep focus on root so the palette
            // input doesn't swallow printable keys.
            root.widget()
        else
            app.inputs.palette.widget(),
        .diff_comment => diff_lifecycle.diffFocusTarget(root),
        // Inline form buffers and non-text overlays keep focus on root (it
        // owns key handling via captureEvent and avoids focusing an undrawn
        // palette input).
        .provider_key, .settings_value, .session_rename, .session_project_root, .mcp_url, .plugin_store_url, .none => root.widget(),
    };
    try ctx.requestFocus(target);
}

/// Compute the tick interval in ms. Uses a coarser 250ms cadence when the
/// tick loop is kept alive solely by background bash jobs with no active turn,
/// animation, or interactive async work.
pub fn decideTickIntervalMs(root: *RootWidget) u32 {
    const base_interval: u32 = switch (root.app.cached_config.tui.animations) {
        .full => RootWidget.drain_tick_ms,
        .reduced => 120,
        .off => 250,
    };
    const fast_reason = root.app.anyTurnActive() or
        turn_lifecycle.turnCancelActive(root.app) or
        anyJobActive(root.app) or
        (frame_geometry.isBlackholeVisible(root.app) and root.app.cached_config.tui.animations == .full) or
        root.diff_refresh_pending or
        root.app.namingActive() or
        root.app.mcp_manager.hasPendingConnects() or
        root.app.mcp_manager.hasPendingRefreshes() or
        root.app.mcp_manager.hasPendingDestroys() or
        compaction_lifecycle.manualCompactActive(root.app) or
        toast.global.hasExpiringToasts() or
        atSearchActive(root.app);
    if (!fast_reason and root.app.backgroundActive()) {
        return @max(base_interval, 250);
    }
    return base_interval;
}

/// Schedule the shared animation/drain tick if one isn't already pending.
/// Drives the spinner, agent-event draining, and the black-hole intro.
pub fn ensureTick(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    if (root.app.metrics.loading_tick_active) return;
    root.app.metrics.loading_tick_active = true;
    root.spinner_tick_accum = 0;
    try ctx.tick(decideTickIntervalMs(root), root.widget());
}

/// Submit the current input: enter closes a picker, command runs the
/// selected action, and normal mode starts a turn with the input text.
pub fn submit(root: *RootWidget, ctx: *vxfw.EventContext) !void {
    if (try root.app.submitMode()) {
        try syncFocus(root, ctx);
        // Keep the tick alive to drain an async model load or diff refresh
        // (e.g. the cold-start "Loading diff…" the /diff command kicked off),
        // or a turn a command started directly (e.g. /sync conflict
        // resolution injects one).
        if (root.app.thread.turn.isActive() or
            root.app.pickers.models.load == .loading or
            root.app.metrics.diff_loading() or
            root.app.mcp_manager.hasPendingConnects() or
            root.app.mcp_manager.hasPendingRefreshes() or
            compaction_lifecycle.manualCompactActive(root.app) or
            gitLabelRefreshActive(root.app) or
            root.app.quit_gate.isConfirmed())
        {
            try ensureTick(root, ctx);
        }
        ctx.consumeAndRedraw();
        return;
    }
    if (!try root.app.beginSubmit()) return;
    try ensureTick(root, ctx);
    ctx.consumeAndRedraw();
}

const git_label_debounce_ms: u64 = 150;

/// Mark the status-bar git branch label for a debounced background refresh.
/// The generation makes a result from a previous lane/session harmless.
pub fn armGitLabelRefresh(app: *App) void {
    app.git_label_dirty = true;
    app.git_label_generation +%= 1;
    const now = std.Io.Timestamp.now(app.io, .awake);
    app.git_label_refresh_deadline = .{
        .nanoseconds = now.nanoseconds + @as(i96, git_label_debounce_ms) * std.time.ns_per_ms,
    };
}

/// Return true while a label refresh needs a tick to start or drain.
pub fn gitLabelRefreshActive(app: *const App) bool {
    return app.git_label_dirty or app.git_label_job != null;
}

fn gitLabelDebounceExpired(app: *const App) bool {
    const deadline = app.git_label_refresh_deadline orelse return true;
    const now = std.Io.Timestamp.now(app.io, .awake);
    return now.nanoseconds >= deadline.nanoseconds;
}

fn gitLabelCwd(app: *const App) ?[]const u8 {
    if (app.liveRuntime()) |runtime| return runtime.cwd;
    if (app.thread.engine.idle.workingPath()) |path| return path;
    return null;
}

/// Drain a finished worker and start the next debounced request when needed.
/// Git never runs on the UI thread; only bounded state transitions happen here.
pub fn serviceGitLabelRefresh(app: *App) !bool {
    const visible_change = drainGitLabelJob(app);
    if (app.git_label_job != null) return visible_change;
    if (!app.git_label_dirty) return visible_change;
    if (!gitLabelDebounceExpired(app)) return visible_change;

    const cwd = gitLabelCwd(app) orelse {
        app.git_label_dirty = false;
        app.git_label_refresh_deadline = null;
        return visible_change;
    };
    const worker = app.gpa.create(git_label_job.Worker) catch |err| {
        log.warn("git label refresh start failed err={s}", .{@errorName(err)});
        app.git_label_dirty = false;
        app.git_label_refresh_deadline = null;
        return visible_change;
    };
    worker.* = .{
        .gpa = app.gpa,
        .io = app.io,
        .cwd = app.gpa.dupe(u8, cwd) catch |err| {
            app.gpa.destroy(worker);
            log.warn("git label refresh start failed err={s}", .{@errorName(err)});
            app.git_label_dirty = false;
            app.git_label_refresh_deadline = null;
            return visible_change;
        },
    };
    // Arm the App field first — Job.spawn captures the arm's address — then
    // spawn. On failure the arm is dropped and its two allocations freed by
    // hand (no errdefers to fight).
    app.git_label_job = .{ .job = .{}, .worker = worker, .generation = app.git_label_generation };
    app.git_label_job.?.job.spawn(app.io, worker, git_label_job.run) catch |err| {
        app.gpa.free(worker.cwd);
        app.gpa.destroy(worker);
        app.git_label_job = null;
        log.warn("git label refresh start failed err={s}", .{@errorName(err)});
        app.git_label_dirty = false;
        app.git_label_refresh_deadline = null;
        return visible_change;
    };
    app.git_label_dirty = false;
    app.git_label_refresh_deadline = null;
    return visible_change;
}

/// Stop and join the label worker before App-owned state is released.
fn cancelGitLabelJob(app: *App) void {
    if (app.git_label_job) |*arm| {
        // Join the worker; the label it produced is discarded (freed).
        if (arm.job.cancel(app.io)) |raw| app.gpa.free(raw);
        app.gpa.free(arm.worker.cwd);
        app.gpa.destroy(arm.worker);
        app.git_label_job = null;
    }
    app.git_label_dirty = false;
    app.git_label_refresh_deadline = null;
}

/// Adopt a completed label only if it still belongs to the active lane.
/// Results from a superseded lane are freed without touching the UI state.
fn drainGitLabelJob(app: *App) bool {
    const arm = &(app.git_label_job orelse return false);
    if (!arm.job.isDone()) return false;

    const generation = arm.generation;
    const label = arm.job.adopt(app.io);
    // Free the worker (and its cwd copy) after adoption — the label was
    // allocated with the same gpa and survives independently.
    app.gpa.free(arm.worker.cwd);
    app.gpa.destroy(arm.worker);
    app.git_label_job = null;

    if (generation != app.git_label_generation) {
        if (label) |raw| app.gpa.free(raw);
        return false;
    }

    const next_label: []const u8 = label orelse "";
    const changed = !std.mem.eql(u8, next_label, app.metrics.git_label);
    if (!changed) {
        if (label) |raw| app.gpa.free(raw);
    } else {
        if (app.metrics.git_label.len > 0) app.gpa.free(app.metrics.git_label);
        app.metrics.git_label = next_label;
    }
    app.git_label_dirty = false;
    app.git_label_refresh_deadline = null;
    return changed;
}

test "atSearchActive tracks the popup lifecycle states" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // Closed popup: nothing to tick for.
    try std.testing.expect(!atSearchActive(&app));

    // An indexing scan always wants ticks.
    app.at_search = .{ .indexing = .{ .kind = .file } };
    try std.testing.expect(atSearchActive(&app));
    app.at_search.close(gpa);

    // An in-flight async search wants ticks regardless of debounce.
    app.at_search = .{ .open = .{ .kind = .skill, .searching = true } };
    try std.testing.expect(atSearchActive(&app));
    app.at_search.close(gpa);

    // A settled skill popup (no search in flight, debounce expired) does not.
    app.at_search = .{ .open = .{ .kind = .skill } };
    try std.testing.expect(!atSearchActive(&app));
    app.at_search.close(gpa);
    try std.testing.expect(app.at_search == .closed);
}

test "anyJobActive clears once the git label is no longer dirty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A fresh app is git_label_dirty by default — the label has never been
    // fetched — so exactly one job family is pending until the first
    // refresh consumes the flag.
    try std.testing.expect(anyJobActive(&app));
    app.git_label_dirty = false;
    // With the label clean and no other families armed (diff idle, no
    // registry/model/login/plugin jobs), nothing is left to poll.
    try std.testing.expect(!anyJobActive(&app));
}

test "updateTerminalTitleAndAttention emits title command and notifies when unfocused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    var ctx: vxfw.EventContext = .{
        .io = io,
        .alloc = arena.allocator(),
        .cmds = .empty,
    };

    // 1. Initial title update in idle state
    updateTerminalTitleAndAttention(&app, &ctx);
    try std.testing.expect(app.last_terminal_title != null);
    try std.testing.expect(std.mem.indexOf(u8, app.last_terminal_title.?, "idle") != null);
    try std.testing.expect(ctx.cmds.items.len > 0);

    // 2. State changes to writing_response
    app.thread.turn_view.activity = .{ .writing_response = 0 };
    updateTerminalTitleAndAttention(&app, &ctx);
    try std.testing.expect(std.mem.indexOf(u8, app.last_terminal_title.?, "generating") != null);

    // 3. Unfocused: transitioning back to idle emits notification
    app.is_focused = false;
    app.thread.turn_view.activity = .idle;
    const cmds_before = ctx.cmds.items.len;
    updateTerminalTitleAndAttention(&app, &ctx);
    try std.testing.expect(ctx.cmds.items.len > cmds_before);
    var found_notify = false;
    for (ctx.cmds.items[cmds_before..]) |cmd| {
        if (cmd == .notify) found_notify = true;
    }
    try std.testing.expect(found_notify);
}

test "idle key event does not arm loading_tick_active (#566)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // Ensure blackhole_visible, initial git label refresh, and stale global toasts do not keep decideShouldTick true.
    toast.global.clear();
    app.git_label_dirty = false;
    app.frame_geometry.blackhole_visible = false;
    app.metrics.loading_tick_active = false;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    try std.testing.expect(!decideShouldTick(&root));
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    try @import("event_router.zig").captureEvent(&app, &root, &ctx, .{ .key_press = .{ .codepoint = 'a' } });
    try std.testing.expect(!app.metrics.loading_tick_active);
}

test "streamed delta on visible dual worker lane marks visible_change = true (#566)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    const worker_lane = try gpa.create(Thread);
    worker_lane.* = .{
        .title = try gpa.dupe(u8, "worker"),
        .agent = &agent,
        .engine = .{ .idle = .{ .working = .{ .branch = try gpa.dupe(u8, "zay/w1"), .path = try gpa.dupe(u8, "/tmp/w1") } } },
        .worker_context = .{ .gpa = gpa, .io = io },
    };
    try app.threads.append(worker_lane);

    // .tab mode: worker_lane is off-screen.
    app.split_mode = .tab;
    app.frame_geometry.split_rect_count = 0;
    try std.testing.expect(!isLaneVisible(&app, worker_lane));

    // .dual mode: worker_lane is in split_rects[1].
    app.split_mode = .dual;
    app.frame_geometry.split_rects[0] = .{ .row = 0, .col = 0, .width = 80, .height = 20, .lane_index = 0 };
    app.frame_geometry.split_rects[1] = .{ .row = 0, .col = 80, .width = 80, .height = 20, .lane_index = 1 };
    app.frame_geometry.split_rect_count = 2;
    try std.testing.expect(isLaneVisible(&app, worker_lane));

    // Start an active turn on worker_lane and push a streamed response delta.
    _ = worker_lane.turn.submit();
    const ev = try gpa.create(agent_mod.Agent.Event);
    ev.* = .{ .response_delta = try gpa.dupe(u8, "hello") };
    try worker_lane.worker_context.?.queue.push(io, gpa, ev);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const changed = try drainAgentEvents(&root, &ctx);
    try std.testing.expect(changed);
}

test "blackhole_visible is false when an overlay mode is active" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .logo, "zay", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    app.mode = .normal;
    try std.testing.expect(frame_geometry.computeFrameGeometry(&app, ctx, 80, 24, "").blackhole_visible);

    app.mode = .settings;
    try std.testing.expect(!frame_geometry.computeFrameGeometry(&app, ctx, 80, 24, "").blackhole_visible);
}

test "decideTickIntervalMs uses coarse 250ms cadence when only background jobs are active" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.cached_config.tui.animations = .full;
    app.frame_geometry.blackhole_visible = false;
    app.git_label_dirty = false;
    toast.global.dismiss();

    var root: RootWidget = .{ .app = &app };
    try std.testing.expectEqual(RootWidget.drain_tick_ms, decideTickIntervalMs(&root));

    // When background work is the only active reason (no active turn or animation),
    // decideTickIntervalMs backs off to 250ms instead of polling at 30ms.
    try app.background_modal_state.pending.append(gpa, .{
        .owner_generation = 0,
        .notice = try gpa.dupe(u8, "bg"),
        .message = null,
    });
    try std.testing.expectEqual(@as(u32, 250), decideTickIntervalMs(&root));
}
