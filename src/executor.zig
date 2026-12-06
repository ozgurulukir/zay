//! The ExecutorService module: runs batches of ToolCalls and produces ToolResults.

const std = @import("std");

const agent_mod = @import("agent.zig");
const ai = @import("ai.zig");
const background = @import("background.zig");
const db = @import("db.zig");
const lane_bridge = @import("tools/lane_bridge.zig");
const lane_tool = @import("tools/lane.zig");
const lua_mod = @import("lua/root.zig");
const lua_registry_bridge = @import("lua/registry_bridge.zig");
const mcp_client_mod = @import("mcp/client.zig");
const mcp_mod = @import("mcp/manager.zig");
const os = @import("os.zig");
const result_cache_mod = @import("tools/result_cache.zig");
const tool_results = @import("session/tool_results.zig");
const output_policy = @import("tools/output_policy.zig");
const session_writer_mod = @import("session/writer.zig");
const migration = @import("session/migration.zig");
const SessionBackend = @import("session/backend.zig").SessionBackend;
const tool_common = @import("tools/common.zig");
const schema_mod = @import("tools/schema.zig");
const skill_mod = @import("skill.zig");
const tools = @import("tools.zig");
const tool_display = @import("tools/display.zig");
const executor_safety = @import("tools/executor_safety.zig");
const executor_validation = @import("tools/executor_validation.zig");

// The public builtin registry intentionally blocks workspace commands. These
// tests exercise the retained internal lifecycle path explicitly instead.
const internal_lane_test_tools = [_]tools.Tool{ lane_tool.internal_tool, tools.shell_tool };

const assert = std.debug.assert;

/// The shell implementation namespace (`runContained` / `wantsBackground` /
/// `runBackground`), derived from `registry.shell_impl` so the executor and
/// the model-facing tool record can never select different shells.
const shell_impl = tools.shell_impl;

/// Wiring for the background-bash path: the shared manager plus a lane generation
/// identifying the lane the job belongs to (the manager hands it back at
/// completion so the UI can route the delivery to the right lane safely). Threaded in
/// by the agent only when a `BackgroundManager` is attached.
pub const BackgroundStart = struct {
    manager: *background.BackgroundManager,
    owner_generation: u64 = 1,
};

/// The output of one ToolCall, carrying both the LLM channel (the terse
/// observation that flows into history) and the human channel (display
/// label/body for the TUI) in one record.
pub const ToolResult = struct {
    /// LLM channel — the id this result is responding to.
    call_id: ai.CallId,
    /// LLM channel — the terse observation that flows into the assistant's
    /// next `tool` role message in history.
    content: []u8,
    /// Identity — the tool's name (e.g. "bash"). The TUI uses this to look
    /// up its display policy. Not strictly a channel — it's the same name
    /// the LM emitted.
    name: []u8,
    /// Human channel — the collapsed Display label.
    display_label: []u8,
    /// Human channel — label shown in place of `display_label` when expanded.
    display_expanded_label: ?[]u8,
    /// Human channel — the display body shown in the thread.
    display_body: []u8,
    /// Human channel — what `display_body` is (plain text or a diff). The TUI
    /// maps this to a draw style, overriding the per-tool-name policy.
    display_kind: tools.DisplayKind = .text,
    /// Human channel — stderr text rendered in red below the body, or null.
    stderr: ?[]u8,
    /// Human channel — overrides body styling to red at draw time.
    failed: bool,
    /// Human channel — wall time the call took (0 = unknown); displayed in
    /// the collapsed tool title (issue #488).
    duration_ms: u32 = 0,
    /// Human channel — process exit code (0 for success or non-shell tools).
    exit_code: u8 = 0,
    /// The tool completed an asynchronous handoff; do not ask the model for
    /// another response in this turn.
    end_turn: bool = false,

    pub fn deinit(self: *ToolResult, gpa: std.mem.Allocator) void {
        gpa.free(self.call_id.value);
        gpa.free(self.content);
        gpa.free(self.name);
        gpa.free(self.display_label);
        if (self.display_expanded_label) |label| gpa.free(label);
        gpa.free(self.display_body);
        if (self.stderr) |s| gpa.free(s);
        self.* = undefined;
    }

    /// The channels that persist into assistant history: the LLM-facing
    /// observation plus the pieces the TUI needs to render the collapsed
    /// tool call. Ownership of all three moves to the caller.
    pub const HistoryChannels = struct {
        content: []u8,
        call_id: ai.CallId,
        display_label: []u8,
    };

    /// Free the channels history persistence drops (identity and expanded
    /// display strings) and return the three that move into the history
    /// block. Split-owner next to `deinit`: adding a ToolResult field means
    /// deciding here whether it moves into history or is dropped, so the
    /// persistence path and teardown cannot drift apart.
    ///
    /// Afterwards the result is a deinit-safe shell (every field an empty
    /// slice or null) whose moved fields belong to the caller: store them on
    /// success, or free them and run `deinit` on the shell — both are exactly
    /// once per allocation on either path.
    pub fn takeHistoryChannels(self: *ToolResult, gpa: std.mem.Allocator) HistoryChannels {
        const moved = HistoryChannels{
            .content = self.content,
            .call_id = self.call_id,
            .display_label = self.display_label,
        };
        gpa.free(self.name);
        if (self.display_expanded_label) |label| gpa.free(label);
        gpa.free(self.display_body);
        if (self.stderr) |s| gpa.free(s);
        self.call_id = .{ .value = "" };
        self.content = "";
        self.name = "";
        self.display_label = "";
        self.display_expanded_label = null;
        self.display_body = "";
        self.stderr = null;
        return moved;
    }

    /// Build inputs for `ToolResult.init`. Split into "moved" (ownership
    /// transferred into the result on success; the caller keeps an `errdefer`
    /// for each until the call returns) and "borrowed" (`init` dupes these),
    /// so each call site states its intent explicitly instead of repeating
    /// the `call_id`/`name`/`stderr` dupe + struct-literal ladder inline.
    pub const Spec = struct {
        /// Borrowed; `init` dupes these.
        call_id: []const u8,
        name: []const u8,
        stderr: ?[]const u8 = null,
        /// MOVED into the result on success.
        content: []u8,
        display: tools.ToolDisplay,
        display_body: []u8,
        /// Copied by value.
        display_kind: tools.DisplayKind = .text,
        failed: bool = false,
        duration_ms: u32 = 0,
        exit_code: u8 = 0,
        end_turn: bool = false,
    };

    /// Centralized constructor. Dupes `call_id`/`name`/`stderr` and assembles
    /// the result, adopting the moved fields (`content`, `display`,
    /// `display_body`) on success. `init` frees only the bytes it allocates
    /// (the dupes) on its own error; the caller's `errdefer`s still own the
    /// moved fields on that path, so the two never double-free. This removes
    /// the per-call-site identity-dupe + struct-literal boilerplate.
    pub fn init(gpa: std.mem.Allocator, spec: Spec) std.mem.Allocator.Error!ToolResult {
        const call_id = try gpa.dupe(u8, spec.call_id);
        errdefer gpa.free(call_id);
        const name = try gpa.dupe(u8, spec.name);
        errdefer gpa.free(name);
        const stderr = if (spec.stderr) |s| try gpa.dupe(u8, s) else null;
        errdefer if (stderr) |s| gpa.free(s);

        return .{
            .call_id = .{ .value = call_id },
            .content = spec.content,
            .name = name,
            .display_label = spec.display.label,
            .display_expanded_label = spec.display.expanded_label,
            .display_body = spec.display_body,
            .display_kind = spec.display_kind,
            .stderr = stderr,
            .failed = spec.failed,
            .duration_ms = spec.duration_ms,
            .exit_code = spec.exit_code,
            .end_turn = spec.end_turn,
        };
    }
};

/// The narrow private callback interface ExecutorService uses to report
/// ToolCall lifecycle back to the agent. `on_finished` receives a const
/// pointer into the executor's already-allocated result slot — no
/// projection allocation. Generic over the consumer's context type so
/// the callbacks receive `*Ctx` directly (no `@ptrCast` at the seam).
pub fn ToolCallObserver(Ctx: type) type {
    return struct {
        ctx: *Ctx,
        on_started: *const fn (ctx: *Ctx, call: ai.ToolCall) anyerror!void,
        on_finished: *const fn (ctx: *Ctx, result: *const ToolResult) anyerror!void,
        approve_unsafe_bash: *const fn (ctx: *Ctx, call: ai.ToolCall, arg: []const u8) anyerror!bool,
        rejection_reason: ?*const fn (ctx: *Ctx) ?[]const u8 = null,
    };
}

/// Build a no-op `ToolCallObserver(Ctx)`. The ctx pointer is left
/// undefined — the callbacks ignore their context argument.
pub fn noopObserver(Ctx: type) ToolCallObserver(Ctx) {
    const Noop = struct {
        fn onStarted(_: *Ctx, _: ai.ToolCall) anyerror!void {}
        fn onFinished(_: *Ctx, _: *const ToolResult) anyerror!void {}
        fn approve(_: *Ctx, _: ai.ToolCall, _: []const u8) anyerror!bool {
            return true;
        }
    };
    return .{
        .ctx = undefined,
        .on_started = Noop.onStarted,
        .on_finished = Noop.onFinished,
        .approve_unsafe_bash = Noop.approve,
    };
}

pub const ExecutorService = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    /// Root-containment for lane workers (see `Agent.contained`): when set, a
    /// shell call is dispatched through `shell_impl.runContained`, which prepends
    /// a shell containment guard refusing to leave `cwd`. The guard is scoped
    /// here, not in the tool registry, so the driver's own shell (which
    /// legitimately changes into lane worktrees) is unaffected.
    contained: bool = false,
    /// Tool registry (builtin + plugin + MCP). null falls back to
    /// `builtinRegistry` only, which is what tests use.
    tool_registry: ?*tools.ToolRegistry = null,
    /// Session-scoped result cache (#5), borrowed from the Agent. null
    /// disables caching entirely.
    result_cache: ?*result_cache_mod.ResultCache = null,
    /// Active session writer, used to serialize artifact writes with history.
    session_writer: ?*session_writer_mod.SessionWriter = null,
    /// Maximum bytes returned in one model-facing tool result, shared with
    /// context-history pruning and saved-result retrieval windows.
    tool_output_cap_bytes: u32 = output_policy.default_tool_output_cap_bytes,
    /// Per-turn or per-batch scratch allocator (e.g. TurnArena) for temporary JSON
    /// parsing, schema validation, and argument coercion. Defaults to gpa when unspecified.
    scratch_allocator: std.mem.Allocator,
    /// Everything the tools reach at run time (background manager, lane
    /// bridge + requester, skills, plugin manager, MCP manager, classifier
    /// URL), built once in `init` and handed to every `Tool.run` through
    /// `Env.ctx`. Owned pointers are borrowed from the caller and must
    /// outlive the executor.
    ctx: tools.ToolContext = .{},

    pub const InitOptions = struct {
        gpa: std.mem.Allocator,
        scratch_allocator: ?std.mem.Allocator = null,
        io: std.Io,
        cwd: []const u8,
        contained: bool = false,
        bash_classifier_url: ?[]const u8 = null,
        database_server_url: ?[]const u8 = null,
        database_auth_token: ?[]const u8 = null,
        session_backend: ?*@import("session/backend.zig").SessionBackend = null,
        session_id: ?[]const u8 = null,
        session_writer: ?*session_writer_mod.SessionWriter = null,
        tool_output_cap_bytes: u32 = output_policy.default_tool_output_cap_bytes,
        background: ?BackgroundStart = null,
        mcp_manager: ?*mcp_mod.McpManager = null,
        tool_registry: ?*tools.ToolRegistry = null,
        plugin_manager: ?*lua_mod.PluginManager = null,
        lane_bridge: ?*lane_bridge.LaneBridge = null,
        lane_requester: ?*anyopaque = null,
        skills: []const skill_mod.Skill = &.{},
        cancel_requested: ?*const std.atomic.Value(bool) = null,
        /// Session-scoped result cache (#5); borrowed from the Agent (one
        /// session), null disables caching (tests, headless runs).
        result_cache: ?*result_cache_mod.ResultCache = null,
    };

    pub fn init(options: InitOptions) ExecutorService {
        assert(options.cwd.len > 0);
        assert(options.tool_output_cap_bytes >= output_policy.minimum_tool_output_cap_bytes);
        if (options.bash_classifier_url) |url| assert(url.len > 0);
        return .{
            .gpa = options.gpa,
            .scratch_allocator = options.scratch_allocator orelse options.gpa,
            .io = options.io,
            .cwd = options.cwd,
            .contained = options.contained,
            .tool_registry = options.tool_registry,
            // A contained (lane-worker) executor never consults the result
            // cache — the contained shell path returns before the cache branch
            // and contained non-shell tools run through the registry without
            // it. Drop the borrowed cache here so the contained path carries no
            // dead cache machinery whose clear() calls would be no-ops (#660).
            .result_cache = if (options.contained) null else options.result_cache,
            .session_writer = options.session_writer,
            .tool_output_cap_bytes = options.tool_output_cap_bytes,
            .ctx = .{
                .cancel_requested = options.cancel_requested,
                .bash_classifier_url = options.bash_classifier_url,
                .database_server_url = options.database_server_url,
                .database_auth_token = options.database_auth_token,
                .session_backend = options.session_backend,
                .session_id = options.session_id,
                .tool_output_cap_bytes = options.tool_output_cap_bytes,
                .background_manager = if (options.background) |bg| bg.manager else null,
                .owner_generation = if (options.background) |bg| bg.owner_generation else 1,
                .mcp_manager = options.mcp_manager,
                .plugin_manager = options.plugin_manager,
                .lane_bridge = options.lane_bridge,
                .lane_requester = options.lane_requester,
                .skills = options.skills,
            },
        };
    }

    /// Run a batch of ToolCalls. For each call:
    ///   1. `observer.on_started(call)` fires.
    ///   2. The tool runs via the Tool registry.
    ///   3. A ToolResult is built with both channels.
    ///   4. `observer.on_finished(&result)` fires with a const pointer.
    /// Returns an owned slice. The agent moves the LLM-channel fields into
    /// history via `Agent.takeToolResults` and frees the rest.
    pub fn runAll(
        self: *ExecutorService,
        calls: []const ai.ToolCall,
        observer: anytype,
    ) ![]ToolResult {
        return self.runAllWithPartial(calls, observer, null);
    }

    pub fn runAllWithPartial(
        self: *ExecutorService,
        calls: []const ai.ToolCall,
        observer: anytype,
        partial_out: ?*[]ToolResult,
    ) ![]ToolResult {
        if (partial_out) |out| out.* = &.{};
        const results = try self.gpa.alloc(ToolResult, calls.len);
        var initialized: usize = 0;
        var transferred = false;
        errdefer if (!transferred) {
            for (results[0..initialized]) |*r| r.deinit(self.gpa);
            self.gpa.free(results);
        };
        for (calls, 0..) |call, i| {
            if (self.ctx.cancel_requested) |flag| {
                if (flag.load(.acquire)) {
                    if (partial_out) |out| {
                        if (initialized > 0) {
                            const partial = try self.gpa.alloc(ToolResult, initialized);
                            @memcpy(partial, results[0..initialized]);
                            self.gpa.free(results);
                            transferred = true;
                            out.* = partial;
                        }
                    }
                    return error.Canceled;
                }
            }
            try observer.on_started(observer.ctx, call);
            switch (try self.shouldRejectUnsafeShell(call, observer)) {
                .rejected => |reason| results[i] = try self.runRejected(call, reason),
                .allowed => |classified| results[i] = try self.runOne(call, classified),
                .defer_to_dispatch => results[i] = try self.runOne(call, null),
            }
            initialized = i + 1;
            try observer.on_finished(observer.ctx, &results[i]);
            // A `lane enter`/`leave` in this batch re-rooted the requester's
            // workspace mid-batch; refresh so the remaining calls run at the
            // new root instead of the batch-start snapshot.
            if (std.mem.eql(u8, call.name, "lane")) self.rerootFromRequester();
        }
        return results;
    }

    /// Refresh `cwd` from the requester's live workspace after a `lane` call:
    /// `enter`/`leave` write the agent's workspace scope (via `setWorkspace`)
    /// before the tool returns, so the remaining calls in the batch must run at the new
    /// root, not the batch-start snapshot. No-op when no requester is attached
    /// (headless/tests) or when the workspace didn't change.
    fn rerootFromRequester(self: *ExecutorService) void {
        const ptr = self.ctx.lane_requester orelse return;
        const agent: *agent_mod.Agent = @ptrCast(@alignCast(ptr));
        self.cwd = agent.effectiveCwd();
    }

    fn shouldRejectUnsafeShell(self: *ExecutorService, call: ai.ToolCall, observer: anytype) !executor_safety.Outcome {
        const skill_unverifiable_reason = "The skill's directory could not be verified, so its command was refused before classification.";
        if (std.mem.eql(u8, call.name, "skill")) {
            // Safety must inspect the same numeric coercions that dispatch accepts.
            var validation_info = try executor_validation.validateAndCoerceCallArgs(self.scratch_allocator, @import("tools/skill.zig").tool.schema, call);
            defer validation_info.deinit(self.scratch_allocator);
            if (!validation_info.validation.isValid()) return .defer_to_dispatch;
            var effective = call;
            effective.arguments = validation_info.args;
            var args = @import("tools/skill.zig").parseArgs(self.gpa, effective.arguments) catch |err| {
                if (err == error.OutOfMemory) return err;
                return .defer_to_dispatch;
            };
            defer args.deinit(self.gpa);
            if (args.command == null) return .defer_to_dispatch;
            const skill = skill_mod.find(self.ctx.skills, args.name) orelse return .defer_to_dispatch;
            // Fail closed (#295): a skill whose directory cannot be verified
            // must not have its command run — dispatch re-realpaths and its
            // own structured error covers persistent failures, but deferring
            // here would let a TRANSIENT gate failure run the command with
            // no classification and no approval prompt.
            const root = std.Io.Dir.realPathFileAlloc(.cwd(), self.io, skill.base_dir, self.gpa) catch |err| {
                if (err == error.OutOfMemory) return err;
                return .{ .rejected = skill_unverifiable_reason };
            };
            defer self.gpa.free(root);
            const outcome = try executor_safety.shouldRejectUnsafeShell(self.gpa, self.io, self.ctx.bash_classifier_url, root, effective, observer);
            // An allowed token borrows `effective.arguments` — a scratch copy
            // that dies with `validation_info`. Re-anchor it on the original
            // call args, which live for the whole batch and coerce to the
            // same command at dispatch.
            if (outcome == .allowed) return .{ .allowed = executor_safety.mintClassified(call.arguments) };
            return outcome;
        }
        return executor_safety.shouldRejectUnsafeShell(self.gpa, self.io, self.ctx.bash_classifier_url, self.cwd, call, observer);
    }

    /// Run one ToolCall. Tool arguments are validated against the tool's
    /// schema BEFORE dispatch, in a single choke point shared by all three
    /// channels (builtin / plugin / MCP): an invalid call returns a structured
    /// validation error to the model instead of letting the tool run on garbage
    /// input. Unknown tools (no schema) skip validation and dispatch — they
    /// already fail in `produceOutput`. `classified` carries the gate's mint
    /// for a shell call it approved (null for every other tool, and for
    /// calls the gate deferred to dispatch).
    fn runOne(self: *ExecutorService, call: ai.ToolCall, classified: ?executor_safety.ClassifiedCommand) !ToolResult {
        if (self.resolveSchema(call)) |schema| {
            var validation_info = try executor_validation.validateAndCoerceCallArgs(self.scratch_allocator, schema, call);
            defer validation_info.deinit(self.scratch_allocator);

            if (!validation_info.validation.isValid()) {
                return self.runValidationError(call, &validation_info.validation);
            }
            // Dispatch the (possibly coerced) args so the tool receives real
            // numbers, not quoted strings. A shallow copy swaps only the
            // arguments slice; the rest of `call` is untouched and the coerced
            // buffer stays alive for the duration of dispatch.
            var effective = call;
            effective.arguments = validation_info.args;
            return self.dispatchCall(effective, classified);
        }
        return self.dispatchCall(call, classified);
    }

    /// Resolve the `tools.Schema` for a call across all three channels.
    /// Returns null when the tool is unknown — validation is then skipped.
    fn resolveSchema(self: *ExecutorService, call: ai.ToolCall) ?tools.Schema {
        return executor_validation.resolveSchema(self.tool_registry, self.ctx.mcp_manager, self.gpa, call);
    }

    /// Look up a tool across the active registry (builtin + plugin + MCP) with
    /// fallback to static builtins in test/headless environments.
    fn lookupTool(self: *ExecutorService, name: []const u8) ?tools.Tool {
        if (self.tool_registry) |r| return r.lookup(name);
        return tools.lookupIn(tools.builtinRegistry(), name);
    }

    /// Dispatch a call that passed validation. MCP calls route through the
    /// manager; plugin, builtin, AND MCP calls all share the registry-backed
    /// path (MCP tools are materialized as `Tool` records by
    /// `mcp/registry_bridge.zig` and synced into the registry on connect).
    fn dispatchCall(self: *ExecutorService, call: ai.ToolCall, classified: ?executor_safety.ClassifiedCommand) !ToolResult {
        const started_ms: i64 = std.Io.Clock.now(.awake, self.io).toMilliseconds();
        // Registry-dispatched tools can't receive the gate's mint as a
        // parameter (the fixed `Tool.run` signature), so it travels through
        // the tool context for the duration of this dispatch and is cleared
        // after — the skill tool's command mode refuses to run without it
        // (#295). The direct contained shell path passes the mint
        // positionally inside `produceOutput`; the slot is only the
        // registry-boundary channel.
        self.ctx.shell_gate_mint = classified;
        defer self.ctx.shell_gate_mint = null;
        // Plugin and builtin tool calls share one path: the registry's
        // `all` slice backs a single lookup, and the matched tool's `run`
        // callback routes through whatever `userdata` it carries (bash
        // ignores it, plugins carry their `(manager, plugin, tool)` key).
        var output = self.produceOutput(call, classified) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return self.runFailure(call, err),
        };
        defer output.deinit(self.gpa);

        var content = try tool_display.formatLlmObservation(self.gpa, output);
        errdefer self.gpa.free(content);
        const has_truncated_observation = if (output.observation) |observation| switch (observation) {
            .complete => false,
            .truncated_tail => true,
        } else false;
        const has_large_result = content.len > self.tool_output_cap_bytes or has_truncated_observation;
        if (has_large_result) {
            const bounded = try self.persistOrBoundLargeResult(call, output, content, has_truncated_observation);
            self.gpa.free(content);
            content = bounded;
        }
        const looked_up = self.lookupTool(call.name);
        var display = try tool_display.lookupDisplay(self.gpa, looked_up, call.name, call.arguments);
        errdefer display.deinit(self.gpa);
        var display_body = try tool_display.makeDisplayBody(self.gpa, output);
        errdefer self.gpa.free(display_body);
        if (has_large_result and display_body.len > self.tool_output_cap_bytes) {
            const bounded = try tool_common.pruneToolText(self.gpa, display_body, self.tool_output_cap_bytes);
            self.gpa.free(display_body);
            display_body = bounded;
        }

        var stderr_preview: ?[]u8 = null;
        defer if (stderr_preview) |text| self.gpa.free(text);
        const stderr = if (output.stderr.len == 0) null else if (has_large_result and output.stderr.len > self.tool_output_cap_bytes) blk: {
            stderr_preview = try tool_common.pruneToolText(self.gpa, output.stderr, self.tool_output_cap_bytes);
            break :blk stderr_preview.?;
        } else output.stderr;

        // `ToolResult.init` dupes call_id/name/stderr and adopts the moved
        // fields above on success; the errdefers clean up only on error.
        return try ToolResult.init(self.gpa, .{
            .call_id = call.call_id.slice(),
            .name = call.name,
            .content = content,
            .display = display,
            .display_body = display_body,
            .stderr = stderr,
            .display_kind = switch (output.display) {
                .diff => .diff,
                .text, .none => .text,
            },
            .failed = output.code != 0,
            .duration_ms = @intCast(@min(@max(std.Io.Clock.now(.awake, self.io).toMilliseconds() - started_ms, 0), std.math.maxInt(u32))),
            .exit_code = output.code,
            .end_turn = output.end_turn,
        });
    }

    fn persistOrBoundLargeResult(self: *ExecutorService, call: ai.ToolCall, output: tools.Output, content: []const u8, has_truncated_observation: bool) ![]u8 {
        var full_source: ?[]u8 = null;
        defer if (full_source) |bytes| self.gpa.free(bytes);
        var source = content;
        var source_error: ?[]const u8 = null;

        if (output.observation) |observation| switch (observation) {
            .complete => {},
            .truncated_tail => |tail| {
                full_source = tool_common.readFileBytes(
                    self.gpa,
                    self.io,
                    tail.full_output_path,
                    tool_results.max_result_bytes + 1,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => blk: {
                        source_error = "the full shell output file could not be read";
                        break :blk null;
                    },
                };
                if (full_source) |bytes| source = bytes;
            },
        };

        var metadata: ?tool_results.Metadata = null;
        if (source_error == null) {
            const inline_limit: usize = if (has_truncated_observation)
                0
            else
                @intCast(self.tool_output_cap_bytes);
            if (self.session_writer) |writer| {
                metadata = writer.storeToolResult(
                    call.call_id.slice(),
                    call.name,
                    output.code,
                    source,
                    inline_limit,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => blk: {
                        source_error = @errorName(err);
                        break :blk null;
                    },
                };
            } else if (self.ctx.session_backend) |backend| {
                if (self.ctx.session_id) |session_id| {
                    metadata = tool_results.storeWithLimit(
                        self.gpa,
                        self.io,
                        backend,
                        session_id,
                        call.call_id.slice(),
                        call.name,
                        output.code,
                        source,
                        inline_limit,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => blk: {
                            source_error = @errorName(err);
                            break :blk null;
                        },
                    };
                } else {
                    source_error = "there is no active session identity";
                }
            } else {
                source_error = "there is no active session database";
            }
        }

        const footer = if (metadata) |saved|
            try std.fmt.allocPrint(
                self.gpa,
                "[Full result saved in the active session database. Use database action=read_tool_result with result_id=\"{s}\", chunk=0, offset=0, limit={d}. chunks={d}; bytes={d}; lines={d}. Read later chunks by increasing chunk, or continue within one chunk by increasing offset.]",
                .{ call.call_id.slice(), tool_results.default_read_chars, saved.chunk_count, saved.byte_length, saved.line_count },
            )
        else
            try std.fmt.allocPrint(
                self.gpa,
                "[Full result was not saved ({s}); this is a bounded excerpt. Narrow the command and rerun if more detail is needed.]",
                .{source_error orelse "storage unavailable"},
            );
        defer self.gpa.free(footer);

        return makeLargeResultPreview(self.gpa, source, footer, self.tool_output_cap_bytes);
    }

    /// Source the tool's `Output`, routing a `run_in_background` bash call to
    /// the `BackgroundManager` (which spawns the job and returns immediately)
    /// and everything else through the tool registry (builtin + plugin, looked
    /// up in one shot). Tool context (background manager, lane bridge, skills,
    /// plugin manager) reaches the tool through `Env.ctx` — no ambient state.
    fn produceOutput(self: *ExecutorService, call: ai.ToolCall, classified: ?executor_safety.ClassifiedCommand) tools.Error!tools.Output {
        if (self.contained) {
            // Lane worker: route through `runContained`, which prepends the
            // shell containment guard before running (background or foreground).
            // This bypasses the registry so the fixed `Tool.run` signature —
            // shared with plugins — stays untouched.
            if (std.mem.eql(u8, call.name, tools.shell_tool.name)) {
                // The contained runners require classified input (#295): a
                // shell call here without the gate's mint means the approval
                // gate was bypassed — refuse loudly instead of running.
                const gate_mint = classified orelse return error.UnclassifiedContainedRun;
                const background_ctx: ?shell_impl.BackgroundCtx = if (self.ctx.background_manager) |manager|
                    .{ .manager = manager, .owner_generation = self.ctx.owner_generation }
                else
                    null;
                return shell_impl.runContainedWithCancellation(self.gpa, self.io, self.cwd, call.arguments, background_ctx, self.ctx.cancel_requested, gate_mint);
            }
        }
        if (self.ctx.background_manager) |manager| {
            if (std.mem.eql(u8, call.name, tools.shell_tool.name) and shell_impl.wantsBackground(self.gpa, call.arguments)) {
                // A background job can mutate anything its command touches —
                // drop every cached read result before it starts (#5).
                if (self.result_cache) |cache| cache.clear();
                return shell_impl.runBackground(self.gpa, self.io, self.cwd, call.arguments, manager, self.ctx.owner_generation);
            }
        }
        // Tool-result cache (#5): identical read-only shell calls within one
        // session replay the earlier output instead of re-executing. Hits are
        // marked, mutating commands clear the cache (inside lookupShell),
        // and everything but single read-only commands bypasses. Any
        // NON-shell tool (plugin bash bridge, MCP, database, lane) may
        // mutate state a cached read captured — clear before it runs.
        if (self.result_cache) |cache| {
            if (std.mem.eql(u8, call.name, tools.shell_tool.name)) {
                switch (cache.lookupShell(call.arguments)) {
                    .hit => |output| return output,
                    .bypass => {},
                    .miss => {
                        const output = try self.produceViaRegistry(call);
                        cache.storeShell(call.arguments, &output);
                        return output;
                    },
                }
            } else {
                cache.clear();
            }
        }
        return self.produceViaRegistry(call);
    }

    fn produceViaRegistry(self: *ExecutorService, call: ai.ToolCall) tools.Error!tools.Output {
        const tool = self.lookupTool(call.name) orelse return tool_common.failFmt(self.gpa, 2, "unknown tool: {s}\n", .{call.name});
        return tool.run(self.gpa, self.io, self.cwd, call.arguments, .{ .ctx = &self.ctx, .userdata = tool.userdata });
    }

    /// Validation error — the tool never ran; the model sent bad arguments.
    /// Distinct from `runFailure` (execution errors): the message carries the
    /// structured violation list the model can act on directly.
    fn runValidationError(
        self: *ExecutorService,
        call: ai.ToolCall,
        validation: *const schema_mod.ValidationResult,
    ) !ToolResult {
        const detail = try validation.formatMessage(self.scratch_allocator);
        defer self.scratch_allocator.free(detail);
        const content = try std.fmt.allocPrint(self.gpa, "Invalid arguments for tool '{s}': {s}", .{ call.name, detail });
        return self.runErrorResult(call, content);
    }

    fn runErrorResult(self: *ExecutorService, call: ai.ToolCall, content: []u8) !ToolResult {
        var bounded_content = content;
        errdefer self.gpa.free(bounded_content);
        if (content.len > self.tool_output_cap_bytes) {
            const pruned = try tool_common.pruneToolText(self.gpa, content, self.tool_output_cap_bytes);
            self.gpa.free(content);
            bounded_content = pruned;
        }

        var display = try tool_display.lookupDisplay(self.gpa, self.lookupTool(call.name), call.name, call.arguments);
        errdefer display.deinit(self.gpa);
        const display_body = try self.gpa.dupe(u8, bounded_content);
        errdefer self.gpa.free(display_body);

        return try ToolResult.init(self.gpa, .{
            .call_id = call.call_id.slice(),
            .name = call.name,
            .content = bounded_content,
            .display = display,
            .display_body = display_body,
            .failed = true,
        });
    }

    fn runFailure(self: *ExecutorService, call: ai.ToolCall, err: anyerror) !ToolResult {
        const content = try std.fmt.allocPrint(self.gpa, "tool '{s}' failed to execute: {s}", .{ call.name, errorDescription(err) });
        return self.runErrorResult(call, content);
    }

    fn runRejected(self: *ExecutorService, call: ai.ToolCall, reason: []const u8) !ToolResult {
        var display = try tool_display.lookupDisplay(self.gpa, self.lookupTool(call.name), call.name, call.arguments);
        errdefer display.deinit(self.gpa);
        const content = try self.gpa.dupe(u8, reason);
        errdefer self.gpa.free(content);
        const display_body = try self.gpa.dupe(u8, reason);
        errdefer self.gpa.free(display_body);
        return try ToolResult.init(self.gpa, .{
            .call_id = call.call_id.slice(),
            .name = call.name,
            .content = content,
            .display = display,
            .display_body = display_body,
            .failed = true,
        });
    }
};

fn makeLargeResultPreview(gpa: std.mem.Allocator, source: []const u8, footer: []const u8, cap_bytes: u32) ![]u8 {
    const footer_block = try std.fmt.allocPrint(gpa, "\n\n{s}", .{footer});
    defer gpa.free(footer_block);
    if (footer_block.len >= cap_bytes) {
        // The footer alone fills (or exceeds) the cap. Dropping it would lose
        // the full-output pointer the model needs for retrieval, so reserve
        // room for the `"\n\n"` separator and keep a truncated prefix of the
        // footer instead (UTF-8 boundary-safe). A cap below separator + one
        // footer byte cannot hold any footer content — keep the bare prune
        // there so the result still obeys the cap.
        if (cap_bytes < 3) return tool_common.pruneToolText(gpa, source, cap_bytes);
        const footer_budget: usize = cap_bytes - 2;
        var footer_keep: usize = @min(footer.len, footer_budget);
        while (footer_keep > 0 and footer_keep < footer.len and (footer[footer_keep] & 0xC0) == 0x80) footer_keep -= 1;
        return std.fmt.allocPrint(gpa, "\n\n{s}", .{footer[0..footer_keep]});
    }

    const excerpt_limit = cap_bytes - @as(u32, @intCast(footer_block.len));
    const excerpt = try tool_common.pruneToolText(gpa, source, excerpt_limit);
    defer gpa.free(excerpt);
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ excerpt, footer_block });
}

test "ExecutorService runs bash and returns both channels" {
    // Bash-syntax spawn test — runs only on bash hosts (POSIX). On Windows the
    // model-facing shell is pwsh; `printf hello` is not valid PowerShell, and the
    // mirror test "executor runs pwsh and returns both channels" covers that host.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const calls = [_]ai.ToolCall{
        .{
            .call_id = .{ .value = try gpa.dupe(u8, "call_0") },
            .name = try gpa.dupe(u8, tools.shell_tool.name),
            .arguments = try gpa.dupe(u8, "{\"command\":\"printf hello\",\"description\":\"Print hello\"}"),
        },
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    const results = try executor.runAll(&calls, noopObserver(u8));
    defer {
        for (results) |*r| r.deinit(gpa);
        gpa.free(results);
    }
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("call_0", results[0].call_id.slice());
    // The model-facing observation echoes the command first.
    try std.testing.expect(std.mem.indexOf(u8, results[0].content, "hello") != null);
    try std.testing.expectEqualStrings("Print hello", results[0].display_label);
    try std.testing.expectEqualStrings("printf hello", results[0].display_expanded_label.?);
    try std.testing.expect(!results[0].failed);
}

test "executor runs pwsh and returns both channels" {
    // PowerShell-syntax spawn test — runs only on Windows (pwsh host).
    if (!os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const calls = [_]ai.ToolCall{
        .{
            .call_id = .{ .value = try gpa.dupe(u8, "call_0") },
            .name = try gpa.dupe(u8, tools.shell_tool.name),
            .arguments = try gpa.dupe(u8, "{\"command\":\"Write-Output hello\",\"description\":\"Print hello\"}"),
        },
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    const results = try executor.runAll(&calls, noopObserver(u8));
    defer {
        for (results) |*r| r.deinit(gpa);
        gpa.free(results);
    }
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("call_0", results[0].call_id.slice());
    try std.testing.expect(std.mem.indexOf(u8, results[0].content, "hello") != null);
    try std.testing.expectEqualStrings("Print hello", results[0].display_label);
    try std.testing.expectEqualStrings("Write-Output hello", results[0].display_expanded_label.?);
    try std.testing.expect(!results[0].failed);
}

test "executor converts a tool execution error into a failed result" {
    const gpa = std.testing.allocator;
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp" });
    const call: ai.ToolCall = .{
        .call_id = .{ .value = try gpa.dupe(u8, "call_x") },
        .name = try gpa.dupe(u8, tools.shell_tool.name),
        .arguments = try gpa.dupe(u8, "{\"command\":\"search\",\"description\":\"search\"}"),
    };
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runFailure(call, error.Unexpected);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("call_x", result.call_id.slice());
    try std.testing.expectEqualStrings("search", result.display_label);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "failed to execute") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "Unexpected") != null);
}

test "executor caps validation and execution failure results" {
    const gpa = std.testing.allocator;
    const cap = output_policy.minimum_tool_output_cap_bytes;
    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = "/tmp",
        .tool_output_cap_bytes = cap,
    });
    const name = try gpa.alloc(u8, cap + 64);
    @memset(name, 'x');
    const call: ai.ToolCall = .{
        .call_id = .{ .value = try gpa.dupe(u8, "call_large_error") },
        .name = name,
        .arguments = try gpa.dupe(u8, "{}"),
    };
    defer freeCall(gpa, call);

    var validation: schema_mod.ValidationResult = .{};
    defer validation.deinit(gpa);
    try validation.violations.append(gpa, .{
        .path = try gpa.dupe(u8, "field"),
        .expected = try gpa.dupe(u8, "is required"),
    });

    var invalid = try executor.runValidationError(call, &validation);
    defer invalid.deinit(gpa);
    try std.testing.expect(invalid.failed);
    try std.testing.expect(invalid.content.len <= cap);
    try std.testing.expect(invalid.display_body.len <= cap);

    var failed = try executor.runFailure(call, error.Unexpected);
    defer failed.deinit(gpa);
    try std.testing.expect(failed.failed);
    try std.testing.expect(failed.content.len <= cap);
    try std.testing.expect(failed.display_body.len <= cap);
}

test "executor rejected shell result is failed and model-facing" {
    const gpa = std.testing.allocator;
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp" });
    const call: ai.ToolCall = .{
        .call_id = .{ .value = try gpa.dupe(u8, "call_reject") },
        .name = try gpa.dupe(u8, tools.shell_tool.name),
        .arguments = try gpa.dupe(u8, "{\"command\":\"rm -rf /\",\"description\":\"clean\"}"),
    };
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runRejected(call, "The tool call was rejected by the user for being unsafe. Try something else.");
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("The tool call was rejected by the user for being unsafe. Try something else.", result.content);
    try std.testing.expectEqualStrings(result.content, result.display_body);
}

/// Map common Zig errors to human-readable descriptions for the model.
/// Falls back to @errorName for unmapped errors.
fn errorDescription(err: anyerror) []const u8 {
    return switch (err) {
        error.McpServerCrashed => "MCP server process terminated unexpectedly",
        error.Timeout => "MCP server did not respond within the timeout period",
        error.NotConnected => "MCP server is not connected",
        error.McpToolCallFailed => "MCP tool call failed on the server",
        error.McpServerNotFound => "MCP server not found",
        error.InvalidMcpToolName => "invalid MCP tool name format",
        error.McpNotConfigured => "no MCP manager is configured",
        error.NoTransport => "MCP server has no command or url configured",
        error.SseNotImplemented => "SSE transport is not yet supported",
        else => @errorName(err),
    };
}

test "executor converts errorDescription accurately" {
    try std.testing.expectEqualStrings("MCP server process terminated unexpectedly", errorDescription(error.McpServerCrashed));
    try std.testing.expectEqualStrings("MCP server did not respond within the timeout period", errorDescription(error.Timeout));
    try std.testing.expectEqualStrings("OutOfMemory", errorDescription(error.OutOfMemory));
}

test "ExecutorService shouldRejectUnsafeShell consults the approval hook" {
    // No classifier URL configured (the default) routes straight through the
    // local destructive-command matcher — no network, and no spawn (the call
    // is rejected before dispatch), so this runs identically on both hosts.
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const ApprovalContext = struct {
        should_approve: bool = false,
    };
    const MockObserver = struct {
        fn onStarted(_: *ApprovalContext, _: ai.ToolCall) anyerror!void {}
        fn onFinished(_: *ApprovalContext, _: *const ToolResult) anyerror!void {}
        fn approve(ctx: *ApprovalContext, _: ai.ToolCall, _: []const u8) anyerror!bool {
            return ctx.should_approve;
        }
    };

    var ctx = ApprovalContext{};
    const observer: ToolCallObserver(ApprovalContext) = .{
        .ctx = &ctx,
        .on_started = MockObserver.onStarted,
        .on_finished = MockObserver.onFinished,
        .approve_unsafe_bash = MockObserver.approve,
    };

    // 1. Not a shell tool call => never rejected, approval hook not consulted.
    const non_bash_call = ai.ToolCall{
        .call_id = .{ .value = try gpa.dupe(u8, "call_1") },
        .name = try gpa.dupe(u8, "not_bash"),
        .arguments = try gpa.dupe(u8, "{}"),
    };
    defer {
        gpa.free(non_bash_call.call_id.value);
        gpa.free(non_bash_call.name);
        gpa.free(non_bash_call.arguments);
    }
    try std.testing.expect((try executor.shouldRejectUnsafeShell(non_bash_call, observer)) == .defer_to_dispatch);

    // 2. The local matcher flags `rm -rf /` unsafe and the observer declines
    //    => the call is rejected.
    const unsafe_call = ai.ToolCall{
        .call_id = .{ .value = try gpa.dupe(u8, "call_2") },
        .name = try gpa.dupe(u8, tools.shell_tool.name),
        .arguments = try gpa.dupe(u8, "{\"command\":\"rm -rf /\",\"description\":\"clean\"}"),
    };
    defer {
        gpa.free(unsafe_call.call_id.value);
        gpa.free(unsafe_call.name);
        gpa.free(unsafe_call.arguments);
    }
    ctx.should_approve = false;
    try std.testing.expect((try executor.shouldRejectUnsafeShell(unsafe_call, observer)) == .rejected);

    // 3. Same unsafe call, but the observer approves => allowed.
    ctx.should_approve = true;
    try std.testing.expect((try executor.shouldRejectUnsafeShell(unsafe_call, observer)) == .allowed);
}

test "skill command uses shell approvals and preserves the lane workspace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const workspace = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(workspace);
    const skills = [_]skill_mod.Skill{.{
        .name = @constCast("review"),
        .description = @constCast(""),
        .path = @constCast(""),
        .base_dir = root_buf[0..root_len],
        .body = @constCast("Review instructions"),
    }};
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = io, .cwd = workspace, .contained = true, .skills = &skills });
    const Approval = struct {
        approved: bool = false,
        calls: usize = 0,
        fn started(_: *@This(), _: ai.ToolCall) anyerror!void {}
        fn finished(_: *@This(), _: *const ToolResult) anyerror!void {}
        fn approve(ctx: *@This(), call: ai.ToolCall, command: []const u8) anyerror!bool {
            try std.testing.expectEqualStrings("skill", call.name);
            try std.testing.expectEqualStrings("rm -rf /", command);
            ctx.calls += 1;
            return ctx.approved;
        }
    };
    var approval: Approval = .{};
    const observer: ToolCallObserver(Approval) = .{
        .ctx = &approval,
        .on_started = Approval.started,
        .on_finished = Approval.finished,
        .approve_unsafe_bash = Approval.approve,
    };
    var unsafe_call = try makeCall(gpa, "unsafe", "skill", "{\"name\":\"review\",\"command\":\"rm -rf /\"}");
    defer unsafe_call.deinit(gpa);
    const denied = try executor.runAll(&.{unsafe_call}, observer);
    defer {
        for (denied) |*result| result.deinit(gpa);
        gpa.free(denied);
    }
    try std.testing.expect(denied[0].failed);
    try std.testing.expect(std.mem.indexOf(u8, denied[0].content, "rejected by the user") != null);
    try std.testing.expectEqual(@as(usize, 1), approval.calls);
    var coerced_call = try makeCall(gpa, "coerced", "skill", "{\"name\":\"review\",\"command\":\"rm -rf /\",\"timeout\":\"30\"}");
    defer coerced_call.deinit(gpa);
    // Check the safety gate directly so a regression cannot execute this command.
    try std.testing.expect((try executor.shouldRejectUnsafeShell(coerced_call, observer)) == .rejected);
    try std.testing.expectEqual(@as(usize, 2), approval.calls);
    approval.approved = true;
    // Verify approval without dispatching a destructive command.
    try std.testing.expect((try executor.shouldRejectUnsafeShell(unsafe_call, observer)) == .allowed);
    var safe_call = try makeCall(gpa, "safe", "skill", "{\"name\":\"review\",\"command\":\"echo skill-command-executed\"}");
    defer safe_call.deinit(gpa);
    const safe = try executor.runAll(&.{safe_call}, observer);
    defer {
        for (safe) |*result| result.deinit(gpa);
        gpa.free(safe);
    }
    try std.testing.expect(!safe[0].failed);
    try std.testing.expect(std.mem.indexOf(u8, safe[0].content, "skill-command-executed") != null);
    try std.testing.expectEqualStrings(workspace, executor.cwd);
    var read_call = try makeCall(gpa, "read", "skill", "{\"name\":\"review\"}");
    defer read_call.deinit(gpa);
    try std.testing.expect((try executor.shouldRejectUnsafeShell(read_call, observer)) == .defer_to_dispatch);
    try std.testing.expectEqual(@as(usize, 3), approval.calls);
}

test "contained shell run refuses a call that bypassed the classification gate" {
    // #295: the lane-worker contained path demands the gate's mint. A shell
    // call reaching `produceOutput` without one means the approval gate was
    // bypassed — refuse loudly (structured tool failure) instead of running
    // unclassified input. `runAll` always mints for gate-approved shell
    // calls, so this error is unreachable through the normal path; it fires
    // exactly when a future caller tries to skip the gate.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const workspace = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(workspace);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = io, .cwd = root_buf[0..root_len], .contained = true, .skills = &.{} });
    var shell_call = try makeCall(gpa, "bypass", tools.shell_tool.name, "{\"command\":\"echo should-not-run\",\"description\":\"bypass\"}");
    defer shell_call.deinit(gpa);
    try std.testing.expectError(error.UnclassifiedContainedRun, executor.produceOutput(shell_call, null));
}

test "contained shell run executes a gate-approved call end to end" {
    // #295 red test for the POSITIVE path: `runAll` mints for an approved
    // shell call and the token threads runOne → dispatchCall → produceOutput
    // into the contained runner. The null-mint refusal test above pins the
    // refuse half alone — this one fails if the gate stops minting or the
    // threading drops the token (every lane shell call would then fail with
    // UnclassifiedContainedRun while the refusal test stays green).
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = io, .cwd = root_buf[0..root_len], .contained = true, .skills = &.{} });
    var call = try makeCall(gpa, "minted", tools.shell_tool.name, "{\"command\":\"printf minted-ok\",\"description\":\"ok\"}");
    defer call.deinit(gpa);
    const Approval = struct {
        fn started(_: *@This(), _: ai.ToolCall) anyerror!void {}
        fn finished(_: *@This(), _: *const ToolResult) anyerror!void {}
        fn approve(_: *@This(), _: ai.ToolCall, _: []const u8) anyerror!bool {
            return error.TestUnexpectedCall; // safe command: never consulted
        }
    };
    var approval: Approval = .{};
    const observer: ToolCallObserver(Approval) = .{
        .ctx = &approval,
        .on_started = Approval.started,
        .on_finished = Approval.finished,
        .approve_unsafe_bash = Approval.approve,
    };
    const results = try executor.runAll(&.{call}, observer);
    defer {
        for (results) |*result| result.deinit(gpa);
        gpa.free(results);
    }
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expect(!results[0].failed);
    try std.testing.expect(std.mem.indexOf(u8, results[0].content, "minted-ok") != null);
    // The tool context slot is per-dispatch: it must not outlive the batch.
    try std.testing.expect(executor.ctx.shell_gate_mint == null);
}

test "skill gate refuses an unverifiable skill directory before approval" {
    // #295 fail-closed branch: a skill whose base_dir cannot be real-pathed
    // is REJECTED at the gate (a transient gate failure must not let the
    // command run unclassified), and the approval hook is never consulted.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const skills = [_]skill_mod.Skill{.{
        .name = @constCast("ghost"),
        .description = @constCast(""),
        .path = @constCast(""),
        .base_dir = @constCast("Z:/definitely/not/a/real/skill/dir"),
        .body = @constCast("Instructions"),
    }};
    const workspace = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(workspace);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = io, .cwd = workspace, .contained = true, .skills = &skills });
    var call = try makeCall(gpa, "ghost-cmd", "skill", "{\"name\":\"ghost\",\"command\":\"echo should-not-run\"}");
    defer call.deinit(gpa);
    const Approval = struct {
        calls: usize = 0,
        fn started(_: *@This(), _: ai.ToolCall) anyerror!void {}
        fn finished(_: *@This(), _: *const ToolResult) anyerror!void {}
        fn approve(ctx: *@This(), _: ai.ToolCall, _: []const u8) anyerror!bool {
            ctx.calls += 1;
            return true;
        }
    };
    var approval: Approval = .{};
    const observer: ToolCallObserver(Approval) = .{
        .ctx = &approval,
        .on_started = Approval.started,
        .on_finished = Approval.finished,
        .approve_unsafe_bash = Approval.approve,
    };
    try std.testing.expect((try executor.shouldRejectUnsafeShell(call, observer)) == .rejected);
    try std.testing.expectEqual(@as(usize, 0), approval.calls);
}

test "ExecutorService.runAll errdefer cleanup exists" {
    // This test verifies the errdefer cleanup logic in runAll (lines 202-205).
    // The errdefer deinitializes already-completed results if a later tool
    // call fails, preventing memory leaks.
    //
    // Strategy: add a 2nd tool call whose on_started errors, so initialized=1
    // when the error fires and the errdefer loop deinits results[0].
    // std.testing.allocator catches any leak if cleanup is wrong.
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const calls = [_]ai.ToolCall{
        .{
            .call_id = .{ .value = try gpa.dupe(u8, "call_0") },
            .name = try gpa.dupe(u8, tools.shell_tool.name),
            .arguments = try gpa.dupe(u8, "{\"command\":\"printf test\",\"description\":\"Test\"}"),
        },
        .{
            .call_id = .{ .value = try gpa.dupe(u8, "call_1") },
            .name = try gpa.dupe(u8, tools.shell_tool.name),
            .arguments = try gpa.dupe(u8, "{\"command\":\"printf fail\",\"description\":\"Fail\"}"),
        },
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    const FailOnSecond = struct {
        call_count: usize = 0,
        fn onStarted(ctx: *@This(), _: ai.ToolCall) anyerror!void {
            ctx.call_count += 1;
            if (ctx.call_count == 2) return error.TestError;
        }
        fn onFinished(_: *@This(), _: *const ToolResult) anyerror!void {}
        fn approve(_: *@This(), _: ai.ToolCall, _: []const u8) anyerror!bool {
            return true;
        }
    };

    var fail_state = FailOnSecond{};
    const observer = ToolCallObserver(FailOnSecond){
        .ctx = &fail_state,
        .on_started = FailOnSecond.onStarted,
        .on_finished = FailOnSecond.onFinished,
        .approve_unsafe_bash = FailOnSecond.approve,
    };

    try std.testing.expectError(error.TestError, executor.runAll(&calls, observer));
}

// ── Schema validation tests (builtin / plugin / MCP) ──

// Test doubles for fake plugin tools: validation rejects before `run` ever
// fires, but `addPluginTool` requires well-formed callbacks.
const test_dummy_free: *const fn (gpa: std.mem.Allocator, ud: *anyopaque) void = struct {
    fn free(gpa: std.mem.Allocator, ud: *anyopaque) void {
        _ = gpa;
        _ = ud;
    }
}.free;

const test_dummy_run: *const fn (
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    args: []const u8,
    env: tools.Env,
) tools.Error!tools.Output = struct {
    fn run(
        gpa: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        args: []const u8,
        env: tools.Env,
    ) tools.Error!tools.Output {
        _ = io;
        _ = cwd;
        _ = args;
        _ = env;
        const stdout = try gpa.dupe(u8, "ok");
        const stderr = try gpa.alloc(u8, 0);
        return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
    }
}.run;

const test_failed_run: *const fn (
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    args: []const u8,
    env: tools.Env,
) tools.Error!tools.Output = struct {
    fn run(
        gpa: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        args: []const u8,
        env: tools.Env,
    ) tools.Error!tools.Output {
        _ = io;
        _ = cwd;
        _ = args;
        _ = env;
        return .{
            .stdout = try gpa.dupe(u8, "handler diagnostic"),
            .stderr = try gpa.alloc(u8, 0),
            .code = 1,
        };
    }
}.run;

const test_large_result_run: *const fn (
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    args: []const u8,
    env: tools.Env,
) tools.Error!tools.Output = struct {
    fn run(
        gpa: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        args: []const u8,
        env: tools.Env,
    ) tools.Error!tools.Output {
        _ = io;
        _ = cwd;
        _ = args;
        _ = env;
        const stdout = try gpa.alloc(u8, tool_results.inline_limit_bytes + 32);
        @memset(stdout, 'R');
        @memcpy(stdout[stdout.len - 4 ..], "TAIL");
        const stderr = try gpa.alloc(u8, 0);
        return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
    }
}.run;

const test_dummy_display: *const fn (
    gpa: std.mem.Allocator,
    args: []const u8,
    env: tools.Env,
) std.mem.Allocator.Error!tools.ToolDisplay = struct {
    fn display(
        gpa: std.mem.Allocator,
        args: []const u8,
        env: tools.Env,
    ) std.mem.Allocator.Error!tools.ToolDisplay {
        _ = args;
        _ = env;
        return .{ .label = try gpa.dupe(u8, "dummy") };
    }
}.display;

/// Register a fake plugin tool with a required string enum property, the
/// `lua__<plugin>__<tool>` shape the registry dispatches.
fn addPluginModeTool(gpa: std.mem.Allocator, registry: *tools.ToolRegistry) !void {
    const name = try gpa.dupe(u8, "lua__p__mode");
    errdefer gpa.free(name);
    const desc = try gpa.dupe(u8, "plugin mode tool");
    errdefer gpa.free(desc);
    try registry.addPluginTool(gpa, .{
        .name = name,
        .description = desc,
        .schema = .{ .properties = &.{
            .{
                .name = "mode",
                .kind = .string,
                .description = "Run mode",
                .required = true,
                .enum_values = &.{ "fast", "slow" },
            },
        } },
        .run = test_dummy_run,
        .display = test_dummy_display,
        .userdata = undefined,
        .userdata_free = test_dummy_free,
    });
}

/// Attach a connected stdio client named `test` carrying one tool
/// `mcp__test__search` with a required string `query` property. The client has
/// no live process — validation rejects before any transport I/O.
///
/// The properties array is heap-allocated (not a `&.{…}` compound literal,
/// which lives on this frame's stack): `McpTool.deinit` frees each property's
/// `name`/`description` and reads the array back when the manager is torn
/// down, long after this helper has returned.
fn addTestMcpSearchTool(gpa: std.mem.Allocator, io: std.Io, manager: *mcp_mod.McpManager) !void {
    const props = try gpa.alloc(tools.Schema.Property, 1);
    // Disarm each guard as ownership transfers, so a later `addClient` OOM
    // (which deinits the client and its tools, freeing the schema) cannot
    // double-free, and a mid-construction OOM leaks nothing (#797).
    var props_transferred = false;
    errdefer if (!props_transferred) gpa.free(props);
    const name = try gpa.dupe(u8, "query");
    var name_transferred = false;
    errdefer if (!name_transferred) gpa.free(name);
    const description = try gpa.dupe(u8, "Query text");
    var description_transferred = false;
    errdefer if (!description_transferred) gpa.free(description);
    props[0] = .{
        .name = name,
        .kind = .string,
        .description = description,
        .required = true,
    };
    var client = try mcp_client_mod.McpClient.init(gpa, "test", "echo", &.{}, null);
    var client_transferred = false;
    errdefer if (!client_transferred) client.deinit(io);
    client.lifecycle = .{
        .stdio = .{
            .process = mcp_client_mod.zeroedChild(),
            .status = .ready,
        },
    };
    try client.addTool("search", "Search the index", .{ .properties = props }, null);
    // The tool record now owns props/name/description.
    props_transferred = true;
    name_transferred = true;
    description_transferred = true;
    client_transferred = true;
    try manager.addClient(io, client);
}

test "addTestMcpSearchTool transfers schema ownership without double-free under OOM (#797)" {
    // `addClient` consumes the client on every path and deinits its tools on an
    // append OOM, freeing the schema `props` array. A caller errdefer that
    // still owned `props` would double-free. Sweep the allocator so every
    // allocation site is exercised; the backing testing allocator traps any
    // leak or double free.
    const underlying = std.testing.allocator;
    const io = std.testing.io;
    var saw_failure = false;
    var fail_index: usize = 0;
    while (fail_index <= 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(underlying, .{ .fail_index = fail_index });
        var manager = mcp_mod.McpManager.init(failing.allocator());
        defer manager.deinit(io);
        addTestMcpSearchTool(failing.allocator(), io, &manager) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_failure = true;
        };
    }
    try std.testing.expect(saw_failure);
}

fn makeCall(gpa: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !ai.ToolCall {
    return .{
        .call_id = .{ .value = try gpa.dupe(u8, id) },
        .name = try gpa.dupe(u8, name),
        .arguments = try gpa.dupe(u8, args),
    };
}

test "executor marks a non-zero plugin output as failed" {
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);

    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    const name = try gpa.dupe(u8, "lua__p__failed");
    errdefer gpa.free(name);
    const description = try gpa.dupe(u8, "failed plugin test tool");
    errdefer gpa.free(description);
    try registry.addPluginTool(gpa, .{
        .name = name,
        .description = description,
        .schema = .{ .properties = &.{} },
        .run = test_failed_run,
        .display = test_dummy_display,
        .userdata = undefined,
        .userdata_free = test_dummy_free,
    });

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = cwd,
        .tool_registry = &registry,
    });
    const call = try makeCall(gpa, "plugin_failed", "lua__p__failed", "{}");
    defer freeCall(gpa, call);
    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "handler diagnostic") != null);
}

test "executor stores oversized output and database tool retrieves it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);

    const connection = try db.Connection.open(":memory:", .{});
    var backend = try SessionBackend.openLocal(gpa, connection, "test-host", ":memory:");
    defer backend.deinit();
    if (backend.local) |*local| try migration.migrate(local, io);
    try backend.exec(io, "insert into sessions(id, cwd, project_key, created_at_ms, updated_at_ms) values (?, ?, ?, 1, 1)", &.{ .{ .text = "session-large" }, .{ .text = cwd }, .{ .text = "project-large" } });

    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    const large_name = try gpa.dupe(u8, "lua__p__large");
    const large_description = try gpa.dupe(u8, "large result test tool");
    registry.addPluginTool(gpa, .{
        .name = large_name,
        .description = large_description,
        .schema = .{ .properties = &.{} },
        .run = test_large_result_run,
        .display = test_dummy_display,
        .userdata = undefined,
        .userdata_free = test_dummy_free,
    }) catch |err| {
        gpa.free(large_name);
        gpa.free(large_description);
        return err;
    };

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .tool_registry = &registry,
        .session_backend = &backend,
        .session_id = "session-large",
        .tool_output_cap_bytes = output_policy.minimum_tool_output_cap_bytes,
    });
    const call = try makeCall(gpa, "large-result-call", "lua__p__large", "{}");
    defer freeCall(gpa, call);
    var stored = try executor.runOne(call, null);
    defer stored.deinit(gpa);
    try std.testing.expect(stored.content.len <= output_policy.minimum_tool_output_cap_bytes);
    try std.testing.expect(std.mem.indexOf(u8, stored.content, "read_tool_result") != null);
    try std.testing.expect(std.mem.indexOf(u8, stored.content, "large-result-call") != null);

    const read_call = try makeCall(gpa, "read-large-result", "database", "{\"action\":\"read_tool_result\",\"result_id\":\"large-result-call\",\"offset\":8216,\"limit\":8}");
    defer freeCall(gpa, read_call);
    var retrieved = try executor.runOne(read_call, null);
    defer retrieved.deinit(gpa);
    try std.testing.expect(!retrieved.failed);
    try std.testing.expect(std.mem.indexOf(u8, retrieved.content, "TAIL") != null);

    const shell_command = if (os.is_windows) "Write-Output ('x' * 9000)" else "printf '%09000d' 0";
    const shell_args = try std.fmt.allocPrint(gpa, "{{\"command\":\"{s}\",\"description\":\"emit a large test result\"}}", .{shell_command});
    defer gpa.free(shell_args);
    const shell_call = try makeCall(gpa, "shell-large-call", tools.shell_tool.name, shell_args);
    defer freeCall(gpa, shell_call);
    var shell_result = try executor.runOne(shell_call, null);
    defer shell_result.deinit(gpa);
    try std.testing.expect(shell_result.content.len <= output_policy.minimum_tool_output_cap_bytes);
    try std.testing.expect(std.mem.indexOf(u8, shell_result.content, "read_tool_result") != null);

    const shell_read_call = try makeCall(gpa, "read-shell-result", "database", "{\"action\":\"read_tool_result\",\"result_id\":\"shell-large-call\",\"offset\":8500,\"limit\":16}");
    defer freeCall(gpa, shell_read_call);
    var shell_retrieved = try executor.runOne(shell_read_call, null);
    defer shell_retrieved.deinit(gpa);
    try std.testing.expect(!shell_retrieved.failed);
    try std.testing.expect(std.mem.indexOf(u8, shell_retrieved.content, "00000000") != null or std.mem.indexOf(u8, shell_retrieved.content, "xxxxxxxx") != null);
}

test "executor propagates a real Lua plugin failure to completion observers" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const plugin_root = try std.fs.path.join(gpa, &.{
        cwd,
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "executor-plugin-failure",
    });
    defer gpa.free(plugin_root);
    std.Io.Dir.cwd().createDirPath(std.testing.io, plugin_root) catch {};
    var plugin_dir = try std.Io.Dir.openDir(.cwd(), std.testing.io, plugin_root, .{});
    defer plugin_dir.close(std.testing.io);
    try plugin_dir.writeFile(std.testing.io, .{
        .sub_path = "plugin.lua",
        .data =
        \\return { name = "executor-failure", version = "1.0.0", description = "executor failure test" }
        ,
    });
    try plugin_dir.writeFile(std.testing.io, .{
        .sub_path = "init.lua",
        .data =
        \\zay.register_tool({
        \\  name = "fail",
        \\  description = "returns an explicit failure",
        \\  parameters = {},
        \\  handler = function() return nil, "nope" end,
        \\})
        ,
    });

    var manager = lua_mod.PluginManager.init(gpa, std.testing.io, "", "");
    defer manager.deinit();
    _ = try manager.loadOne(plugin_root, false);

    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    const descriptors = try lua_registry_bridge.buildPluginToolDescriptors(gpa, &manager);
    for (descriptors) |descriptor| try registry.addPluginTool(gpa, descriptor);
    gpa.free(descriptors);

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = cwd,
        .tool_registry = &registry,
        .plugin_manager = &manager,
    });
    const call = try makeCall(
        gpa,
        "lua-failure",
        "lua__executor-failure__fail",
        "{}",
    );
    defer freeCall(gpa, call);

    const Capture = struct {
        failed: bool = false,
        fn onStarted(_: *@This(), _: ai.ToolCall) anyerror!void {}
        fn onFinished(ctx: *@This(), result: *const ToolResult) anyerror!void {
            ctx.failed = result.failed;
        }
        fn approve(_: *@This(), _: ai.ToolCall, _: []const u8) anyerror!bool {
            return false;
        }
    };
    var capture = Capture{};
    const observer = ToolCallObserver(Capture){
        .ctx = &capture,
        .on_started = Capture.onStarted,
        .on_finished = Capture.onFinished,
        .approve_unsafe_bash = Capture.approve,
    };

    const results = try executor.runAll(&.{call}, observer);
    defer {
        for (results) |*result| result.deinit(gpa);
        gpa.free(results);
    }
    try std.testing.expect(results[0].failed);
    try std.testing.expect(capture.failed);
    try std.testing.expect(std.mem.indexOf(u8, results[0].content, "nope") != null);
}

test "valid bash call still dispatches after schema validation" {
    // Positive control: the runAll happy path (bash host). On Windows the model
    // faces pwsh; the mirror "valid pwsh call still dispatches" covers that host.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const call = try makeCall(gpa, "call_ok", tools.shell_tool.name, "{\"command\":\"printf ok\",\"description\":\"Print ok\"}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(!result.failed);
    // The model-facing observation echoes the command first.
    try std.testing.expect(std.mem.indexOf(u8, result.content, "ok") != null);
}

test "valid pwsh call still dispatches after schema validation" {
    // Windows-only mirror of the positive-control above (pwsh host).
    if (!os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = cwd });

    const call = try makeCall(gpa, "call_ok", tools.shell_tool.name, "{\"command\":\"Write-Output pwsh-ok\",\"description\":\"Print ok\"}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(!result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "pwsh-ok") != null);
}

// #5: identical read-only shell calls replay from the session cache; a
// mutating command invalidates it. Runs on both hosts (bash/pwsh verb
// variants are host-appropriate).
test "executor replays identical read-only shell calls from the result cache" {
    const gpa = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    var cache = result_cache_mod.ResultCache.init(gpa);
    defer cache.deinit();
    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = cwd,
        .result_cache = &cache,
    });

    const pwd_args = if (os.is_windows)
        "{\"command\":\"Get-Location\",\"description\":\"where am I\"}"
    else
        "{\"command\":\"pwd\",\"description\":\"where am I\"}";

    // First run executes for real — no cache marker.
    const call1 = try makeCall(gpa, "c1", tools.shell_tool.name, pwd_args);
    defer freeCall(gpa, call1);
    var r1 = try executor.runOne(call1, null);
    defer r1.deinit(gpa);
    try std.testing.expect(!r1.failed);
    try std.testing.expect(std.mem.indexOf(u8, r1.content, "[cached result") == null);

    // Identical command with a different description replays the marked hit.
    const replay_args = if (os.is_windows)
        "{\"description\":\"recheck\",\"command\":\"Get-Location\"}"
    else
        "{\"description\":\"recheck\",\"command\":\"pwd\"}";
    const call2 = try makeCall(gpa, "c2", tools.shell_tool.name, replay_args);
    defer freeCall(gpa, call2);
    var r2 = try executor.runOne(call2, null);
    defer r2.deinit(gpa);
    try std.testing.expect(!r2.failed);
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "[cached result") != null);

    // A mutating command clears the cache (and runs uncached itself).
    const mkdir_args = if (os.is_windows)
        "{\"command\":\"$null = New-Item -ItemType Directory -Force .zig-cache/rc-test\",\"description\":\"mkdir\"}"
    else
        "{\"command\":\"mkdir -p .zig-cache/rc-test\",\"description\":\"mkdir\"}";
    const call3 = try makeCall(gpa, "c3", tools.shell_tool.name, mkdir_args);
    defer freeCall(gpa, call3);
    var r3 = try executor.runOne(call3, null);
    defer r3.deinit(gpa);
    try std.testing.expect(!r3.failed);

    // After the mutation the same read-only call executes for real again.
    const call4 = try makeCall(gpa, "c4", tools.shell_tool.name, pwd_args);
    defer freeCall(gpa, call4);
    var r4 = try executor.runOne(call4, null);
    defer r4.deinit(gpa);
    try std.testing.expect(!r4.failed);
    try std.testing.expect(std.mem.indexOf(u8, r4.content, "[cached result") == null);
}

fn freeCall(gpa: std.mem.Allocator, call: ai.ToolCall) void {
    gpa.free(call.call_id.value);
    gpa.free(call.name);
    gpa.free(call.arguments);
}

test "executor rejects bash call with missing required argument" {
    const gpa = std.testing.allocator;
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp" });

    const call = try makeCall(gpa, "call_v", tools.shell_tool.name, "{}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    const prefix = try std.fmt.allocPrint(gpa, "Invalid arguments for tool '{s}'", .{tools.shell_tool.name});
    defer gpa.free(prefix);
    try std.testing.expect(std.mem.indexOf(u8, result.content, prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`command` is required") != null);
}

test "executor rejects bash call with wrong type" {
    const gpa = std.testing.allocator;
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp" });

    const call = try makeCall(gpa, "call_t", tools.shell_tool.name, "{\"command\":42}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`command` must be string") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "(got: 42)") != null);
}

test "executor rejects bash call with invalid JSON" {
    const gpa = std.testing.allocator;
    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp" });

    const call = try makeCall(gpa, "call_j", tools.shell_tool.name, "{bad");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "must be valid JSON") != null);
}

test "executor rejects plugin tool call with enum violation" {
    const gpa = std.testing.allocator;
    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    try addPluginModeTool(gpa, &registry);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .tool_registry = &registry });

    const call = try makeCall(gpa, "call_e", "lua__p__mode", "{\"mode\":\"turbo\"}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`mode` must be one of: fast, slow") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "turbo") != null);
}

test "executor rejects plugin tool call with missing required argument" {
    const gpa = std.testing.allocator;
    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    try addPluginModeTool(gpa, &registry);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .tool_registry = &registry });

    const call = try makeCall(gpa, "call_m", "lua__p__mode", "{}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`mode` is required") != null);
}

test "executor rejects plugin tool call with wrong type" {
    const gpa = std.testing.allocator;
    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    try addPluginModeTool(gpa, &registry);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .tool_registry = &registry });

    const call = try makeCall(gpa, "call_pt", "lua__p__mode", "{\"mode\":42}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`mode` must be string") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "(got: 42)") != null);
}

test "executor rejects plugin tool call with invalid JSON" {
    const gpa = std.testing.allocator;
    var registry = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer registry.deinit(gpa);
    try addPluginModeTool(gpa, &registry);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .tool_registry = &registry });

    const call = try makeCall(gpa, "call_pj", "lua__p__mode", "{bad");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "must be valid JSON") != null);
}

test "executor rejects MCP tool call with missing required field" {
    const gpa = std.testing.allocator;
    var manager = mcp_mod.McpManager.init(gpa);
    defer manager.deinit(std.testing.io);
    try addTestMcpSearchTool(gpa, std.testing.io, &manager);

    // MCP tools dispatch through the registry now — sync the records first.
    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);
    try reg.syncMcpTools(gpa, &manager);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .mcp_manager = &manager, .tool_registry = &reg });

    const call = try makeCall(gpa, "call_mcp", "mcp__test__search", "{}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`query` is required") != null);
}

test "valid MCP tool call reaches the registry bridge, not unknown-tool" {
    // The registry→bridge half of MCP dispatch (regression for the
    // "workers can't use MCP" premise): a VALID call must get past registry
    // lookup — "unknown tool" is exactly the failure this pins against — and
    // schema validation, and reach runMcpTool. The fixture client's zeroed
    // child makes the transport fail, so `MCP tool 'search' failed: ...` IS
    // the success signal: dispatch reached the MCP bridge.
    const gpa = std.testing.allocator;
    var manager = mcp_mod.McpManager.init(gpa);
    defer manager.deinit(std.testing.io);
    try addTestMcpSearchTool(gpa, std.testing.io, &manager);

    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);
    try reg.syncMcpTools(gpa, &manager);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .mcp_manager = &manager, .tool_registry = &reg });

    const call = try makeCall(gpa, "call_mcp_ok", "mcp__test__search", "{\"query\":\"x\"}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed); // transport failure on the fake child — expected
    try std.testing.expect(std.mem.indexOf(u8, result.content, "unknown tool") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "MCP tool 'search' failed") != null);
}

test "ExecutorService.runAll keeps the batch cwd visible to observer callbacks" {
    // POSIX-gated: uses tmpDir for a temp dir whose path differs from the
    // process cwd, simulating the lane/resume differential.
    if (os.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const fake_cwd = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(fake_cwd);

    // Recording observer captures the executor state the ExecutorBridge's
    // dispatch ctx is derived from (cwd + cancel + classifier URL) at
    // on_started and on_finished — the values a plugin event dispatch now
    // receives instead of the old threadlocal plugin_cwd_slot.
    const Recording = struct {
        executor: *ExecutorService,
        started_cwd: ?[]const u8 = null,
        finished_cwd: ?[]const u8 = null,
        started_cancel: ?*const std.atomic.Value(bool) = null,
        started_classifier_url: ?[]const u8 = null,
    };
    var rec: Recording = undefined;

    const Obs = struct {
        pub fn onStarted(ctx: *Recording, _: ai.ToolCall) anyerror!void {
            ctx.started_cwd = ctx.executor.cwd;
            ctx.started_cancel = ctx.executor.ctx.cancel_requested;
            ctx.started_classifier_url = ctx.executor.ctx.bash_classifier_url;
        }
        pub fn onFinished(ctx: *Recording, _: *const ToolResult) anyerror!void {
            ctx.finished_cwd = ctx.executor.cwd;
        }
        pub fn approve(_: *Recording, _: ai.ToolCall, _: []const u8) anyerror!bool {
            return true;
        }
    };

    var cancel_flag: std.atomic.Value(bool) = .init(false);
    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = fake_cwd,
        .tool_registry = null,
        .mcp_manager = null,
        .lane_bridge = null,
        .lane_requester = null,
        .cancel_requested = &cancel_flag,
        .bash_classifier_url = "http://127.0.0.1:9/classify",
    });
    rec = .{ .executor = &executor };

    // Use a non-empty call list so observer fires. We use a call with an
    // unknown tool name that will produce a failure result quickly.
    const calls = [_]ai.ToolCall{
        try makeCall(gpa, "call_1", "nonexistent_tool", "{}"),
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    const observer: ToolCallObserver(Recording) = .{
        .ctx = &rec,
        .on_started = Obs.onStarted,
        .on_finished = Obs.onFinished,
        .approve_unsafe_bash = Obs.approve,
    };
    const results = try executor.runAll(&calls, observer);
    defer {
        for (results) |*r| r.deinit(gpa);
        gpa.free(results);
    }

    // The dispatch ctx the bridge would hand emitEvent carries the executor's
    // cwd, cancel flag, and classifier URL during both observer callbacks.
    try std.testing.expectEqualStrings(fake_cwd, rec.started_cwd orelse "");
    try std.testing.expectEqualStrings(fake_cwd, rec.finished_cwd orelse "");
    try std.testing.expectEqual(&cancel_flag, rec.started_cancel.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/classify", rec.started_classifier_url orelse "");
}

test "executor rejects MCP tool call with wrong type" {
    const gpa = std.testing.allocator;
    var manager = mcp_mod.McpManager.init(gpa);
    defer manager.deinit(std.testing.io);
    try addTestMcpSearchTool(gpa, std.testing.io, &manager);

    // MCP tools dispatch through the registry now — sync the records first.
    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);
    try reg.syncMcpTools(gpa, &manager);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .mcp_manager = &manager, .tool_registry = &reg });

    const call = try makeCall(gpa, "call_mcp", "mcp__test__search", "{\"query\":42}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "`query` must be string") != null);
}

test "executor rejects MCP tool call with invalid JSON" {
    const gpa = std.testing.allocator;
    var manager = mcp_mod.McpManager.init(gpa);
    defer manager.deinit(std.testing.io);
    try addTestMcpSearchTool(gpa, std.testing.io, &manager);

    // MCP tools dispatch through the registry now — sync the records first.
    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);
    try reg.syncMcpTools(gpa, &manager);

    var executor = ExecutorService.init(.{ .gpa = gpa, .io = std.testing.io, .cwd = "/tmp", .mcp_manager = &manager, .tool_registry = &reg });

    const call = try makeCall(gpa, "call_mcp", "mcp__test__search", "{bad");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);
    try std.testing.expect(result.failed);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "must be valid JSON") != null);
}

// ── Mid-batch re-rooting tests (C1) ──

/// Outcome shuttle for running `runAll` on a worker thread while the main
/// thread services the bridge.
const RerootOutcome = struct {
    results: []ToolResult = &.{},
    err: ?anyerror = null,
    /// Executor owning the batch; the reroot assertion reads its live cwd.
    executor: ?*ExecutorService = null,
    /// Captured executor cwd at on_started of the post-enter call — the
    /// value the ExecutorBridge's dispatch ctx (and thus plugin event
    /// dispatches) would carry after the mid-batch reroot.
    captured_cwd: ?[]const u8 = null,
};

/// Spin until the bridge has a pending request, then service until `done` —
/// covers batches that post several lane ops in sequence.
fn serviceUntilDone(
    bridge: *lane_bridge.LaneBridge,
    ctx: *anyopaque,
    handler: *const fn (*anyopaque, *const lane_bridge.Request) ?lane_bridge.Response,
    done: *const std.atomic.Value(bool),
) void {
    while (!done.load(.acquire)) {
        bridge.service(std.testing.io, ctx, handler);
        std.testing.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    // Drain anything posted between the last service and the done flag.
    bridge.service(std.testing.io, ctx, handler);
}

test "executor re-roots mid-batch after lane enter" {
    const gpa = std.testing.allocator;

    // The lane worktree the fake UI resolves `enter` with.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const lane_path = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(lane_path);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, cwd_abs, .none);
    defer agent.deinit();
    var bridge: lane_bridge.LaneBridge = .{};
    var registry = try tools.ToolRegistry.init(gpa, &internal_lane_test_tools);
    defer registry.deinit(gpa);

    const Handler = struct {
        fn handle(ctx: *anyopaque, req: *const lane_bridge.Request) ?lane_bridge.Response {
            const path: *const []u8 = @ptrCast(@alignCast(ctx));
            std.debug.assert(req.op == .enter);
            return lane_bridge.response(std.testing.allocator, "entered\n", .{}, null, path.*) catch unreachable;
        }
    };

    const SlotObserver = struct {
        pub fn on_started(ctx: *RerootOutcome, _: ai.ToolCall) !void {
            ctx.captured_cwd = ctx.executor.?.cwd;
        }
        pub fn on_finished(_: *RerootOutcome, _: *const ToolResult) !void {}
        pub fn approve_unsafe_bash(_: *RerootOutcome, _: ai.ToolCall, _: []const u8) anyerror!bool {
            return true;
        }
    };

    const calls = [_]ai.ToolCall{
        try makeCall(gpa, "call_enter", "lane", "{\"command\":\"enter\",\"lane\":\"abc\"}"),
        try makeCall(gpa, "call_pwd", tools.shell_tool.name, if (os.is_windows)
            "{\"command\":\"Get-Location | Select-Object -ExpandProperty Path\",\"description\":\"Show cwd\"}"
        else
            "{\"command\":\"pwd\",\"description\":\"Show cwd\"}"),
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = cwd_abs,
        .lane_bridge = &bridge,
        .lane_requester = &agent,
        .tool_registry = &registry,
    });

    const Worker = struct {
        fn run(exec: *ExecutorService, batch: []const ai.ToolCall, out: *RerootOutcome, done: *std.atomic.Value(bool)) void {
            const observer: ToolCallObserver(RerootOutcome) = .{
                .ctx = out,
                .on_started = SlotObserver.on_started,
                .on_finished = SlotObserver.on_finished,
                .approve_unsafe_bash = SlotObserver.approve_unsafe_bash,
            };
            out.results = exec.runAll(batch, observer) catch |err| {
                out.err = err;
                done.store(true, .release);
                return;
            };
            done.store(true, .release);
        }
    };

    var outcome = RerootOutcome{ .executor = &executor };
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &executor, &calls, &outcome, &done });
    const lane_ctx: *anyopaque = @ptrCast(@constCast(&lane_path));
    serviceUntilDone(&bridge, lane_ctx, &Handler.handle, &done);
    thread.join();

    if (outcome.err) |err| return err;
    defer {
        for (outcome.results) |*r| r.deinit(gpa);
        gpa.free(outcome.results);
    }
    try std.testing.expectEqual(@as(usize, 2), outcome.results.len);
    try std.testing.expect(!outcome.results[1].failed);
    // The native shell call after `enter` ran in the lane worktree, not the batch-start root.
    try std.testing.expect(std.mem.indexOf(u8, outcome.results[1].content, lane_path) != null);
    // Verify the executor cwd (the dispatch ctx source) was refreshed to the
    // lane path for the post-enter call.
    try std.testing.expectEqualStrings(lane_path, outcome.captured_cwd orelse "");
}

test "executor re-roots back on lane leave" {
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd_abs);
    const lane_path = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(lane_path);

    var agent = agent_mod.Agent.init(gpa, std.testing.io, cwd_abs, .none);
    defer agent.deinit();
    var bridge: lane_bridge.LaneBridge = .{};
    var registry = try tools.ToolRegistry.init(gpa, &internal_lane_test_tools);
    defer registry.deinit(gpa);

    const Handler = struct {
        fn handle(ctx: *anyopaque, req: *const lane_bridge.Request) ?lane_bridge.Response {
            const path: *const []u8 = @ptrCast(@alignCast(ctx));
            return switch (req.op) {
                .enter => lane_bridge.response(std.testing.allocator, "entered\n", .{}, null, path.*) catch unreachable,
                .leave => lane_bridge.response(std.testing.allocator, "left\n", .{}, null, null) catch unreachable,
                else => unreachable,
            };
        }
    };

    const calls = [_]ai.ToolCall{
        try makeCall(gpa, "call_enter", "lane", "{\"command\":\"enter\",\"lane\":\"abc\"}"),
        try makeCall(gpa, "call_leave", "lane", "{\"command\":\"leave\",\"lane\":\"abc\"}"),
        try makeCall(gpa, "call_pwd", tools.shell_tool.name, if (os.is_windows)
            "{\"command\":\"Get-Location | Select-Object -ExpandProperty Path\",\"description\":\"Show cwd\"}"
        else
            "{\"command\":\"pwd\",\"description\":\"Show cwd\"}"),
    };
    defer for (calls) |c| {
        gpa.free(c.call_id.value);
        gpa.free(c.name);
        gpa.free(c.arguments);
    };

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = cwd_abs,
        .lane_bridge = &bridge,
        .lane_requester = &agent,
        .tool_registry = &registry,
    });

    const Worker = struct {
        fn run(exec: *ExecutorService, batch: []const ai.ToolCall, out: *RerootOutcome, done: *std.atomic.Value(bool)) void {
            out.results = exec.runAll(batch, noopObserver(u8)) catch |err| {
                out.err = err;
                done.store(true, .release);
                return;
            };
            done.store(true, .release);
        }
    };

    var outcome = RerootOutcome{};
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &executor, &calls, &outcome, &done });
    const lane_ctx: *anyopaque = @ptrCast(@constCast(&lane_path));
    serviceUntilDone(&bridge, lane_ctx, &Handler.handle, &done);
    thread.join();

    if (outcome.err) |err| return err;
    defer {
        for (outcome.results) |*r| r.deinit(gpa);
        gpa.free(outcome.results);
    }
    try std.testing.expectEqual(@as(usize, 3), outcome.results.len);
    try std.testing.expect(!outcome.results[2].failed);
    // After `leave` the root is back at the session cwd.
    try std.testing.expect(std.mem.indexOf(u8, outcome.results[2].content, cwd_abs) != null);
    try std.testing.expect(agent.workspaceBorrow() == null);
}

test "freesAllAllocatedFields_whenDeinitedWithOptionalFields" {
    const gpa = std.testing.allocator;

    const content = try gpa.dupe(u8, "sample content");
    errdefer gpa.free(content);

    const label = try gpa.dupe(u8, "sample label");
    errdefer gpa.free(label);

    const expanded_label = try gpa.dupe(u8, "sample expanded label");
    errdefer gpa.free(expanded_label);

    const display_body = try gpa.dupe(u8, "sample display body");
    errdefer gpa.free(display_body);

    var res = try ToolResult.init(gpa, .{
        .call_id = "call_123",
        .name = "bash",
        .stderr = "sample stderr",
        .content = content,
        .display = .{
            .label = label,
            .expanded_label = expanded_label,
        },
        .display_body = display_body,
        .display_kind = .text,
        .failed = false,
        .end_turn = false,
    });

    res.deinit(gpa);
}

test "takeHistoryChannels moves the history trio and leaves a deinit-safe shell" {
    const gpa = std.testing.allocator;

    const content = try gpa.dupe(u8, "observation");
    errdefer gpa.free(content);
    const label = try gpa.dupe(u8, "label");
    errdefer gpa.free(label);
    const expanded_label = try gpa.dupe(u8, "expanded");
    errdefer gpa.free(expanded_label);
    const display_body = try gpa.dupe(u8, "body");
    errdefer gpa.free(display_body);

    var res = try ToolResult.init(gpa, .{
        .call_id = "call_123",
        .name = "bash",
        .stderr = "boom",
        .content = content,
        .display = .{ .label = label, .expanded_label = expanded_label },
        .display_body = display_body,
    });

    const channels = res.takeHistoryChannels(gpa);
    // The moved channels are ours now; the shell must survive a deinit
    // (freeing nothing) so a persistence failure after the take stays
    // exactly once per allocation.
    defer {
        gpa.free(channels.call_id.value);
        gpa.free(channels.content);
        gpa.free(channels.display_label);
        res.deinit(gpa);
    }
    try std.testing.expectEqualStrings("observation", channels.content);
    try std.testing.expectEqualStrings("call_123", channels.call_id.value);
    try std.testing.expectEqualStrings("label", channels.display_label);
    try std.testing.expectEqualStrings("", res.name);
    try std.testing.expectEqual(@as(?[]u8, null), res.display_expanded_label);
    try std.testing.expectEqual(@as(?[]u8, null), res.stderr);
}

test "freesAllAllocatedFields_whenDeinitedWithoutOptionalFields" {
    const gpa = std.testing.allocator;

    const content = try gpa.dupe(u8, "sample content");
    errdefer gpa.free(content);

    const label = try gpa.dupe(u8, "sample label");
    errdefer gpa.free(label);

    const display_body = try gpa.dupe(u8, "sample display body");
    errdefer gpa.free(display_body);

    var res = try ToolResult.init(gpa, .{
        .call_id = "call_123",
        .name = "bash",
        .stderr = null,
        .content = content,
        .display = .{
            .label = label,
            .expanded_label = null,
        },
        .display_body = display_body,
        .display_kind = .text,
        .failed = false,
        .end_turn = false,
    });

    res.deinit(gpa);
}

test "ExecutorService.runAll halts with error.Canceled when cancel_requested is set mid-batch" {
    const gpa = std.testing.allocator;

    var cancelled = std.atomic.Value(bool).init(false);
    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = "/tmp",
        .cancel_requested = &cancelled,
    });

    const call1 = try makeCall(gpa, "call_1", tools.shellToolName, "{\"command\":\"echo 1\"}");
    defer {
        gpa.free(call1.call_id.value);
        gpa.free(call1.name);
        gpa.free(call1.arguments);
    }
    const call2 = try makeCall(gpa, "call_2", tools.shellToolName, "{\"command\":\"echo 2\"}");
    defer {
        gpa.free(call2.call_id.value);
        gpa.free(call2.name);
        gpa.free(call2.arguments);
    }

    const TestObs = struct {
        cancel_ptr: *std.atomic.Value(bool),
        finished_count: usize = 0,

        pub fn onStarted(_: *@This(), _: ai.ToolCall) anyerror!void {}
        pub fn onFinished(self: *@This(), _: *const ToolResult) anyerror!void {
            self.finished_count += 1;
            // Trip cancellation after call 1 finishes
            self.cancel_ptr.store(true, .release);
        }
        pub fn approve(_: *@This(), _: ai.ToolCall, _: []const u8) anyerror!bool {
            return true;
        }
    };

    var obs = TestObs{ .cancel_ptr = &cancelled };
    const observer_val = ToolCallObserver(TestObs){
        .ctx = &obs,
        .on_started = TestObs.onStarted,
        .on_finished = TestObs.onFinished,
        .approve_unsafe_bash = TestObs.approve,
    };

    const err = executor.runAll(&.{ call1, call2 }, observer_val);
    try std.testing.expectError(error.Canceled, err);
    try std.testing.expectEqual(@as(usize, 1), obs.finished_count);
}

test "ExecutorService runErrorResult resolves custom display via tool_registry" {
    const gpa = std.testing.allocator;

    const custom_display_fn = struct {
        fn display(alloc: std.mem.Allocator, _: []const u8, _: tool_common.Env) std.mem.Allocator.Error!tool_common.ToolDisplay {
            return .{ .label = try alloc.dupe(u8, "Plugin Display Formatter") };
        }
    }.display;

    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);

    const plugin_name = try gpa.dupe(u8, "lua__custom__tool");
    const plugin_desc = try gpa.dupe(u8, "Custom plugin tool");
    const schema_props = [_]tools.Schema.Property{.{
        .name = "required_field",
        .kind = .string,
        .description = "Must be provided",
        .required = true,
    }};

    try reg.addPluginTool(gpa, .{
        .name = plugin_name,
        .description = plugin_desc,
        .schema = .{ .properties = &schema_props },
        .run = undefined,
        .display = custom_display_fn,
    });

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = "/tmp",
        .tool_registry = &reg,
    });

    // Send invalid call missing `required_field`
    const call = try makeCall(gpa, "call_invalid", "lua__custom__tool", "{}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var result = try executor.runOne(call, null);
    defer result.deinit(gpa);

    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("Plugin Display Formatter", result.display_label);
}

test "makeLargeResultPreview bounds when cap_bytes is smaller than footer without failing" {
    const gpa = std.testing.allocator;
    const source = "This is a very long command output that exceeds caps.";
    const footer = "This is a footer that is longer than the cap bytes limit";
    const cap_bytes: u32 = 20;

    const preview = try makeLargeResultPreview(gpa, source, footer, cap_bytes);
    defer gpa.free(preview);

    try std.testing.expect(preview.len <= cap_bytes);
    // #443: the retrieval footer must survive truncation, never be dropped —
    // the preview is the "\n\n" separator followed by a prefix of the footer,
    // still within the cap.
    try std.testing.expect(preview.len >= 2);
    try std.testing.expectEqualStrings("\n\n", preview[0..2]);
    try std.testing.expect(preview[2..].len > 0);
    try std.testing.expect(std.mem.startsWith(u8, footer, preview[2..]));

    // Tiny caps (below separator + one footer byte) cannot hold any footer
    // content: the bare-prune fallback keeps the ≤cap bound there.
    const tiny = try makeLargeResultPreview(gpa, source, footer, 2);
    defer gpa.free(tiny);
    try std.testing.expect(tiny.len <= 2);
}

test "ExecutorService produceViaRegistry dispatches via direct lookup without mutating registry scratch" {
    const gpa = std.testing.allocator;

    const fake_tool_fn = struct {
        fn run(alloc: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8, _: tool_common.Env) tools.Error!tools.Output {
            return .{
                .stdout = try alloc.dupe(u8, "fake success"),
                .stderr = try alloc.dupe(u8, ""),
                .code = 0,
            };
        }
        fn display(alloc: std.mem.Allocator, _: []const u8, _: tool_common.Env) std.mem.Allocator.Error!tool_common.ToolDisplay {
            return .{ .label = try alloc.dupe(u8, "fake") };
        }
    };

    var reg = try tools.ToolRegistry.init(gpa, tools.builtinRegistry());
    defer reg.deinit(gpa);

    const plugin_name = try gpa.dupe(u8, "test__fake_tool");
    const plugin_desc = try gpa.dupe(u8, "Fake test tool");
    try reg.addPluginTool(gpa, .{
        .name = plugin_name,
        .description = plugin_desc,
        .schema = .{ .properties = &.{} },
        .run = fake_tool_fn.run,
        .display = fake_tool_fn.display,
    });

    // Populate scratch with a marker to verify produceViaRegistry does not mutate scratch
    try reg.scratch.append(gpa, .{
        .name = "marker",
        .description = "marker",
        .schema = .{ .properties = &.{} },
        .run = fake_tool_fn.run,
        .display = fake_tool_fn.display,
    });
    const scratch_len_before = reg.scratch.items.len;

    var executor = ExecutorService.init(.{
        .gpa = gpa,
        .io = std.testing.io,
        .cwd = "/tmp",
        .tool_registry = &reg,
    });

    const call = try makeCall(gpa, "call_test", "test__fake_tool", "{}");
    defer {
        gpa.free(call.call_id.value);
        gpa.free(call.name);
        gpa.free(call.arguments);
    }

    var output = try executor.produceViaRegistry(call);
    defer output.deinit(gpa);

    try std.testing.expectEqualStrings("fake success", output.stdout);
    // Registry scratch must remain untouched by produceViaRegistry!
    try std.testing.expectEqual(scratch_len_before, reg.scratch.items.len);
}
