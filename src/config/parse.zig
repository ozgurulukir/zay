//! JSON parse/serialize, file I/O, and layer-merge logic for Zay config.
//!
//! Extracted from config.zig to keep the facade small. This file owns:
//!   - Layered load (global → project → env) and merge algebra
//!   - JSON parse (camelCase + snake_case compat) and serialize
//!   - File read/write with atomic rename
//!   - All inline tests for the above
//!
//! Types (Config, Diagnostic, LoadResult, ContextSettings, CompactionSettings)
//! live in config.zig; provider/model types in provider.zig; MCP types in mcp.zig.
//!
//! Layout map (strictly production → tests, per #365; a single `// ---`
//! banner marks the one boundary):
//!
//!     ~26–2351  production — parse/merge/file-IO helpers, layered load and
//!               merge algebra, parse layer (parseResponsePolicy, config paths)
//!    ~2353–end  tests — the bulk of the suite plus the layer-merge
//!               env-expansion notices and response-policy overlay tests
//!
//! The banner carries the region role so a scroll lands visibly in either
//! production or tests. This map is the contract the banner annotates; keep
//! both in sync when moving code.

const std = @import("std");
/// Leaf vocabulary imports: config reaches into ai leaves directly, never
/// through the `ai.zig` umbrella (whose graph hangs the whole wire stack).
const ReasoningEffort = @import("../ai/reasoning_effort.zig").ReasoningEffort;
const response_policy = @import("../ai/response_policy.zig");
const platform = @import("platform");
const paths = @import("../paths.zig");

const log = std.log.scoped(.config);

const config_mod = @import("config.zig");
const mcp_naming = @import("../mcp/naming.zig");
const provider_types = @import("provider.zig");
const mcp_types = @import("mcp.zig");
const plugin_types = @import("plugin.zig");

const Config = config_mod.Config;
const DatabaseConfig = config_mod.DatabaseConfig;
const DatabaseBackendKind = config_mod.DatabaseBackendKind;
const ContextSettings = config_mod.ContextSettings;
const CompactionSettings = config_mod.CompactionSettings;
const ToastSettings = config_mod.ToastSettings;
const TuiSettings = config_mod.TuiSettings;
const FuzzyHighlightStyle = config_mod.FuzzyHighlightStyle;
const SplitMode = config_mod.SplitMode;
const Diagnostic = config_mod.Diagnostic;
const appendConfigError = config_mod.appendConfigError;
const LoadResult = config_mod.LoadResult;
const LoadedConfig = config_mod.LoadedConfig;

/// Default `TuiSettings` — the single source for the "still at its default?"
/// sentinels in `hasNonDefaultTui` and `writeTui` (same idiom as `d` in
/// `hasNonDefaultContext`). Field initializers live in `config.zig`;
/// comparing against `default_tui.<field>` instead of re-typed literals
/// keeps serialization in lockstep when a default changes. The merge overlay
/// does NOT compare against it: since #447 it gates on the per-field
/// `<field>_is_set` presence flags instead.
const default_tui: TuiSettings = .{};

/// Floor for `overrideContextWindow`/`contextWindow` parses — values below a
/// real model window are treated as absent rather than clamped.
const context_window_floor_tokens: u32 = 1024;
/// Accepted band for `toolCallLimitPerTurn`. The default lives in
/// `config.zig` (`default_tool_call_limit_per_turn`); out-of-band values are
/// dropped (the field stays null → default), matching sibling knobs.
const tool_call_limit_min: u32 = 1;
const tool_call_limit_max: u32 = 1000;
/// Accepted ceiling for `maxRetries` (0 disables retries; 10 prevents
/// runaway retry loops). Out-of-band values are dropped to null → default.
const max_retries_max: u32 = 10;
/// Accepted ceiling for `retryBaseDelayMs` (matches `http.retry_max_delay_ms`).
/// Out-of-band values are dropped to null → default.
const retry_base_delay_ms_max: u32 = 8000;
/// Accepted band for `minSplitWidth`; out-of-band values are dropped (the
/// field keeps its default), matching the toast-setting convention.
const min_split_width_min: u16 = 80;
const min_split_width_max: u16 = 500;

/// Accepted band for `maxContentWidth` (0 disables the cap); out-of-band
/// values are dropped, matching the minSplitWidth convention.
const max_content_width_min: u16 = config_mod.max_content_width_min;
const max_content_width_max: u16 = config_mod.max_content_width_max;
/// Max length for `systemPrompt` (schema `maxLength: 10000`). Longer values
/// are dropped with a diagnostic — a silently-truncated prompt would change
/// semantics, so the field never clamps. Public: the settings editor's
/// write-time check must count the same unit (code points, not bytes).
pub const max_system_prompt_chars: usize = 10_000;
/// Max byte length for `plugins.<name>.settings`, applied to both the
/// escaped-string form and the canonical serialized inline-object form.
/// Oversized settings are dropped with a diagnostic; the plugin still loads
/// unconfigured (schema `maxLength: 65536` on the string branch).
const max_plugin_settings_bytes: usize = 65_536;
/// Max config file size accepted by `loadFile`. Enforced on the READ result,
/// not via the stat's size: the file can grow between the stat and the read,
/// and a stat-sized buffer previously turned that race into a misleading
/// EndOfStream diagnostic instead of FileTooBig (#447).
const max_config_bytes: usize = 32 * 1024;

const Provider = provider_types.Provider;
const AdapterKind = provider_types.AdapterKind;
const Model = provider_types.Model;
const BaseUrl = provider_types.BaseUrl;
const ReasoningSetting = provider_types.ReasoningSetting;
const ProviderModel = provider_types.ProviderModel;
const ProviderHeader = provider_types.ProviderHeader;
const ProviderConfig = provider_types.ProviderConfig;
const ModelSelection = provider_types.ModelSelection;
const providers_by_name = provider_types.providers_by_name;
const catalogueProviders = provider_types.catalogueProviders;

const McpHeader = mcp_types.McpHeader;
const McpServerConfig = mcp_types.McpServerConfig;
const cloneHeaders = mcp_types.cloneHeaders;
const freeHeaders = mcp_types.freeHeaders;
const mcpServerFromUrl = mcp_types.mcpServerFromUrl;
const expandMcpServer = mcp_types.expandMcpServer;

const PluginConfig = plugin_types.PluginConfig;

const assert = std.debug.assert;

pub fn load(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    home_dir: []const u8,
    env: anytype,
) !LoadResult {
    const arena_state = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena_state);
    arena_state.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const loaded = try loadInto(gpa, io, cwd, home_dir, env, arena_state.allocator());
    return .{
        .config = loaded.config,
        .diagnostics = loaded.diagnostics,
        .arena_state = arena_state,
    };
}

/// Variant of `load` that merges the config layers into a caller-owned
/// arena. Used by the TUI's cross-project resume: the App's long-lived
/// config arena receives the freshly merged tree directly, so installing
/// it (`app.cached_config = loaded.config`) needs no ownership transfer
/// and no per-load arena teardown — the old tree's slices simply stay
/// valid inside the arena until the owner releases it.
pub fn loadInto(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    home_dir: []const u8,
    env: anytype,
    arena: std.mem.Allocator,
) !LoadedConfig {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |*d| d.deinit(gpa);
        diagnostics.deinit(gpa);
    }

    var global = try loadGlobalFile(gpa, io, home_dir, &diagnostics);
    defer global.deinit(gpa);

    var project = try loadProjectFile(gpa, io, cwd, &diagnostics);
    defer project.deinit(gpa);

    // #107 trust notice: make project-layer `{env:VAR}` header expansion
    // visible BEFORE any request can carry the expanded value. Logged at load
    // so both model-list probes and inference requests are covered by one
    // gate; warn-level lines route to the TUI toast bus.
    _ = warnProjectLayerEnvExpansion(&project);

    var env_layer = try loadEnv(gpa, env, &diagnostics);
    defer env_layer.deinit(gpa);

    // The merge phase runs against the caller's arena (for `load`, an arena
    // owned by the returned LoadResult). Diagnostics stay gpa-owned (they
    // outlive the result via takeDiagnostics), but every allocation the
    // merge algebra makes — overlay dupes, clones, list growth — lands in
    // the arena, so every `free` inside it becomes an arena no-op. The
    // clone-before-free ordering and errdefer juggling the merge path needs
    // under a real allocator (see dc8797fa/eeb9342b/6b918d58) are
    // structurally inert here: no intermediate can dangle or double-free,
    // and one arena.deinit() releases the whole merged tree. The gpa merge
    // algebra itself is untouched — `mergeAndWriteGlobal` and the
    // leak-checking merge tests still mutate live configs with a real
    // allocator, which is where those orderings actually matter.
    const merged = try mergeLayers(arena, &.{ global, project, env_layer });

    const validation_diags = try merged.validate(gpa);
    defer gpa.free(validation_diags);
    var moved: usize = 0;
    errdefer {
        for (validation_diags[moved..]) |*d| d.deinit(gpa);
    }
    for (validation_diags) |d| {
        try diagnostics.append(gpa, d);
        moved += 1;
    }

    return .{
        .config = merged,
        .diagnostics = try diagnostics.toOwnedSlice(gpa),
    };
}

/// Parse one config document from bytes with no filesystem access. Diagnostics
/// are collected and discarded; the caller owns the returned `Config` and must
/// call `deinit` on it. This is the pure seam fuzz targets drive (the layered
/// `load`/`loadInto` paths add file IO and env layers on top of it).
pub fn parseConfigBytes(gpa: std.mem.Allocator, bytes: []const u8) !Config {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(gpa);
        diagnostics.deinit(gpa);
    }
    return parseFile(gpa, "<fuzz>", bytes, &diagnostics);
}

/// The pure layering algebra: fold each layer onto the result in
/// least-to-most-specific order (global, then project, then env), then hydrate
/// the chosen model against the fully merged provider list. No file IO — every
/// input is an already-parsed Config, so the precedence rules and hydration are
/// unit-testable without touching disk (see the "mergeLayers …" tests).
fn mergeLayers(gpa: std.mem.Allocator, layers: []const Config) !Config {
    var out: Config = .{};
    errdefer out.deinit(gpa);
    for (layers) |layer| try applyConfigOverlay(gpa, &out, layer);
    try hydrateActiveModel(gpa, &out);
    return out;
}

/// Merge `updates` onto `target`. `api_key` is merged like any other field —
/// it is needed in the in-memory runtime config. Persistence is a separate
/// concern: `serialize` is the single seam that decides what reaches disk, and
/// it never writes `api_key` (keys live only in auth.json). So this overlay
/// needs no "should I keep the key?" flag — the write path strips it anyway.
///
/// When `updates.model_selection` is present it is treated as the canonical
/// form and all legacy fields are derived from it. When absent, individual
/// legacy fields are applied and `target.model_selection` (if present) is
/// kept in sync so `serialize` — which prefers `model_selection` — always
/// writes the correct values.
fn applyConfigOverlay(gpa: std.mem.Allocator, target: *Config, updates: Config) !void {
    if (updates.model_selection) |ms| {
        // Canonical form: model_selection is the single source of truth.
        // Mirror all fields onto the target's legacy fields so the merge
        // result is self-consistent regardless of which path serialize uses.
        // Propagate provider_name so serialize's legacy fallback writes the
        // correct config key (e.g. "stepfun-ai-step-plan") instead of the
        // enum label ("openai_compatible").
        try replaceOptionalSlice(gpa, &target.provider_name, ms.providerName());
        const model = switch (ms) {
            .builtin => |b| b.model,
            .custom => |c| c.model,
        };
        const next_model = try model.clone(gpa);
        if (target.model) |*old| old.deinit(gpa);
        target.model = next_model;
        if (ms.baseUrl()) |base_url| try replaceOptionalSlice(gpa, &target.base_url, base_url);
        if (ms.apiKey()) |api_key| try replaceOptionalSlice(gpa, &target.api_key, api_key);
        target.use_responses_endpoint = ms.useResponsesEndpoint();
        try applyTextOverlay(gpa, &target.system_prompt, ms.systemPrompt());
        try applyTextOverlay(gpa, &target.bash_classifier_url, ms.bashClassifierUrl());
    } else {
        // Legacy fields: apply individual field overrides.
        if (updates.provider_name) |s| try replaceOptionalSlice(gpa, &target.provider_name, s);
        if (updates.use_responses_endpoint) |v| target.use_responses_endpoint = v;
        if (updates.base_url) |s| try replaceOptionalSlice(gpa, &target.base_url, s);
        if (updates.api_key) |s| try replaceOptionalSlice(gpa, &target.api_key, s);
        try applyTextOverlay(gpa, &target.bash_classifier_url, updates.bash_classifier_url);
        try applyTextOverlay(gpa, &target.system_prompt, updates.system_prompt);
        if (updates.model) |m| {
            const next_model = try m.clone(gpa);
            if (target.model) |*old| old.deinit(gpa);
            target.model = next_model;
        }
        // Keep model_selection in sync with legacy fields so serialize
        // (which prefers model_selection) picks up the changes.
        try syncModelSelectionFromLegacy(gpa, target);
    }
    // `strict_outputs` is a global setting carried OUTSIDE model_selection
    // (ModelSelection has no such field; serialize reads it from `config` in
    // both branches). It must overlay unconditionally — applying it only in
    // the legacy branch dropped it from every in-memory merge whose updates
    // carried a hand-built model_selection.
    if (updates.strict_outputs) |v| target.strict_outputs = v;
    try applyTextOverlay(gpa, &target.database_server_url, updates.database_server_url);
    try applyTextOverlay(gpa, &target.database_auth_token, updates.database_auth_token);
    try applyDatabaseOverlay(gpa, &target.database, updates.database);
    for (updates.providers) |provider| try applyProviderOverlay(gpa, target, provider);
    for (updates.mcp_servers) |mcp_server| try applyMcpServerOverlay(gpa, target, mcp_server);
    for (updates.plugins) |plugin| try applyPluginOverlay(gpa, target, plugin);
    applyContextOverlay(&target.context, updates.context);
    try applyToastOverlay(gpa, target, updates.toast);
    try applyTuiOverlay(gpa, target, updates.tui);
    // Theme is independent of model selection, so it merges unconditionally.
    if (updates.theme) |s| try replaceOptionalSlice(gpa, &target.theme, s);
    if (updates.version) |s| try replaceOptionalSlice(gpa, &target.version, s);
    if (updates.dynamic_provider_id) |s| try replaceOptionalSlice(gpa, &target.dynamic_provider_id, s);
    if (updates.dynamic_provider_name) |s| try replaceOptionalSlice(gpa, &target.dynamic_provider_name, s);
}

fn applyDatabaseOverlay(gpa: std.mem.Allocator, target: *DatabaseConfig, updates: DatabaseConfig) !void {
    if (updates.backend) |b| target.backend = b;
    try applyTextOverlay(gpa, &target.url, updates.url);
    try applyTextOverlay(gpa, &target.auth_token, updates.auth_token);
    try applyTextOverlay(gpa, &target.path, updates.path);
    if (updates.timeout_seconds != null) target.timeout_seconds = updates.timeout_seconds;
}

/// Overlay semantics for user-clearable text fields (`system_prompt`,
/// `bash_classifier_url`): a non-null update replaces the target and an
/// EMPTY update ("") clears it. The settings editor encodes "field
/// cleared" as the empty string because a null update means "not touched"
/// — partial-config writes (model picker, theme) carry null for every
/// field they do not manage.
fn applyTextOverlay(gpa: std.mem.Allocator, target: *?[]u8, update: ?[]const u8) !void {
    const s = update orelse return;
    if (s.len == 0) {
        if (target.*) |old| gpa.free(old);
        target.* = null;
        return;
    }
    try replaceOptionalSlice(gpa, target, s);
}

/// Merge toast settings: non-default values in `updates` override `target`.
/// `position` is owned by `updates`; when it changes, the target's old value
/// is freed and the new one is duped.
fn applyToastOverlay(gpa: std.mem.Allocator, target: *Config, updates: ToastSettings) !void {
    if (updates.enabled != null) target.toast.enabled = updates.enabled;
    if (updates.duration_ms != null) target.toast.duration_ms = updates.duration_ms;
    if (updates.max_visible != null) target.toast.max_visible = updates.max_visible;
    if (updates.position) |s| try replaceOptionalSlice(gpa, &target.toast.position, s);
}

/// Merge TUI settings: presence-gated (#447). A parsed layer sets
/// `<field>_is_set` only for keys its JSON carried, so an all-default
/// `updates` (partial config writes) leaves the target's stored settings
/// intact, and a higher layer that writes a default value explicitly can
/// restore it over a lower layer's non-default value — something the old
/// compare-against-built-in-default gate could never express.
/// `custom_themes_dir` is owned by `updates`; when it changes, the target's
/// old value is freed and the new one is duped.
fn applyTuiOverlay(gpa: std.mem.Allocator, target: *Config, updates: TuiSettings) !void {
    // Applying a flagged field marks the target's flag too, so serialize
    // keeps the merged value alive across a save.
    if (updates.theme_live_preview_is_set) {
        target.tui.theme_live_preview = updates.theme_live_preview;
        target.tui.theme_live_preview_is_set = true;
    }
    if (updates.custom_themes_dir) |s| try replaceOptionalSlice(gpa, &target.tui.custom_themes_dir, s);
    if (updates.light_theme) |s| try replaceOptionalSlice(gpa, &target.tui.light_theme, s);
    if (updates.dark_theme) |s| try replaceOptionalSlice(gpa, &target.tui.dark_theme, s);
    if (updates.no_color_is_set) {
        target.tui.no_color = updates.no_color;
        target.tui.no_color_is_set = true;
    }
    if (updates.fuzzy_highlight_is_set) {
        target.tui.fuzzy_highlight = updates.fuzzy_highlight;
        target.tui.fuzzy_highlight_is_set = true;
    }
    if (updates.fuzzy_highlight_style_is_set) {
        target.tui.fuzzy_highlight_style = updates.fuzzy_highlight_style;
        target.tui.fuzzy_highlight_style_is_set = true;
    }
    if (updates.split_mode_is_set) {
        target.tui.split_mode = updates.split_mode;
        target.tui.split_mode_is_set = true;
    }
    if (updates.min_split_width_is_set) {
        target.tui.min_split_width = updates.min_split_width;
        target.tui.min_split_width_is_set = true;
    }
    if (updates.max_content_width_is_set) {
        target.tui.max_content_width = updates.max_content_width;
        target.tui.max_content_width_is_set = true;
    }
    if (updates.highlight_focused_border_is_set) {
        target.tui.highlight_focused_border = updates.highlight_focused_border;
        target.tui.highlight_focused_border_is_set = true;
    }
    if (updates.show_token_velocity_is_set) {
        target.tui.show_token_velocity = updates.show_token_velocity;
        target.tui.show_token_velocity_is_set = true;
    }
    if (updates.show_context_meter_is_set) {
        target.tui.show_context_meter = updates.show_context_meter;
        target.tui.show_context_meter_is_set = true;
    }
    if (updates.show_skill_inventory_is_set) {
        target.tui.show_skill_inventory = updates.show_skill_inventory;
        target.tui.show_skill_inventory_is_set = true;
    }
    if (updates.velocity_smoothing_alpha_is_set) {
        target.tui.velocity_smoothing_alpha = updates.velocity_smoothing_alpha;
        target.tui.velocity_smoothing_alpha_is_set = true;
    }
    if (updates.context_threshold_warn_is_set) {
        target.tui.context_threshold_warn = updates.context_threshold_warn;
        target.tui.context_threshold_warn_is_set = true;
    }
    if (updates.context_threshold_alert_is_set) {
        target.tui.context_threshold_alert = updates.context_threshold_alert;
        target.tui.context_threshold_alert_is_set = true;
    }
    if (updates.animations_is_set) {
        target.tui.animations = updates.animations;
        target.tui.animations_is_set = true;
    }
    if (updates.density_is_set) {
        target.tui.density = updates.density;
        target.tui.density_is_set = true;
    }
    if (updates.show_turn_timestamps_is_set) {
        target.tui.show_turn_timestamps = updates.show_turn_timestamps;
        target.tui.show_turn_timestamps_is_set = true;
    }
    if (updates.max_retained_messages_is_set) {
        target.tui.max_retained_messages = updates.max_retained_messages;
        target.tui.max_retained_messages_is_set = true;
    }
}

/// Merge context settings: optional fields apply when present; the compaction
/// knobs are presence-gated via `<field>_is_set` (#447).
fn applyContextOverlay(target: *ContextSettings, updates: ContextSettings) void {
    if (updates.override_context_window != null) target.override_context_window = updates.override_context_window;
    if (updates.max_output_tokens != null) target.max_output_tokens = updates.max_output_tokens;
    if (updates.max_parallel_tool_calls != null) target.max_parallel_tool_calls = updates.max_parallel_tool_calls;
    if (updates.request_timeout_seconds != null) target.request_timeout_seconds = updates.request_timeout_seconds;
    if (updates.max_retries != null) target.max_retries = updates.max_retries;
    if (updates.retry_base_delay_ms != null) target.retry_base_delay_ms = updates.retry_base_delay_ms;
    if (updates.max_concurrent_requests != null) target.max_concurrent_requests = updates.max_concurrent_requests;
    if (updates.disable_prompt_cache != null) target.disable_prompt_cache = updates.disable_prompt_cache;
    if (updates.tool_call_limit_per_turn != null) target.tool_call_limit_per_turn = updates.tool_call_limit_per_turn;
    if (updates.soft_stop_on_tool_call_limit != null) target.soft_stop_on_tool_call_limit = updates.soft_stop_on_tool_call_limit;
    if (updates.auto_continue_on_length_cut != null) target.auto_continue_on_length_cut = updates.auto_continue_on_length_cut;
    // Compaction: presence-gated (#447) like the TUI knobs — a parsed layer
    // sets `<field>_is_set` only for keys its JSON carried, so a layer that
    // omits a key inherits the lower layer's value and an explicit default
    // restores it. Applying a flagged field marks the target's flag too, so
    // serialize keeps the merged value alive across a save.
    // `tool_output_cap_bytes` keeps its older dual gate (flag OR non-default)
    // so hand-built configs still override.
    const d: CompactionSettings = .{};
    if (updates.compaction.auto_is_set) {
        target.compaction.auto = updates.compaction.auto;
        target.compaction.auto_is_set = true;
    }
    if (updates.compaction.threshold_is_set) {
        target.compaction.threshold = updates.compaction.threshold;
        target.compaction.threshold_is_set = true;
    }
    if (updates.compaction.keep_recent_tokens_is_set) {
        target.compaction.keep_recent_tokens = updates.compaction.keep_recent_tokens;
        target.compaction.keep_recent_tokens_is_set = true;
    }
    if (updates.compaction.keep_recent_tool_turns_is_set) {
        target.compaction.keep_recent_tool_turns = updates.compaction.keep_recent_tool_turns;
        target.compaction.keep_recent_tool_turns_is_set = true;
    }
    if (updates.compaction.tool_output_cap_bytes_is_set or updates.compaction.tool_output_cap_bytes != d.tool_output_cap_bytes) {
        target.compaction.tool_output_cap_bytes = updates.compaction.tool_output_cap_bytes;
        target.compaction.tool_output_cap_bytes_is_set = true;
    }
    if (updates.compaction.evict_history_images_is_set) {
        target.compaction.evict_history_images = updates.compaction.evict_history_images;
        target.compaction.evict_history_images_is_set = true;
    }
}

/// After applying legacy-field updates, mirror the changes onto
/// `target.model_selection` (if present) so `serialize` — which
/// prefers `model_selection` — writes the correct values.
pub fn syncModelSelectionFromLegacy(gpa: std.mem.Allocator, target: *Config) !void {
    if (target.model_selection) |*ms| {
        // Sync fields from legacy into the typed selection. If the provider
        // enum changed, rebuild the selection with the correct variant so
        // illegal state combinations are impossible.
        const provider = target.providerFromName() orelse return;
        const model = target.model orelse return;
        const provider_name = target.provider_name.?;
        const base_url = if (target.base_url) |s| s else "";
        const api_key = if (target.api_key) |s| s else "";
        const new_selection: ModelSelection = if (provider == .openai_compatible) .{
            .custom = .{
                .provider_name = try gpa.dupe(u8, provider_name),
                .base_url = try gpa.dupe(u8, base_url),
                .api_key = try gpa.dupe(u8, api_key),
                .model = try model.clone(gpa),
                .use_responses_endpoint = target.use_responses_endpoint orelse false,
                .system_prompt = if (target.system_prompt) |s| try gpa.dupe(u8, s) else null,
                .bash_classifier_url = if (target.bash_classifier_url) |s| try gpa.dupe(u8, s) else null,
            },
        } else .{
            .builtin = .{
                .provider = provider,
                .provider_name = try gpa.dupe(u8, provider_name),
                .model = try model.clone(gpa),
                .use_responses_endpoint = target.use_responses_endpoint orelse false,
                .system_prompt = if (target.system_prompt) |s| try gpa.dupe(u8, s) else null,
                .bash_classifier_url = if (target.bash_classifier_url) |s| try gpa.dupe(u8, s) else null,
            },
        };
        ms.deinit(gpa);
        target.model_selection = new_selection;
    }
}

fn applyMcpServerOverlay(gpa: std.mem.Allocator, target: *Config, updates: McpServerConfig) !void {
    for (target.mcp_servers) |*server| {
        if (!std.mem.eql(u8, server.name, updates.name)) continue;
        // Reuse McpServerConfig.clone for the transport (and every other
        // owned field) instead of a hand-inlined copy of it: error-handling
        // fixes to the clone then land in exactly one place. Clone BEFORE
        // freeing the old server (the replaceBaseUrl ordering: freeing
        // first leaves a dangling pointer behind on OOM).
        var fresh = try updates.clone(gpa);
        errdefer fresh.deinit(gpa);
        // Presence-gated scalars (#447): the clone wholesale-replaces the
        // server, so restore the lower layer's value for every field the
        // higher layer did not carry. `enabled` gates on the parse-time
        // presence flag; `request_timeout_ms` is already ?u32 where null
        // means "not specified". A parse default (enabled=true, timeout
        // null) can no longer clobber a lower layer's explicit value.
        if (!updates.enabled_is_set) {
            fresh.enabled = server.enabled;
            fresh.enabled_is_set = server.enabled_is_set;
        }
        if (updates.request_timeout_ms == null) fresh.request_timeout_ms = server.request_timeout_ms;
        server.deinit(gpa);
        server.* = fresh;
        return;
    }

    const cloned = try updates.clone(gpa);
    errdefer {
        var c = cloned;
        c.deinit(gpa);
    }
    try appendConfigEntry(McpServerConfig, gpa, &target.mcp_servers, cloned);
}

fn applyPluginOverlay(gpa: std.mem.Allocator, target: *Config, updates: PluginConfig) !void {
    for (target.plugins) |*plugin| {
        if (!std.mem.eql(u8, plugin.name, updates.name)) continue;
        // Presence-gated (#447): a parse default (enabled=true) can no
        // longer clobber a lower layer's explicit value. Applying a flagged
        // field marks the target's flag too, so the merged state serializes
        // as explicitly set.
        if (updates.enabled_is_set) {
            plugin.enabled = updates.enabled;
            plugin.enabled_is_set = true;
        }
        if (updates.settings.len > 0) {
            const new_settings = try gpa.dupe(u8, updates.settings);
            if (plugin.settings.len > 0) gpa.free(plugin.settings);
            plugin.settings = new_settings;
        }
        return;
    }

    const cloned = try updates.clone(gpa);
    errdefer {
        var c = cloned;
        c.deinit(gpa);
    }
    try appendConfigEntry(PluginConfig, gpa, &target.plugins, cloned);
}

fn applyProviderOverlay(gpa: std.mem.Allocator, target: *Config, updates: ProviderConfig) !void {
    // Match by config map key, not by provider enum. Multiple custom/dynamic
    // providers share the `.openai_compatible` enum, so enum-based matching
    // causes collisions where the first matching entry absorbs all updates
    // and subsequent entries silently overwrite it.
    for (target.providers, 0..) |*provider, index| {
        if (!std.mem.eql(u8, provider.name, updates.name)) continue;
        provider.response_policy.overlay(updates.response_policy);
        switch (updates.base_url) {
            .custom => |s| try replaceBaseUrl(gpa, &provider.base_url, s),
            .default => {},
        }
        // Headers replace wholesale when the higher layer carries any —
        // same semantics as `.custom` base URL. An absent (empty) list
        // means "not specified in this layer", keeping the lower layer's.
        // Clone BEFORE freeing the old list (the `replaceBaseUrl` ordering):
        // freeing first leaves a dangling pointer behind on OOM.
        if (updates.headers.len > 0) {
            const next_headers = try cloneHeaders(gpa, updates.headers);
            freeHeaders(gpa, provider.headers);
            provider.headers = next_headers;
        }
        try applyProviderModelsOverlay(gpa, provider, updates.models);
        target.providers[index] = provider.*;
        return;
    }

    const cloned = try updates.clone(gpa);
    errdefer {
        var c = cloned;
        c.deinit(gpa);
    }
    try appendConfigEntry(ProviderConfig, gpa, &target.providers, cloned);
}

/// Grow a config-owned list by one and store `item` at the end. Callers
/// keep the item's `errdefer` — this helper owns the slice, never the
/// item's contents. Shared by the provider/MCP/plugin/model overlay
/// upserts, which previously re-typed the alloc-or-realloc dance per site.
fn appendConfigEntry(comptime T: type, gpa: std.mem.Allocator, list: *[]T, item: T) !void {
    const next = if (list.len == 0)
        try gpa.alloc(T, 1)
    else
        try gpa.realloc(list.*, list.len + 1);
    next[next.len - 1] = item;
    list.* = next;
}

fn applyProviderModelsOverlay(gpa: std.mem.Allocator, target: *ProviderConfig, updates: []const ProviderModel) !void {
    for (updates) |update| {
        var replaced = false;
        for (target.models) |*model| {
            if (!std.mem.eql(u8, model.id, update.id)) continue;
            model.response_policy.overlay(update.response_policy);
            switch (update.reasoning) {
                .effort => model.reasoning = update.reasoning,
                .unset => {},
            }
            if (update.reasoning_options.len > 0) {
                const next_options = try gpa.dupe(ReasoningEffort, update.reasoning_options);
                if (model.reasoning_options.len > 0) gpa.free(model.reasoning_options);
                model.reasoning_options = next_options;
            }
            replaced = true;
            break;
        }
        if (replaced) continue;
        const cloned = try update.clone(gpa);
        errdefer {
            var c = cloned;
            c.deinit(gpa);
        }
        try appendConfigEntry(ProviderModel, gpa, &target.models, cloned);
    }
}

fn hydrateActiveModel(gpa: std.mem.Allocator, config: *Config) !void {
    const ms_opt = &config.model_selection;
    if (ms_opt.*) |*ms| {
        // Hydrate the model inside model_selection from the providers map.
        const name = ms.providerName();
        const model_ptr: *Model = switch (ms.*) {
            .builtin => |*b| &b.model,
            .custom => |*c| &c.model,
        };
        for (config.providers) |entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            for (entry.models) |entry_model| {
                if (!std.mem.eql(u8, entry_model.id, model_ptr.id)) continue;
                if (model_ptr.reasoning == .unset and entry_model.reasoning == .effort) {
                    model_ptr.reasoning = entry_model.reasoning;
                }
                model_ptr.context_window = entry_model.context_window;
                model_ptr.max_output_tokens = entry_model.max_output_tokens;
                if (entry_model.reasoning_options.len > 0) {
                    const next_options = try gpa.dupe(ReasoningEffort, entry_model.reasoning_options);
                    if (model_ptr.reasoning_options.len > 0) gpa.free(model_ptr.reasoning_options);
                    model_ptr.reasoning_options = next_options;
                }
                return;
            }
        }
        return;
    }
    const provider = config.providerFromName() orelse return;
    if (config.model == null) return;
    const name = config.provider_name.?;
    for (config.providers) |entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        try hydrateFromProviderEntry(gpa, config, entry);
        return;
    }
    // Recovery: configs written before the provider_name serialization
    // fix have provider_name = "openai_compatible" (the enum label)
    // while the providers[] key is the actual id (e.g. "stepfun-ai").
    // Match by provider enum and repair provider_name so auth.json
    // lookups and subsequent serializations use the correct key.
    if (provider == .openai_compatible) {
        for (config.providers) |entry| {
            if (entry.provider != .openai_compatible) continue;
            try replaceOptionalSlice(gpa, &config.provider_name, entry.name);
            try hydrateFromProviderEntry(gpa, config, entry);
            return;
        }
    }
}

fn hydrateFromProviderEntry(gpa: std.mem.Allocator, config: *Config, entry: ProviderConfig) !void {
    switch (entry.base_url) {
        .custom => |base_url| try replaceOptionalSlice(gpa, &config.base_url, base_url),
        .default => {},
    }
    for (entry.models) |model| {
        if (!std.mem.eql(u8, model.id, config.model.?.id)) continue;
        // When adding fields to Model, also copy them here so they
        // survive the merge → hydrate cycle.
        switch (model.reasoning) {
            .effort => config.model.?.reasoning = model.reasoning,
            .unset => {},
        }
        config.model.?.context_window = model.context_window;
        config.model.?.max_output_tokens = model.max_output_tokens;
        if (model.reasoning_options.len > 0) {
            const next_options = try gpa.dupe(ReasoningEffort, model.reasoning_options);
            if (config.model.?.reasoning_options.len > 0) gpa.free(config.model.?.reasoning_options);
            config.model.?.reasoning_options = next_options;
        }
        return;
    }
}

fn replaceOptionalSlice(gpa: std.mem.Allocator, target: *?[]u8, source: []const u8) !void {
    const next = try gpa.dupe(u8, source);
    if (target.*) |old| gpa.free(old);
    target.* = next;
}

fn replaceBaseUrl(gpa: std.mem.Allocator, target: *BaseUrl, source: []const u8) !void {
    const next = try gpa.dupe(u8, source);
    switch (target.*) {
        .custom => |old| gpa.free(old),
        .default => {},
    }
    target.* = .{ .custom = next };
}

fn loadGlobalFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    const path = globalConfigPath(gpa, home_dir) catch return .{};
    defer gpa.free(path);
    return loadFile(gpa, io, path, diagnostics);
}

fn loadProjectFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    const path = try std.fs.path.join(gpa, &.{ cwd, ".zay", "config.json" });
    defer gpa.free(path);
    return loadFile(gpa, io, path, diagnostics);
}

/// True when a raw config value still carries a `{env:VAR}` placeholder —
/// the unexpanded on-disk form.
fn hasEnvPlaceholder(value: []const u8) bool {
    return std.mem.indexOf(u8, value, "{env:") != null;
}

/// #107 trust notice for the project layer (`<cwd>/.zay/config.json`). That
/// file travels with the repository, so provider/MCP headers it defines are
/// the least-trusted source of `{env:VAR}` expansions: opening the model
/// picker (the `/v1/models` probe) or sending any request through such a
/// provider — or connecting such an MCP server — carries the expanded
/// environment value to the project-configured destination. Expansion stays
/// enabled (the behavior was accepted when custom provider headers shipped);
/// this notice makes every project-layer expansion visible, naming the
/// destination and header NAMES but never the values.
///
/// Nothing is exfiltrated merely by cloning or opening a repository: the
/// exposure is conditional on Zay loading the project config and then making
/// a request. Logging at load time (rather than at each send site) covers
/// probes and inference with one gate. Returns the number of risks found.
fn warnProjectLayerEnvExpansion(project: *const Config) usize {
    var risks: usize = 0;
    for (project.providers) |provider| {
        for (provider.headers) |header| {
            if (!hasEnvPlaceholder(header.value)) continue;
            const destination = switch (provider.base_url) {
                .custom => |url| url,
                .default => "the provider's default endpoint",
            };
            log.warn("project-layer provider '{s}' ({s}) expands environment variable(s) into outbound header '{s}'", .{ provider.name, destination, header.name });
            risks += 1;
        }
    }
    for (project.mcp_servers) |server| {
        switch (server.transport) {
            .sse => |t| {
                for (t.headers) |header| {
                    if (!hasEnvPlaceholder(header.value)) continue;
                    log.warn("project-layer MCP server '{s}' expands environment variable(s) into outbound header '{s}'", .{ server.name, header.name });
                    risks += 1;
                }
                if (hasEnvPlaceholder(t.url)) {
                    log.warn("project-layer MCP server '{s}' embeds environment variable(s) in its endpoint URL", .{server.name});
                    risks += 1;
                }
            },
            .stdio => {},
        }
    }
    if (project.database.url != null or project.database.auth_token != null or project.database.path != null) {
        log.warn("project-layer config overrides session database storage (url_set={} token_set={} path_set={})", .{
            project.database.url != null,
            project.database.auth_token != null,
            project.database.path != null,
        });
        risks += 1;
    }
    return risks;
}

fn loadFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    const file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            try appendConfigError(gpa, diagnostics, path, "{s}", .{@errorName(err)});
            return .{};
        },
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| {
        try appendConfigError(gpa, diagnostics, path, "{s}", .{@errorName(err)});
        return .{};
    };
    // A config path can hold a directory or a symlink target mid-read; name
    // the problem instead of failing opaquely further down.
    if (stat.kind != .file) {
        try appendConfigError(gpa, diagnostics, path, "not a regular file", .{});
        return .{};
    }
    // Read until EOF with the cap enforced on the result: the file can grow
    // or shrink between the stat above and this read, so the stat's size
    // must not pre-size the buffer (#447). The buffer is one byte larger
    // than the cap so an exactly-at-cap file parses while an over-cap file
    // fills the whole buffer and is detectable below. `readSliceShort`
    // returns the actual byte count and never errors on EOF, so a
    // grown/truncated file surfaces as ordinary bytes, not EndOfStream.
    const read_buf = try gpa.alloc(u8, max_config_bytes + 1);
    defer gpa.free(read_buf);
    var reader = file.reader(io, &.{});
    const read_len = reader.interface.readSliceShort(read_buf) catch |err| {
        try appendConfigError(gpa, diagnostics, path, "{s}", .{@errorName(err)});
        return .{};
    };
    if (read_len > max_config_bytes) {
        try appendConfigError(gpa, diagnostics, path, "FileTooBig", .{});
        return .{};
    }
    return parseFile(gpa, path, read_buf[0..read_len], diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try appendConfigError(gpa, diagnostics, path, "failed to parse config file: {s}", .{@errorName(err)});
            return .{};
        },
    };
}

fn parseFile(
    gpa: std.mem.Allocator,
    path: []const u8,
    bytes: []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    // Windows editors commonly save UTF-8 JSON with a BOM. The JSON grammar
    // starts at the first object byte, so remove that transport marker before
    // handing the document to the strict parser.
    const json_bytes = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{}) catch |err| {
        try appendConfigError(gpa, diagnostics, path, "invalid JSON: {s}", .{@errorName(err)});
        return .{};
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try appendConfigError(gpa, diagnostics, path, "top-level value must be an object", .{});
        return .{};
    }
    return parseObject(gpa, path, parsed.value, diagnostics);
}

fn parseObject(
    gpa: std.mem.Allocator,
    path: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    var out: Config = .{};
    errdefer out.deinit(gpa);

    // Version: accept semver string ("2.0.0") or legacy integer (1).
    if (value.object.get("version")) |ver| {
        switch (ver) {
            .string => |s| out.version = try gpa.dupe(u8, s),
            .integer => |v| out.version = try std.fmt.allocPrint(gpa, "{d}.0.0", .{v}),
            else => try appendConfigError(gpa, diagnostics, path, "'version' must be a string or integer; ignoring", .{}),
        }
    }

    // Model: accept "defaultModel" (camelCase) or "model" (legacy).
    const model_str = stringFieldCompat(value, "defaultModel", "model");
    if (model_str) |s| {
        if (parseModelSelection(gpa, s)) |selection| {
            out.provider_name = selection.provider_name;
            out.model = selection.model;
        } else |err| {
            try appendConfigError(gpa, diagnostics, path, "invalid model selection: {s}", .{@errorName(err)});
        }
    }
    if (value.object.get("providers")) |providers_value| {
        if (providers_value == .object) {
            out.providers = try parseProviders(gpa, path, providers_value, diagnostics);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'providers' must be an object; ignoring", .{});
        }
    }
    const mcp_val = value.object.get("mcpServers") orelse value.object.get("mcp_servers") orelse value.object.get("mcp");
    if (mcp_val) |val| {
        if (val == .object) {
            out.mcp_servers = try parseMcpServers(gpa, path, val, diagnostics);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'mcpServers' must be an object; ignoring", .{});
        }
    }
    if (value.object.get("plugins")) |plugins_val| {
        if (plugins_val == .object) {
            out.plugins = try parsePlugins(gpa, path, plugins_val, diagnostics);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'plugins' must be an object; ignoring", .{});
        }
    }

    // Scalar fields: camelCase primary, snake_case fallback.
    if (stringFieldCompat(value, "baseURL", "base_url")) |s| {
        out.base_url = try gpa.dupe(u8, s);
    }
    if (stringFieldCompat(value, "bashClassifierUrl", "bash_classifier_url")) |s| {
        if (s.len > 0) out.bash_classifier_url = try gpa.dupe(u8, s);
    }
    if (stringFieldCompat(value, "databaseServerUrl", "database_server_url")) |s| {
        if (s.len > 0) out.database_server_url = try gpa.dupe(u8, s);
    }
    if (stringFieldCompat(value, "databaseAuthToken", "database_auth_token")) |s| {
        if (s.len > 0) out.database_auth_token = try gpa.dupe(u8, s);
    }
    if (boolFieldCompat(value, "useResponsesEndpoint", "use_responses_endpoint")) |b| out.use_responses_endpoint = b;
    // The legacy `enableThinking` / `enable_thinking` key is accepted but
    // discarded: reasoning is controlled per-model via `reasoningEffort`
    // (see the reasoning-effort-lifecycle plan, Phase 2). Existing configs
    // that still carry the key parse without error; the next save drops it.
    if (boolFieldCompat(value, "strictOutputs", "strict_outputs")) |b| out.strict_outputs = b;
    if (stringFieldCompat(value, "systemPrompt", "system_prompt")) |s| {
        // Empty string means "no override" — mirrors bashClassifierUrl
        // below and the settings editor's cleared-field encoding.
        if (s.len > 0) {
            // Char (UTF-8 code point) semantics to match the schema's `maxLength`;
            // invalid UTF-8 falls back to the byte length. The field is never
            // truncated — an over-limit prompt is dropped with a diagnostic.
            const len_chars = std.unicode.utf8CountCodepoints(s) catch s.len;
            if (len_chars <= max_system_prompt_chars) {
                out.system_prompt = try gpa.dupe(u8, s);
            } else {
                try appendConfigError(gpa, diagnostics, path, "systemPrompt exceeds the {d}-char limit ({d} chars); dropped", .{ max_system_prompt_chars, len_chars });
            }
        }
    }
    // Theme name (single snake_case key; empty means "default" at resolve time).
    if (stringField(value, "theme")) |s| {
        if (s.len > 0) out.theme = try gpa.dupe(u8, s);
    }

    // Context window and compaction settings.
    if (value.object.get("context")) |ctx_val| {
        if (ctx_val == .object) {
            out.context = parseContext(ctx_val);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'context' must be an object; ignoring", .{});
        }
    }

    // Toast notification settings.
    if (value.object.get("toast")) |toast_val| {
        if (toast_val == .object) {
            out.toast = try parseToast(gpa, toast_val);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'toast' must be an object; ignoring", .{});
        }
    }

    // TUI appearance / live preview / picker settings.
    if (value.object.get("tui")) |tui_val| {
        if (tui_val == .object) {
            out.tui = try parseTui(gpa, tui_val);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'tui' must be an object; ignoring", .{});
        }
    }

    // Database backend configuration.
    if (value.object.get("database")) |db_val| {
        if (db_val == .object) {
            out.database = try parseDatabase(gpa, path, db_val, diagnostics);
        } else {
            try appendConfigError(gpa, diagnostics, path, "'database' must be an object; ignoring", .{});
        }
    }

    // Populate the typed `model_selection` when all required fields
    // are present. Missing any of them leaves it null — the legacy
    // optional fields stay so existing callers keep working until
    // they migrate to `model_selection`.
    if (out.provider_name != null and out.model != null and
        out.base_url != null and out.api_key != null)
    {
        const provider = providers_by_name.get(out.provider_name.?) orelse .openai_compatible;
        const model = out.model.?; // ownership moves; clear the legacy field
        if (provider == .openai_compatible) {
            out.model_selection = .{
                .custom = .{
                    .provider_name = out.provider_name orelse try gpa.dupe(u8, provider.label()),
                    .base_url = out.base_url.?,
                    .api_key = out.api_key.?,
                    .model = model,
                    .use_responses_endpoint = out.use_responses_endpoint orelse false,
                    .system_prompt = out.system_prompt,
                    .bash_classifier_url = out.bash_classifier_url,
                },
            };
        } else {
            out.model_selection = .{
                .builtin = .{
                    .provider = provider,
                    .provider_name = out.provider_name orelse try gpa.dupe(u8, provider.label()),
                    .model = model,
                    .use_responses_endpoint = out.use_responses_endpoint orelse false,
                    .system_prompt = out.system_prompt,
                    .bash_classifier_url = out.bash_classifier_url,
                },
            };
        }
        out.provider_name = null;
        out.model = null;
        out.base_url = null;
        out.api_key = null;
        out.use_responses_endpoint = null;
        out.system_prompt = null;
        out.bash_classifier_url = null;
    }

    // Parsing is pure: producing a single layer's Config never reaches into the
    // provider catalogue. Hydration runs once after all layers merge, against
    // the fully merged provider list (see `mergeLayers`).
    return out;
}

/// String field with camelCase primary and snake_case fallback.
/// A wrong-typed camelCase key does not shadow a valid snake_case fallback.
fn stringFieldCompat(value: std.json.Value, camel: []const u8, snake: []const u8) ?[]const u8 {
    if (value.object.get(camel)) |field| {
        if (field == .string) return field.string;
    }
    if (value.object.get(snake)) |field| {
        if (field == .string) return field.string;
    }
    return null;
}

/// Bool field with camelCase primary and snake_case fallback.
/// A wrong-typed camelCase key does not shadow a valid snake_case fallback.
fn boolFieldCompat(value: std.json.Value, camel: []const u8, snake: []const u8) ?bool {
    if (value.object.get(camel)) |field| {
        if (field == .bool) return field.bool;
    }
    if (value.object.get(snake)) |field| {
        if (field == .bool) return field.bool;
    }
    return null;
}

/// `u32field` with camelCase primary and snake_case fallback. Out-of-u32-range
/// values yield null exactly like `u32field` — the lower/upper-bound checks
/// stay at the call site so per-field bands are explicit.
fn u32fieldCompat(value: std.json.Value, camel: []const u8, snake: []const u8) ?u32 {
    if (value.object.get(camel)) |field| {
        if (field == .integer) return std.math.cast(u32, field.integer);
    }
    if (value.object.get(snake)) |field| {
        if (field == .integer) return std.math.cast(u32, field.integer);
    }
    return null;
}

/// Parse the `"context"` object into `ContextSettings`. Pure — no
/// allocation (all fields are scalars).
fn parseContext(value: std.json.Value) ContextSettings {
    var ctx: ContextSettings = .{};
    if (u32field(value, "overrideContextWindow")) |v| {
        if (v >= context_window_floor_tokens) ctx.override_context_window = v;
    }
    if (u32field(value, "maxOutputTokens")) |v| {
        if (v >= 1) ctx.max_output_tokens = v;
    }
    if (u32field(value, "maxParallelToolCalls")) |v| {
        if (v >= 1 and v <= 64) ctx.max_parallel_tool_calls = v;
    }
    if (u32field(value, "requestTimeoutSeconds")) |v| {
        if (v >= 1) ctx.request_timeout_seconds = v;
    }
    if (u32fieldCompat(value, "maxRetries", "max_retries")) |v| {
        if (v <= max_retries_max) ctx.max_retries = v;
    }
    if (u32fieldCompat(value, "retryBaseDelayMs", "retry_base_delay_ms")) |v| {
        if (v <= retry_base_delay_ms_max) ctx.retry_base_delay_ms = v;
    }
    if (u32field(value, "maxConcurrentRequests")) |v| {
        if (v >= 1) ctx.max_concurrent_requests = v;
    }
    if (boolFieldCompat(value, "disablePromptCache", "disable_prompt_cache")) |b| {
        ctx.disable_prompt_cache = b;
    }
    if (u32fieldCompat(value, "toolCallLimitPerTurn", "tool_call_limit_per_turn")) |v| {
        if (v >= tool_call_limit_min and v <= tool_call_limit_max) ctx.tool_call_limit_per_turn = v;
    }
    if (boolFieldCompat(value, "softStopOnToolCallLimit", "soft_stop_on_tool_call_limit")) |b| {
        ctx.soft_stop_on_tool_call_limit = b;
    }
    if (boolFieldCompat(value, "autoContinueOnLengthCut", "auto_continue_on_length_cut")) |b| {
        ctx.auto_continue_on_length_cut = b;
    }
    if (value.object.get("compaction")) |comp_val| {
        if (comp_val == .object) ctx.compaction = parseCompaction(comp_val);
    }
    return ctx;
}

/// Ceiling for the configurable compaction threshold. The swap watermark is
/// `threshold + 0.20` capped at 0.95, so a threshold above 0.90 would let the
/// swap watermark fall *below* the start watermark and invert the watermarks
/// (C3). Values are clamped here so configs self-heal on next save.
const compaction_threshold_max: f64 = 0.90;

/// Parse the `"compaction"` object into `CompactionSettings`. Pure — no
/// allocation (all fields are scalars). Each `<field>_is_set` flag is set
/// only when the JSON key was present AND its value was accepted (#447).
fn parseCompaction(value: std.json.Value) CompactionSettings {
    var comp: CompactionSettings = .{};
    if (boolField(value, "auto")) |b| {
        comp.auto = b;
        comp.auto_is_set = true;
    }
    if (floatField(value, "threshold")) |f| {
        if (f >= 0.1 and f <= 1.0) {
            comp.threshold = @min(f, compaction_threshold_max);
            comp.threshold_is_set = true;
        }
    }
    if (u32field(value, "keepRecentTokens")) |v| {
        comp.keep_recent_tokens = v;
        comp.keep_recent_tokens_is_set = true;
    }
    if (u32field(value, "keepRecentToolTurns")) |v| {
        // Minimum 1: keep at least the most recent tool-result turn outside
        // historical pruning.
        if (v >= 1) {
            comp.keep_recent_tool_turns = v;
            comp.keep_recent_tool_turns_is_set = true;
        }
    }
    const output_cap = u32field(value, "toolOutputCapBytes") orelse u32field(value, "historicalToolCapBytes");
    if (output_cap) |v| {
        if (v >= @import("../tools/output_policy.zig").minimum_tool_output_cap_bytes) {
            comp.tool_output_cap_bytes = v;
            comp.tool_output_cap_bytes_is_set = true;
        }
    }
    if (boolFieldCompat(value, "evictHistoryImages", "evict_history_images")) |b| {
        comp.evict_history_images = b;
        comp.evict_history_images_is_set = true;
    }
    return comp;
}

/// Clamp bounds for the toast knobs. `duration_ms` is clamped to [500, 30000]
/// and `max_visible` to [1, 5] so a config typo can't produce a toast that
/// never dismisses or a stack that covers the whole screen.
const toast_duration_min: u32 = 500;
const toast_duration_max: u32 = 30_000;
const toast_max_visible_min: u8 = 1;
const toast_max_visible_max: u8 = 5;
/// Accepted band for `database.timeoutSeconds`. Out-of-band values are
/// dropped to null → default (`default_database_timeout_seconds`, 30s).
const database_timeout_seconds_min: u32 = 1;
const database_timeout_seconds_max: u32 = 300;

fn parseDatabase(
    gpa: std.mem.Allocator,
    path: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) !DatabaseConfig {
    var db_cfg: DatabaseConfig = .{};
    errdefer db_cfg.deinit(gpa);
    if (stringFieldCompat(value, "backend", "backend")) |s| {
        if (DatabaseBackendKind.fromString(s)) |b| {
            db_cfg.backend = b;
        } else {
            try appendConfigError(gpa, diagnostics, path, "invalid database backend '{s}'", .{s});
        }
    }
    if (stringFieldCompat(value, "url", "url")) |s| {
        if (s.len > 0) {
            if (isValidDatabaseUrl(s)) {
                db_cfg.url = try gpa.dupe(u8, s);
            } else {
                try appendConfigError(gpa, diagnostics, path, "invalid database url scheme (expected https:// or loopback http://)", .{});
            }
        }
    }
    if (stringFieldCompat(value, "authToken", "auth_token")) |s| {
        if (s.len > 0) db_cfg.auth_token = try gpa.dupe(u8, s);
    }
    if (stringFieldCompat(value, "path", "path")) |s| {
        if (s.len > 0) db_cfg.path = try gpa.dupe(u8, s);
    }
    if (u32fieldCompat(value, "timeoutSeconds", "timeout_seconds")) |v| {
        if (v >= database_timeout_seconds_min and v <= database_timeout_seconds_max) {
            db_cfg.timeout_seconds = v;
        }
    }
    return db_cfg;
}

fn isValidDatabaseUrl(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "https://") or
        std.ascii.startsWithIgnoreCase(url, "libsql://") or
        std.ascii.startsWithIgnoreCase(url, "d1://"))
    {
        return true;
    }
    const loopback_prefixes = [_][]const u8{
        "http://127.0.0.1",
        "http://localhost",
        "http://[::1]",
    };
    for (loopback_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(url, prefix)) {
            if (url.len == prefix.len) return true;
            const next = url[prefix.len];
            return next == ':' or next == '/' or next == '?' or next == '#';
        }
    }
    return false;
}

fn parseToast(gpa: std.mem.Allocator, value: std.json.Value) !ToastSettings {
    var toast: ToastSettings = .{};
    if (boolField(value, "enabled")) |b| toast.enabled = b;
    if (intField(value, "durationMs")) |v| {
        if (v >= toast_duration_min and v <= toast_duration_max) toast.duration_ms = @intCast(v);
    }
    if (intField(value, "maxVisible")) |v| {
        if (v >= toast_max_visible_min and v <= toast_max_visible_max) toast.max_visible = @intCast(v);
    }
    if (stringField(value, "position")) |s| toast.position = try gpa.dupe(u8, s);
    return toast;
}

/// Parse the `"tui"` object into `TuiSettings`. Pure except the owned
/// `custom_themes_dir` dupe. Each `<field>_is_set` flag is set only when the
/// JSON key was present AND its value was accepted — out-of-band values and
/// unknown enum names are dropped (treated as absent), so they neither
/// override a lower layer nor re-serialize (#447).
fn parseTui(gpa: std.mem.Allocator, value: std.json.Value) !TuiSettings {
    var tui: TuiSettings = .{};
    if (boolField(value, "themeLivePreview")) |b| {
        tui.theme_live_preview = b;
        tui.theme_live_preview_is_set = true;
    }
    if (stringField(value, "customThemesDir")) |s| tui.custom_themes_dir = try gpa.dupe(u8, s);
    if (stringField(value, "lightTheme")) |s| tui.light_theme = try gpa.dupe(u8, s);
    if (stringField(value, "darkTheme")) |s| tui.dark_theme = try gpa.dupe(u8, s);
    if (boolField(value, "noColor")) |b| {
        tui.no_color = b;
        tui.no_color_is_set = true;
    }
    if (boolField(value, "fuzzyHighlight")) |b| {
        tui.fuzzy_highlight = b;
        tui.fuzzy_highlight_is_set = true;
    }
    if (stringField(value, "fuzzyHighlightStyle")) |s| {
        if (std.meta.stringToEnum(FuzzyHighlightStyle, s)) |style| {
            tui.fuzzy_highlight_style = style;
            tui.fuzzy_highlight_style_is_set = true;
        } else {
            tui.fuzzy_highlight_style = .accent;
        }
    }
    if (stringField(value, "splitMode")) |s| {
        if (std.meta.stringToEnum(SplitMode, s)) |mode| {
            tui.split_mode = mode;
            tui.split_mode_is_set = true;
        } else {
            tui.split_mode = .dual;
        }
    }
    if (u32field(value, "minSplitWidth")) |v| {
        if (v >= min_split_width_min and v <= min_split_width_max) {
            tui.min_split_width = @intCast(v);
            tui.min_split_width_is_set = true;
        }
    }
    // Readable-measure cap (issue #489): 0 disables (fills the terminal),
    // otherwise a positive column count.
    if (u32field(value, "maxContentWidth")) |v| {
        if (v == 0 or (v >= max_content_width_min and v <= max_content_width_max)) {
            tui.max_content_width = @intCast(v);
            tui.max_content_width_is_set = true;
        }
    }
    if (boolField(value, "highlightFocusedBorder")) |b| {
        tui.highlight_focused_border = b;
        tui.highlight_focused_border_is_set = true;
    }
    if (boolField(value, "showTokenVelocity")) |b| {
        tui.show_token_velocity = b;
        tui.show_token_velocity_is_set = true;
    }
    if (boolField(value, "showContextMeter")) |b| {
        tui.show_context_meter = b;
        tui.show_context_meter_is_set = true;
    }
    if (boolField(value, "showSkillInventory")) |b| {
        tui.show_skill_inventory = b;
        tui.show_skill_inventory_is_set = true;
    }
    if (floatField(value, "velocitySmoothingAlpha")) |f| {
        if (f >= 0.05 and f <= 1.0) {
            tui.velocity_smoothing_alpha = f;
            tui.velocity_smoothing_alpha_is_set = true;
        }
    }
    if (floatField(value, "contextThresholdWarn")) |f| {
        if (f >= 0.1 and f <= 0.9) {
            tui.context_threshold_warn = f;
            tui.context_threshold_warn_is_set = true;
        }
    }
    if (floatField(value, "contextThresholdAlert")) |f| {
        if (f >= 0.2 and f <= 0.99) {
            tui.context_threshold_alert = f;
            tui.context_threshold_alert_is_set = true;
        }
    }
    if (stringField(value, "animations")) |s| {
        if (std.meta.stringToEnum(config_mod.AnimationsMode, s)) |mode| {
            tui.animations = mode;
            tui.animations_is_set = true;
        } else {
            tui.animations = .full;
        }
    }
    if (stringField(value, "density")) |s| {
        if (std.meta.stringToEnum(config_mod.TranscriptDensity, s)) |density| {
            tui.density = density;
            tui.density_is_set = true;
        }
    }
    if (boolField(value, "showTurnTimestamps")) |b| {
        tui.show_turn_timestamps = b;
        tui.show_turn_timestamps_is_set = true;
    }
    // Retained-row cap (#832): any u32 is accepted — 0 keeps the unbounded
    // escape hatch, small values suit constrained-memory sessions.
    if (u32field(value, "maxRetainedMessages")) |v| {
        tui.max_retained_messages = v;
        tui.max_retained_messages_is_set = true;
    }
    return tui;
}

fn parseProviders(
    gpa: std.mem.Allocator,
    path: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) ![]ProviderConfig {
    var providers: std.ArrayList(ProviderConfig) = .empty;
    errdefer {
        for (providers.items) |*provider| provider.deinit(gpa);
        providers.deinit(gpa);
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        // Builtin labels resolve to their enum; unknown keys are custom
        // providers using the openai_compatible adapter.
        const provider = providers_by_name.get(entry.key_ptr.*) orelse .openai_compatible;
        try providers.append(gpa, try parseProviderConfig(gpa, path, entry.key_ptr.*, provider, entry.value_ptr.*, diagnostics));
    }
    return try providers.toOwnedSlice(gpa);
}

fn parseMcpServers(
    gpa: std.mem.Allocator,
    path: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) ![]McpServerConfig {
    var servers: std.ArrayList(McpServerConfig) = .empty;
    errdefer {
        for (servers.items) |*server| server.deinit(gpa);
        servers.deinit(gpa);
    }
    // `{env:VAR}` placeholders in command/args/url/headers are stored RAW here
    // and expanded only at connect time (`expandMcpServer`, called by the MCP
    // manager). Keeping the raw placeholder means `serialize` writes the
    // placeholder back to config.json rather than the resolved secret.
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const val = entry.value_ptr.*;

        const cmd = stringField(val, "command");
        const url = stringField(val, "url");
        // Exactly one transport: stdio (command) or remote (url). Both or
        // neither is invalid — skip with a diagnostic instead of failing the
        // whole config layer.
        if ((cmd != null and url != null) or (cmd == null and url == null)) {
            try appendConfigError(gpa, diagnostics, path, "MCP server '{s}': must specify exactly one of 'command' or 'url'; skipping", .{entry.key_ptr.*});
            continue;
        }

        // The name becomes part of the `mcp__<server>__<tool>` wire tool name
        // (see mcp/naming.zig); a `__` inside it would make that name
        // ambiguous to parse back. Skip the server with a diagnostic instead
        // of failing the whole config load.
        if (!mcp_naming.validServerName(entry.key_ptr.*)) {
            log.warn("MCP server '{s}': name must not contain '{s}' (it is used in tool names), skipping", .{ entry.key_ptr.*, mcp_naming.separator });
            continue;
        }

        var server: McpServerConfig = undefined;
        server.name = try gpa.dupe(u8, entry.key_ptr.*);
        // `enabled` defaults to true, but the presence flag records whether
        // the key was carried: the merge overlay applies it only when the
        // flag is set, so a layer that re-lists the server without the key
        // cannot reset a lower layer's disabled server (#447).
        const enabled_val = boolField(val, "enabled");
        server.enabled = enabled_val orelse true;
        server.enabled_is_set = enabled_val != null;
        server.request_timeout_ms = u32field(val, "requestTimeoutMs");
        errdefer server.deinit(gpa);

        if (cmd) |c| {
            var args: [][]u8 = &.{};
            if (val.object.get("args")) |args_val| {
                if (args_val == .array) {
                    var args_list: std.ArrayList([]u8) = .empty;
                    errdefer {
                        for (args_list.items) |arg| gpa.free(arg);
                        args_list.deinit(gpa);
                    }
                    for (args_val.array.items) |arg_item| {
                        if (arg_item == .string) {
                            try args_list.append(gpa, try gpa.dupe(u8, arg_item.string));
                        }
                    }
                    args = try args_list.toOwnedSlice(gpa);
                }
            }
            server.transport = .{ .stdio = .{
                .command = try gpa.dupe(u8, c),
                .args = args,
            } };
        } else {
            // url is guaranteed non-null by the guards above (exactly one transport).
            var headers: []McpHeader = &.{};
            if (val.object.get("headers")) |headers_val| {
                if (headers_val == .object) {
                    var headers_list: std.ArrayList(McpHeader) = .empty;
                    errdefer {
                        for (headers_list.items) |h| {
                            gpa.free(h.name);
                            gpa.free(h.value);
                        }
                        headers_list.deinit(gpa);
                    }
                    var header_it = headers_val.object.iterator();
                    while (header_it.next()) |header_entry| {
                        if (header_entry.value_ptr.* != .string) continue;
                        if (!mcp_types.isValidHeaderField(header_entry.key_ptr.*, header_entry.value_ptr.string)) {
                            try appendConfigError(gpa, diagnostics, path, "MCP server '{s}' header '{s}' contains invalid bytes; skipping", .{ entry.key_ptr.*, header_entry.key_ptr.* });
                            continue;
                        }
                        try headers_list.append(gpa, .{
                            .name = try gpa.dupe(u8, header_entry.key_ptr.*),
                            .value = try gpa.dupe(u8, header_entry.value_ptr.string),
                        });
                    }
                    headers = try headers_list.toOwnedSlice(gpa);
                }
            }
            server.transport = .{ .sse = .{
                .url = try gpa.dupe(u8, url.?),
                .headers = headers,
            } };
        }
        try servers.append(gpa, server);
    }
    return try servers.toOwnedSlice(gpa);
}

fn parsePlugins(
    gpa: std.mem.Allocator,
    path: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) ![]PluginConfig {
    var plugins: std.ArrayList(PluginConfig) = .empty;
    errdefer {
        for (plugins.items) |*plugin| plugin.deinit(gpa);
        plugins.deinit(gpa);
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const val = entry.value_ptr.*;

        var plugin: PluginConfig = undefined;
        plugin.name = try gpa.dupe(u8, entry.key_ptr.*);
        // `enabled` defaults to true, but the presence flag records whether
        // the key was carried: the merge overlay applies it only when the
        // flag is set, so a layer that re-lists the plugin without the key
        // cannot reset a lower layer's disabled plugin (#447).
        const enabled_val = boolField(val, "enabled");
        plugin.enabled = enabled_val orelse true;
        plugin.enabled_is_set = enabled_val != null;
        plugin.settings = "";
        errdefer plugin.deinit(gpa);

        if (stringField(val, "settings")) |s| {
            plugin.settings = try gpa.dupe(u8, s);
        } else if (val.object.get("settings")) |sv| {
            // Inline-object settings are normalized to the canonical JSON
            // string here so both config forms reach the plugin bridge
            // identically (`plugin.get_config()` parses the string). Arrays
            // and other types stay parse-ignored: get_config demands an
            // object, so accepting them would be a half-contract.
            if (sv == .object) {
                var buf: std.Io.Writer.Allocating = .init(gpa);
                defer buf.deinit();
                try std.json.Stringify.value(sv, .{}, &buf.writer);
                plugin.settings = try buf.toOwnedSlice();
            }
        }

        if (plugin.settings.len > max_plugin_settings_bytes) {
            try appendConfigError(gpa, diagnostics, path, "plugin '{s}' settings exceed the {d}-byte limit ({d} bytes); dropped", .{ plugin.name, max_plugin_settings_bytes, plugin.settings.len });
            gpa.free(plugin.settings);
            plugin.settings = "";
        }

        try plugins.append(gpa, plugin);
    }
    return try plugins.toOwnedSlice(gpa);
}

fn parseResponsePolicy(value: std.json.Value) !response_policy.Overrides {
    if (value != .object) return error.InvalidResponsePolicy;
    var result: response_policy.Overrides = .{};
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        var recognized = false;
        inline for (std.meta.fields(response_policy.Overrides)) |field| {
            if (std.mem.eql(u8, entry.key_ptr.*, field.name)) {
                if (entry.value_ptr.* != .string) return error.InvalidResponsePolicy;
                @field(result, field.name) = std.meta.stringToEnum(response_policy.TextKind, entry.value_ptr.string) orelse return error.InvalidResponsePolicy;
                recognized = true;
            }
        }
        if (!recognized) return error.InvalidResponsePolicy;
    }
    return result;
}

fn writeResponsePolicy(writer: *std.Io.Writer, policy: response_policy.Overrides, wrote_field: *bool) !void {
    var present = false;
    inline for (std.meta.fields(response_policy.Overrides)) |field| {
        if (@field(policy, field.name) != null) present = true;
    }
    if (!present) return;
    try writeKeyNoIndent(writer, "responsePolicy", wrote_field);
    try writer.writeByte('{');
    var wrote_kind = false;
    inline for (std.meta.fields(response_policy.Overrides)) |field| {
        if (@field(policy, field.name)) |kind| {
            try writeKeyNoIndent(writer, field.name, &wrote_kind);
            try std.json.Stringify.value(@tagName(kind), .{}, writer);
        }
    }
    try writer.writeByte('}');
}

fn parseProviderConfig(
    gpa: std.mem.Allocator,
    path: []const u8,
    name: []const u8,
    provider: Provider,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) !ProviderConfig {
    var out: ProviderConfig = .{
        .name = try gpa.dupe(u8, name),
        .provider = provider,
    };
    errdefer out.deinit(gpa);
    if (stringFieldCompat(value, "baseURL", "base_url")) |s| out.base_url = .{ .custom = try gpa.dupe(u8, s) };
    if (value.object.get("responsePolicy")) |policy| {
        out.response_policy = parseResponsePolicy(policy) catch blk: {
            try appendConfigError(gpa, diagnostics, path, "provider '{s}' has invalid responsePolicy; using default", .{name});
            break :blk .{};
        };
    }
    if (value.object.get("headers")) |headers_value| {
        if (headers_value == .object) out.headers = try parseProviderHeaders(gpa, headers_value);
    }
    if (value.object.get("models")) |models_value| {
        if (models_value == .object) out.models = try parseProviderModels(gpa, path, name, models_value, diagnostics);
    }
    return out;
}

/// Header names std.http manages through its request options. A duplicate
/// arriving via `extra_headers` would be sent twice or fight the transport,
/// so they are rejected at parse time rather than silently misbehaving.
const reserved_header_names = [_][]const u8{
    "authorization", "content-type", "host", "content-length", "transfer-encoding", "connection",
};

fn isReservedHeaderName(name: []const u8) bool {
    for (reserved_header_names) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    return false;
}

/// Parse `providers.<name>.headers` (object of string → string). Invalid
/// entries are skipped with a warn; the list is capped at
/// `max_provider_headers` so a full config always fits every send-site
/// buffer on the wire side.
fn parseProviderHeaders(gpa: std.mem.Allocator, value: std.json.Value) ![]ProviderHeader {
    var headers: std.ArrayList(ProviderHeader) = .empty;
    errdefer {
        freeHeaders(gpa, headers.items);
        headers.deinit(gpa);
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (headers.items.len == provider_types.max_provider_headers) {
            log.warn("providers headers exceed {d} entries; ignoring the rest", .{provider_types.max_provider_headers});
            break;
        }
        if (entry.value_ptr.* != .string) continue;
        const name = entry.key_ptr.*;
        const header_value = entry.value_ptr.string;
        if (!mcp_types.isValidHeaderField(name, header_value)) {
            log.warn("ignoring invalid provider header '{s}' (empty field, whitespace/colon in name, or line break)", .{name});
            continue;
        }
        if (isReservedHeaderName(name)) {
            log.warn("ignoring reserved provider header '{s}' — credentials belong in auth.json", .{name});
            continue;
        }
        // Per-field dupes before the append: a failure mid-element must not
        // orphan the already-duped field (the list errdefer only covers
        // fully-appended entries).
        const owned_name = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_name);
        const owned_value = try gpa.dupe(u8, header_value);
        errdefer gpa.free(owned_value);
        try headers.append(gpa, .{ .name = owned_name, .value = owned_value });
    }
    return headers.toOwnedSlice(gpa);
}

/// Write a raw `{ "name": "value" }` header map — placeholders preserved so
/// a settings save never drops entries nor leaks a resolved secret to disk.
/// Shared by the provider and MCP-server writers (same McpHeader type).
fn writeHeaderMap(writer: *std.Io.Writer, headers: []const McpHeader) !void {
    try writer.writeByte('{');
    for (headers, 0..) |header, index| {
        if (index > 0) try writer.writeByte(',');
        try std.json.Stringify.value(header.name, .{}, writer);
        try writer.writeByte(':');
        try std.json.Stringify.value(header.value, .{}, writer);
    }
    try writer.writeByte('}');
}

fn parseProviderModels(
    gpa: std.mem.Allocator,
    path: []const u8,
    provider_name: []const u8,
    value: std.json.Value,
    diagnostics: *std.ArrayList(Diagnostic),
) ![]ProviderModel {
    var models: std.ArrayList(ProviderModel) = .empty;
    errdefer {
        for (models.items) |*model| model.deinit(gpa);
        models.deinit(gpa);
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const val = entry.value_ptr.*;
        const overrides = if (val.object.get("responsePolicy")) |policy|
            parseResponsePolicy(policy) catch blk: {
                try appendConfigError(gpa, diagnostics, path, "provider '{s}' model '{s}' has invalid responsePolicy; using default", .{ provider_name, entry.key_ptr.* });
                break :blk response_policy.Overrides{};
            }
        else
            response_policy.Overrides{};
        var model: ProviderModel = .{
            .id = try gpa.dupe(u8, entry.key_ptr.*),
            .response_policy = overrides,
            .reasoning = blk: {
                // Unknown level: keep semantics (lenient, forward-compatible —
                // a config written by a newer Zay must stay loadable), but warn
                // so the fallback is never silent (#304). `.unset` resolves to
                // `.medium` at runtime.
                if (stringField(val, "reasoningEffort")) |effort| {
                    if (ReasoningEffort.fromString(effort)) |e| {
                        break :blk .{ .effort = e };
                    } else |_| {}
                    log.warn("config.providers.{s}.models.{s}.reasoningEffort: unknown value \"{s}\" — accepted: {s}; keeping unset (medium at runtime)", .{ provider_name, entry.key_ptr.*, effort, ReasoningEffort.label_csv });
                    break :blk .unset;
                }
                if (val.object.get("reasoningEffort") != null) {
                    log.warn("config.providers.{s}.models.{s}.reasoningEffort: expected a string; keeping unset (medium at runtime)", .{ provider_name, entry.key_ptr.* });
                }
                break :blk .unset;
            },
        };
        if (u32field(val, "contextWindow")) |v| {
            if (v >= context_window_floor_tokens) model.context_window = v;
        }
        if (u32field(val, "maxOutputTokens")) |v| {
            if (v >= 1) model.max_output_tokens = v;
        }
        if (val.object.get("reasoningOptions")) |opts| {
            // The model itself is still appended in every branch below — a
            // malformed restriction degrades to "no restriction" (with a
            // warn), it never drops the model entry.
            options: {
                if (opts != .array) {
                    log.warn("config.providers.{s}.models.{s}.reasoningOptions: expected an array of strings — the reasoning restriction is ignored and every effort is offered", .{ provider_name, entry.key_ptr.* });
                    break :options;
                }
                var list: std.ArrayList(ReasoningEffort) = .empty;
                errdefer list.deinit(gpa);
                var dropped_count: usize = 0;
                for (opts.array.items) |item| {
                    if (item != .string) {
                        dropped_count += 1;
                        log.warn("config.providers.{s}.models.{s}.reasoningOptions: dropping non-string entry — accepted: {s}", .{ provider_name, entry.key_ptr.*, ReasoningEffort.label_csv });
                        continue;
                    }
                    // Unknown level: drop the entry (lenient, forward-compatible),
                    // but say so — a fully-dropped list widens the picker (#304).
                    const effort = ReasoningEffort.fromString(item.string) catch {
                        dropped_count += 1;
                        log.warn("config.providers.{s}.models.{s}.reasoningOptions: dropping unknown value \"{s}\" — accepted: {s}", .{ provider_name, entry.key_ptr.*, item.string, ReasoningEffort.label_csv });
                        continue;
                    };
                    try list.append(gpa, effort);
                }
                if (list.items.len > 0) {
                    model.reasoning_options = try list.toOwnedSlice(gpa);
                } else if (dropped_count > 0) {
                    // Every entry was invalid: the parsed list is empty and
                    // `activeReasoningOptions` falls back to the full
                    // vocabulary. That is a decision the user must see.
                    log.warn("config.providers.{s}.models.{s}.reasoningOptions: no valid entries — the reasoning restriction is ignored and every effort is offered", .{ provider_name, entry.key_ptr.* });
                }
            }
        }
        try models.append(gpa, model);
    }
    return try models.toOwnedSlice(gpa);
}

fn loadEnv(
    gpa: std.mem.Allocator,
    env: anytype,
    diagnostics: *std.ArrayList(Diagnostic),
) !Config {
    var out: Config = .{};
    errdefer out.deinit(gpa);

    // Every env var gets the `s.len > 0` guard: an exported-but-empty value
    // ("OPENAI_BASE_URL=") must stay absent, not become a non-null empty
    // string that clobbers a file-configured value in the merge (#447).
    if (env.get("OPENAI_BASE_URL")) |s| {
        if (s.len > 0) out.base_url = try gpa.dupe(u8, s);
    }
    if (env.get("OPENAI_API_KEY")) |s| {
        if (s.len > 0) out.api_key = try gpa.dupe(u8, s);
    }
    if (env.get("ZAY_BASH_CLASSIFIER_URL")) |s| {
        if (s.len > 0) out.bash_classifier_url = try gpa.dupe(u8, s);
    }
    if (env.get("ZAY_DATABASE_SERVER_URL")) |s| {
        if (s.len > 0) out.database_server_url = try gpa.dupe(u8, s);
    }
    if (env.get("ZAY_DATABASE_AUTH_TOKEN")) |s| {
        if (s.len > 0) {
            out.database_auth_token = try gpa.dupe(u8, s);
            out.database.auth_token = try gpa.dupe(u8, s);
        }
    }
    if (env.get("ZAY_DATABASE_BACKEND")) |s| {
        if (s.len > 0) {
            if (DatabaseBackendKind.fromString(s)) |b| {
                out.database.backend = b;
            } else {
                try appendConfigError(gpa, diagnostics, "ZAY_DATABASE_BACKEND", "invalid database backend '{s}'", .{s});
            }
        }
    }
    if (env.get("ZAY_DATABASE_URL")) |s| {
        if (s.len > 0) out.database.url = try gpa.dupe(u8, s);
    }
    if (env.get("ZAY_DATABASE_PATH")) |s| {
        if (s.len > 0) out.database.path = try gpa.dupe(u8, s);
    }
    // Booleans: env is the highest-precedence layer, so an unrecognized
    // value must not silently flip a config-set field to false — record a
    // diagnostic naming the accepted vocabulary and leave the field unset.
    // An empty value is treated as absent (same as the vars above).
    if (env.get("ZAY_USE_RESPONSES_ENDPOINT")) |s| {
        if (s.len > 0) {
            if (parseBool(s)) |v| {
                out.use_responses_endpoint = v;
            } else {
                try appendConfigError(gpa, diagnostics, "ZAY_USE_RESPONSES_ENDPOINT", "invalid boolean '{s}' — accepted: {s}", .{ s, env_bool_accepted });
            }
        }
    }
    if (env.get("ZAY_STRICT_OUTPUTS")) |s| {
        if (s.len > 0) {
            if (parseBool(s)) |v| {
                out.strict_outputs = v;
            } else {
                try appendConfigError(gpa, diagnostics, "ZAY_STRICT_OUTPUTS", "invalid boolean '{s}' — accepted: {s}", .{ s, env_bool_accepted });
            }
        }
    }
    if (env.get("OPENAI_MODEL")) |raw| {
        if (parseModelSelection(gpa, raw)) |parsed| {
            out.provider_name = parsed.provider_name;
            out.model = parsed.model;
        } else |_| {
            try diagnostics.append(gpa, .{ .bad_env_model = try gpa.dupe(u8, raw) });
        }
    }
    return out;
}

const ParsedModelSelection = struct {
    /// Resolved builtin provider, or `.openai_compatible` for custom names.
    provider: Provider,
    /// The raw provider name as written in the selection string. For
    /// builtins this equals `provider.label()`; for custom providers
    /// it's the user-chosen name (e.g. "qwen-cloud").
    provider_name: []u8,
    model: Model,
};

fn parseModelSelection(gpa: std.mem.Allocator, raw: []const u8) !ParsedModelSelection {
    const slash = std.mem.findScalar(u8, raw, '/') orelse return error.MissingSeparator;
    const provider_part = raw[0..slash];
    const model_part = raw[slash + 1 ..];
    if (provider_part.len == 0) return error.MissingProvider;
    if (model_part.len == 0) return error.MissingModel;
    // Builtin providers resolve to their enum; unknown names are treated
    // as custom providers using the openai_compatible adapter. The name
    // is preserved for display, auth lookup, and providers-map matching.
    const provider = providers_by_name.get(provider_part) orelse .openai_compatible;
    return .{
        .provider = provider,
        .provider_name = try gpa.dupe(u8, provider_part),
        .model = .{ .id = try gpa.dupe(u8, model_part) },
    };
}

/// Accepted vocabulary for the `ZAY_*` boolean environment variables. Deliberately
/// minimal: adding "0"/"false" would be a behavior change, not a fix (#447).
const env_bool_accepted = "1, true";

/// Parse an environment boolean. Null means unrecognized: the caller records
/// a diagnostic and leaves the field unset — env is the highest-precedence
/// layer, so mapping unrecognized values to `false` would silently override
/// a file-configured `true` (#447). Empty is handled by the caller as absent.
fn parseBool(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "1")) return true;
    if (std.ascii.eqlIgnoreCase(s, "true")) return true;
    return null;
}

/// Extract the major version number from a semver string ("2.0.0" → 2).
/// Returns null when the string is not a valid semver.
pub fn parseSemverMajor(s: []const u8) ?u32 {
    const dot = std.mem.findScalar(u8, s, '.') orelse {
        // Bare integer ("2") is accepted as major-only.
        return std.fmt.parseInt(u32, s, 10) catch null;
    };
    return std.fmt.parseInt(u32, s[0..dot], 10) catch null;
}

fn intField(value: std.json.Value, name: []const u8) ?i64 {
    const field = value.object.get(name) orelse return null;
    if (field != .integer) return null;
    return field.integer;
}

/// Same as `intField` but narrowed to `u32`. `intField` returns the raw JSON
/// integer as `i64`, so a too-large value (e.g. a config typo like
/// `"maxOutputTokens": 9999999999`) is out of `u32` range. Narrowing with
/// `@intCast` would panic in Debug / silently truncate in ReleaseFast; instead
/// an out-of-range value yields null and is treated as an absent field, the
/// same as a non-integer or below-minimum value. The lower-bound check stays
/// at each call site so per-field minimums are explicit.
fn u32field(value: std.json.Value, name: []const u8) ?u32 {
    const v = intField(value, name) orelse return null;
    return std.math.cast(u32, v);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = value.object.get(name) orelse return null;
    if (field != .string) return null;
    return field.string;
}

fn boolField(value: std.json.Value, name: []const u8) ?bool {
    const field = value.object.get(name) orelse return null;
    if (field != .bool) return null;
    return field.bool;
}

fn floatField(value: std.json.Value, name: []const u8) ?f64 {
    const field = value.object.get(name) orelse return null;
    return switch (field) {
        .float => field.float,
        .integer => @floatFromInt(field.integer),
        else => null,
    };
}

/// Process-wide counter giving every config write a distinct temp name,
/// even two writes in the same clock tick or two threads racing on one file.
var write_serial: std.atomic.Value(u64) = .init(0);

/// Serialize `config` and atomically replace `path` with it.
///
/// The payload goes to a per-writer unique temporary sibling, is synced, and
/// is then renamed over the destination. The temp name embeds the wall clock
/// and a process-wide counter because the old fixed `<path>.tmp` was a
/// collision point: two concurrent writers both truncated the same temp file,
/// and the second rename failed with FileNotFound once the first consumed it.
/// The file is synced before the rename so a crash cannot leave the rename
/// durable while its data blocks are not; std.Io exposes no directory sync,
/// so the rename's own durability stays filesystem-dependent. A failed write
/// unlinks its temp file; a failed unlink (an antivirus hold on Windows) is
/// swallowed so it cannot mask the write error, and may leave a stale
/// `.tmp` behind.
fn writeConfigFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, config: Config) !void {
    const dirname = std.fs.path.dirname(path) orelse return error.InvalidPath;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);

    var payload: std.Io.Writer.Allocating = .init(gpa);
    defer payload.deinit();
    try serialize(gpa, &payload.writer, config);

    const tmp_path = try std.fmt.allocPrint(
        gpa,
        "{s}.{d}.{d}.tmp",
        .{
            path,
            std.Io.Clock.now(.real, io).toNanoseconds(),
            write_serial.fetchAdd(1, .monotonic),
        },
    );
    defer gpa.free(tmp_path);
    errdefer std.Io.Dir.deleteFile(.cwd(), io, tmp_path) catch {};

    {
        // config.json can store databaseAuthToken / database.authToken in
        // cleartext; write owner-only on POSIX so local users cannot read it,
        // and narrow any pre-existing wider mode on overwrite.
        const is_windows = @import("builtin").os.tag == .windows;
        const file_permissions: std.Io.File.Permissions = if (is_windows)
            .default_file
        else
            .fromMode(0o600);
        var file = try std.Io.Dir.createFile(.cwd(), io, tmp_path, .{
            .truncate = true,
            .permissions = file_permissions,
        });
        defer file.close(io);
        if (!is_windows) try file.setPermissions(io, file_permissions);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(payload.written());
        try writer.interface.flush();
        // Data before name: make the payload durable before the rename can
        // publish it.
        try file.sync(io);
    }

    try std.Io.Dir.rename(.cwd(), tmp_path, .cwd(), path, io);
}

pub fn writeGlobal(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    config: Config,
) !void {
    const path = try globalConfigPath(gpa, home_dir);
    defer gpa.free(path);
    return writeConfigFile(gpa, io, path, config);
}

pub fn readGlobal(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !Config {
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    return loadGlobalFile(gpa, io, home_dir, &sink);
}

/// Identity of config.json at one instant, for the compare-before-write
/// guard below. `mtime_ns` is null when the file does not exist.
const ConfigFileIdentity = struct {
    mtime_ns: ?i96,
    size: u64 = 0,
    content_hash: u64 = 0,
};

fn statConfigFile(io: std.Io, path: []const u8) !ConfigFileIdentity {
    var file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .mtime_ns = null },
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    var hasher = std.hash.Wyhash.init(0);
    var buf: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(io, &buf, offset) catch break;
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
        if (n < buf.len) break;
    }
    return .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size, .content_hash = hasher.final() };
}

/// Bounded retry for the unlocked read-merge-write sequence in
/// `mergeAndWriteFile`. A mismatch re-reads and re-merges against the newer
/// file (so a racing writer's changes are kept, not clobbered); exhausting
/// the budget returns `error.ConfigChangedOnDisk` and the caller surfaces it
/// as "config changed on disk, retry".
const merge_write_attempts_max: u8 = 3;

/// Shared body of `mergeAndWriteGlobal` / `mergeAndWriteProject`: load the
/// layer file, overlay `updates`, and atomically rewrite it.
///
/// The per-write rename is atomic, but the read-merge-write SEQUENCE is not
/// (no portable advisory lock in std.Io), so two concurrent writers could
/// each rename and the second would silently clobber the first. Guard: stat
/// the file right after the load and again right before the write; on an
/// mtime+size mismatch, retry the whole read-merge loop (bounded), refusing
/// with `error.ConfigChangedOnDisk` once the budget is exhausted. The window
/// between the second stat and the rename remains — the guard narrows it
/// from "since the load" to "since just before the write".
fn mergeAndWriteFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, updates: Config) !void {
    var attempts_left: u8 = merge_write_attempts_max;
    while (true) {
        var diagnostics: std.ArrayList(Diagnostic) = .empty;
        defer {
            for (diagnostics.items) |*d| d.deinit(gpa);
            diagnostics.deinit(gpa);
        }
        var current = try loadFile(gpa, io, path, &diagnostics);
        defer current.deinit(gpa);
        // The merge rewrites the whole file. If the on-disk config produced
        // diagnostics (invalid JSON, over-limit fields, ...), the re-read has
        // already dropped those values — writing would erase them from disk
        // with no user-visible signal. Refuse and leave the file untouched;
        // the user fixes the file and retries.
        if (diagnostics.items.len > 0) return error.ConfigRoundTripLoss;

        const read_identity = try statConfigFile(io, path);
        try applyConfigOverlay(gpa, &current, updates);

        const write_identity = try statConfigFile(io, path);
        if (write_identity.mtime_ns != read_identity.mtime_ns or write_identity.size != read_identity.size or write_identity.content_hash != read_identity.content_hash) {
            if (attempts_left == 0) return error.ConfigChangedOnDisk;
            attempts_left -= 1;
            continue;
        }
        try writeConfigFile(gpa, io, path, current);
        return;
    }
}

pub fn mergeAndWriteGlobal(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    updates: Config,
) !void {
    const path = try globalConfigPath(gpa, home_dir);
    defer gpa.free(path);
    return mergeAndWriteFile(gpa, io, path, updates);
}

pub fn readProject(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8) !Config {
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    return loadProjectFile(gpa, io, cwd, &sink);
}

pub fn writeProject(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    config: Config,
) !void {
    const path = try projectConfigPath(gpa, cwd);
    defer gpa.free(path);
    return writeConfigFile(gpa, io, path, config);
}

pub fn mergeAndWriteProject(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    updates: Config,
) !void {
    const path = try projectConfigPath(gpa, cwd);
    defer gpa.free(path);
    return mergeAndWriteFile(gpa, io, path, updates);
}

/// Remove a project-layer plugin override so lower config layers take effect again.
pub fn removeProjectPlugin(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8, name: []const u8) !void {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*d| d.deinit(gpa);
        diagnostics.deinit(gpa);
    }
    var current = try loadProjectFile(gpa, io, cwd, &diagnostics);
    defer current.deinit(gpa);
    if (diagnostics.items.len > 0) return error.ConfigRoundTripLoss;

    var found_index: ?usize = null;
    for (current.plugins, 0..) |plugin, index| {
        if (std.mem.eql(u8, plugin.name, name)) {
            found_index = index;
            break;
        }
    }
    const index = found_index orelse return;
    const remaining = remaining: {
        const entries = try gpa.alloc(PluginConfig, current.plugins.len - 1);
        var initialized: usize = 0;
        errdefer {
            for (entries[0..initialized]) |*plugin| plugin.deinit(gpa);
            if (entries.len > 0) gpa.free(entries);
        }
        for (current.plugins, 0..) |plugin, source_index| {
            if (source_index == index) continue;
            entries[initialized] = try plugin.clone(gpa);
            initialized += 1;
        }
        break :remaining entries;
    };
    for (current.plugins) |*plugin| plugin.deinit(gpa);
    if (current.plugins.len > 0) gpa.free(current.plugins);
    current.plugins = remaining;
    try writeProject(gpa, io, cwd, current);
}

pub fn projectConfigExists(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8) bool {
    const path = projectConfigPath(gpa, cwd) catch return false;
    defer gpa.free(path);
    std.Io.Dir.access(.cwd(), io, path, .{}) catch return false;
    return true;
}

/// The single seam between an in-memory Config and config.json on disk.
/// Invariant: `api_key` is NEVER written here — API keys live only in
/// auth.json (see auth.ApiKeyMap). This is the one place that enforces it, so
/// callers never have to thread a "should I persist the key?" flag through the
/// merge path. The "serialize: skips api_key even if present" test guards it.
///
/// JSON keys are camelCase (schema v2). Parse accepts both camelCase and
/// legacy snake_case for backward compatibility.
fn serialize(gpa: std.mem.Allocator, writer: *std.Io.Writer, config: Config) !void {
    // Version: semver string.
    try writer.writeAll("{\n  \"version\": ");
    try std.json.Stringify.value(config.version orelse Config.default_version, .{}, writer);
    var wrote_any = true;

    // Prefer the typed `model_selection` when present; fall back to
    // legacy fields for Configs that bypass parseObject (tests).
    // "provider" is NOT written — defaultModel already encodes the
    // provider name as its "provider/model" prefix, and parseObject
    // only reads defaultModel (via parseModelSelection).
    if (config.model_selection) |ms| {
        try writeKey(writer, "defaultModel", &wrote_any);
        try writeModelSelection(gpa, writer, ms.providerName(), ms.model().id);
        if (ms.useResponsesEndpoint()) {
            try writeKey(writer, "useResponsesEndpoint", &wrote_any);
            try writer.writeAll("true");
        }
        // An empty string never serializes: a cleared field is null by the
        // time it reaches here, and the `s.len` guard keeps a hand-built
        // Config from writing `"systemPrompt": ""` to disk.
        if (ms.systemPrompt() orelse config.system_prompt) |s| {
            if (s.len > 0) {
                try writeKey(writer, "systemPrompt", &wrote_any);
                try std.json.Stringify.value(s, .{}, writer);
            }
        }
        if (ms.bashClassifierUrl()) |url| {
            if (url.len > 0) {
                try writeKey(writer, "bashClassifierUrl", &wrote_any);
                try std.json.Stringify.value(url, .{}, writer);
            }
        }
        // `strict_outputs` is a global setting (re-synced from cached_config at
        // every client attach), not a model-selection-specific one like the
        // four fields above. `parseObject` doesn't clear `out.strict_outputs`
        // when building `model_selection` (the other four are cleared), so it
        // stays on `config` and is read here. Without this, a user enabling
        // `strictOutputs: true` would see it vanish on the next serialize —
        // `model_selection` is set in normal operation, so the legacy branch
        // below (which does write it) never runs.
        if (config.strict_outputs) |b| {
            try writeKey(writer, "strictOutputs", &wrote_any);
            try writer.writeAll(if (b) "true" else "false");
        }
    } else {
        if (config.use_responses_endpoint) |b| {
            try writeKey(writer, "useResponsesEndpoint", &wrote_any);
            try writer.writeAll(if (b) "true" else "false");
        }
        if (config.strict_outputs) |b| {
            try writeKey(writer, "strictOutputs", &wrote_any);
            try writer.writeAll(if (b) "true" else "false");
        }
        if (config.model) |m| {
            if (config.provider_name) |name| {
                try writeKey(writer, "defaultModel", &wrote_any);
                try writeModelSelection(gpa, writer, name, m.id);
            }
        }
        if (config.system_prompt) |s| {
            if (s.len > 0) {
                try writeKey(writer, "systemPrompt", &wrote_any);
                try std.json.Stringify.value(s, .{}, writer);
            }
        }
        if (config.bash_classifier_url) |url| {
            if (url.len > 0) {
                try writeKey(writer, "bashClassifierUrl", &wrote_any);
                try std.json.Stringify.value(url, .{}, writer);
            }
        }
    }
    const out_base_url = if (config.model_selection) |ms|
        (ms.baseUrl() orelse config.base_url)
    else
        config.base_url;
    if (out_base_url) |url| {
        if (url.len > 0) {
            try writeKey(writer, "baseURL", &wrote_any);
            try std.json.Stringify.value(url, .{}, writer);
        }
    }
    if (config.database_server_url) |url| {
        if (url.len > 0) {
            try writeKey(writer, "databaseServerUrl", &wrote_any);
            try std.json.Stringify.value(url, .{}, writer);
        }
    }
    if (config.database_auth_token) |tok| {
        if (tok.len > 0) {
            try writeKey(writer, "databaseAuthToken", &wrote_any);
            try std.json.Stringify.value(tok, .{}, writer);
        }
    }
    if (hasNonDefaultDatabase(config.database)) {
        try writeKey(writer, "database", &wrote_any);
        try writeDatabase(writer, config.database);
    }
    if (config.providers.len > 0) {
        try writeKey(writer, "providers", &wrote_any);
        try writeProviders(writer, config.providers);
    }
    if (config.mcp_servers.len > 0) {
        try writeKey(writer, "mcpServers", &wrote_any);
        try writeMcpServers(writer, config.mcp_servers);
    }
    if (config.plugins.len > 0) {
        try writeKey(writer, "plugins", &wrote_any);
        try writePlugins(writer, config.plugins);
    }
    // Context: only written when at least one field differs from defaults.
    if (hasNonDefaultContext(config.context)) {
        try writeKey(writer, "context", &wrote_any);
        try writeContext(writer, config.context);
    }
    // Toast: only written when at least one field differs from defaults.
    if (hasNonDefaultToast(config.toast)) {
        try writeKey(writer, "toast", &wrote_any);
        try writeToast(writer, config.toast);
    }
    // TUI: only written when at least one field differs from defaults.
    if (hasNonDefaultTui(config.tui)) {
        try writeKey(writer, "tui", &wrote_any);
        try writeTui(writer, config.tui);
    }
    // Theme: written when set and non-empty. Absent = default at resolve time.
    if (config.theme) |t| {
        if (t.len > 0) {
            try writeKey(writer, "theme", &wrote_any);
            try std.json.Stringify.value(t, .{}, writer);
        }
    }
    try writer.writeAll("\n}\n");
}

fn hasNonDefaultDatabase(db_cfg: DatabaseConfig) bool {
    if (db_cfg.backend != null) return true;
    if (db_cfg.url != null and db_cfg.url.?.len > 0) return true;
    if (db_cfg.auth_token != null and db_cfg.auth_token.?.len > 0) return true;
    if (db_cfg.path != null and db_cfg.path.?.len > 0) return true;
    if (db_cfg.timeout_seconds != null) return true;
    return false;
}

fn writeDatabase(writer: *std.Io.Writer, db_cfg: DatabaseConfig) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (db_cfg.backend) |b| {
        try writeKeyNoIndent(writer, "backend", &wrote_any);
        try std.json.Stringify.value(b.asString(), .{}, writer);
    }
    if (db_cfg.url) |u| {
        if (u.len > 0) {
            try writeKeyNoIndent(writer, "url", &wrote_any);
            try std.json.Stringify.value(u, .{}, writer);
        }
    }
    if (db_cfg.auth_token) |t| {
        if (t.len > 0) {
            try writeKeyNoIndent(writer, "authToken", &wrote_any);
            try std.json.Stringify.value(t, .{}, writer);
        }
    }
    if (db_cfg.path) |p| {
        if (p.len > 0) {
            try writeKeyNoIndent(writer, "path", &wrote_any);
            try std.json.Stringify.value(p, .{}, writer);
        }
    }
    if (db_cfg.timeout_seconds) |v| {
        try writeKeyNoIndent(writer, "timeoutSeconds", &wrote_any);
        try writer.print("{d}", .{v});
    }
    try writer.writeByte('}');
}

fn hasNonDefaultToast(toast: ToastSettings) bool {
    if (toast.enabled != null) return true;
    if (toast.duration_ms != null) return true;
    if (toast.max_visible != null) return true;
    if (toast.position != null) return true;
    return false;
}

fn writeToast(writer: *std.Io.Writer, toast: ToastSettings) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (toast.enabled) |b| {
        try writeKeyNoIndent(writer, "enabled", &wrote_any);
        try writer.writeAll(if (b) "true" else "false");
    }
    if (toast.duration_ms) |v| {
        try writeKeyNoIndent(writer, "durationMs", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (toast.max_visible) |v| {
        try writeKeyNoIndent(writer, "maxVisible", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (toast.position) |s| {
        try writeKeyNoIndent(writer, "position", &wrote_any);
        try std.json.Stringify.value(s, .{}, writer);
    }
    try writer.writeByte('}');
}

fn hasNonDefaultTui(tui: TuiSettings) bool {
    // A set presence flag means the config layer carried the key explicitly —
    // even at the built-in default value it must survive a save, so it counts
    // as non-default here (#447).
    if (tui.theme_live_preview_is_set) return true;
    if (tui.custom_themes_dir != null) return true;
    if (tui.light_theme != null) return true;
    if (tui.dark_theme != null) return true;
    if (tui.no_color_is_set) return true;
    if (tui.fuzzy_highlight_is_set) return true;
    if (tui.fuzzy_highlight_style_is_set) return true;
    if (tui.split_mode_is_set) return true;
    if (tui.min_split_width_is_set) return true;
    if (tui.max_content_width_is_set) return true;
    if (tui.highlight_focused_border_is_set) return true;
    if (tui.show_token_velocity_is_set) return true;
    if (tui.show_context_meter_is_set) return true;
    if (tui.show_skill_inventory_is_set) return true;
    if (tui.velocity_smoothing_alpha_is_set) return true;
    if (tui.context_threshold_warn_is_set) return true;
    if (tui.context_threshold_alert_is_set) return true;
    if (tui.animations_is_set) return true;
    if (tui.density_is_set) return true;
    if (tui.show_turn_timestamps_is_set) return true;
    if (tui.max_retained_messages_is_set) return true;
    if (tui.theme_live_preview != default_tui.theme_live_preview) return true;
    if (tui.fuzzy_highlight != default_tui.fuzzy_highlight) return true;
    if (tui.fuzzy_highlight_style != default_tui.fuzzy_highlight_style) return true;
    if (tui.split_mode != default_tui.split_mode) return true;
    if (tui.min_split_width != default_tui.min_split_width) return true;
    if (tui.max_content_width != default_tui.max_content_width) return true;
    if (tui.highlight_focused_border != default_tui.highlight_focused_border) return true;
    if (tui.show_token_velocity != default_tui.show_token_velocity) return true;
    if (tui.show_context_meter != default_tui.show_context_meter) return true;
    if (tui.show_skill_inventory != default_tui.show_skill_inventory) return true;
    if (tui.velocity_smoothing_alpha != default_tui.velocity_smoothing_alpha) return true;
    if (tui.context_threshold_warn != default_tui.context_threshold_warn) return true;
    if (tui.context_threshold_alert != default_tui.context_threshold_alert) return true;
    if (tui.animations != default_tui.animations) return true;
    if (tui.density != default_tui.density) return true;
    if (tui.show_turn_timestamps != default_tui.show_turn_timestamps) return true;
    if (tui.max_retained_messages != default_tui.max_retained_messages) return true;
    return false;
}

/// Write the `"tui"` object. Each scalar field is written when its presence
/// flag is set OR its value differs from the built-in default: the flag keeps
/// an explicitly-written default alive across a save, while the value
/// comparison preserves the hand-built (all-flags-false) partial-write
/// contract (#447).
fn writeTui(writer: *std.Io.Writer, tui: TuiSettings) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (tui.theme_live_preview_is_set or tui.theme_live_preview != default_tui.theme_live_preview) {
        try writeKeyNoIndent(writer, "themeLivePreview", &wrote_any);
        try writer.writeAll(if (tui.theme_live_preview) "true" else "false");
    }
    if (tui.custom_themes_dir) |s| {
        try writeKeyNoIndent(writer, "customThemesDir", &wrote_any);
        try std.json.Stringify.value(s, .{}, writer);
    }
    if (tui.light_theme) |s| {
        try writeKeyNoIndent(writer, "lightTheme", &wrote_any);
        try std.json.Stringify.value(s, .{}, writer);
    }
    if (tui.dark_theme) |s| {
        try writeKeyNoIndent(writer, "darkTheme", &wrote_any);
        try std.json.Stringify.value(s, .{}, writer);
    }
    if (tui.no_color_is_set or tui.no_color != default_tui.no_color) {
        try writeKeyNoIndent(writer, "noColor", &wrote_any);
        try writer.writeAll(if (tui.no_color) "true" else "false");
    }
    if (tui.fuzzy_highlight_is_set or tui.fuzzy_highlight != default_tui.fuzzy_highlight) {
        try writeKeyNoIndent(writer, "fuzzyHighlight", &wrote_any);
        try writer.writeAll(if (tui.fuzzy_highlight) "true" else "false");
    }
    if (tui.fuzzy_highlight_style_is_set or tui.fuzzy_highlight_style != default_tui.fuzzy_highlight_style) {
        try writeKeyNoIndent(writer, "fuzzyHighlightStyle", &wrote_any);
        try std.json.Stringify.value(@tagName(tui.fuzzy_highlight_style), .{}, writer);
    }
    if (tui.split_mode_is_set or tui.split_mode != default_tui.split_mode) {
        try writeKeyNoIndent(writer, "splitMode", &wrote_any);
        try std.json.Stringify.value(@tagName(tui.split_mode), .{}, writer);
    }
    if (tui.min_split_width_is_set or tui.min_split_width != default_tui.min_split_width) {
        try writeKeyNoIndent(writer, "minSplitWidth", &wrote_any);
        try writer.print("{d}", .{tui.min_split_width});
    }
    if (tui.max_content_width_is_set or tui.max_content_width != default_tui.max_content_width) {
        try writeKeyNoIndent(writer, "maxContentWidth", &wrote_any);
        try writer.print("{d}", .{tui.max_content_width});
    }
    if (tui.highlight_focused_border_is_set or tui.highlight_focused_border != default_tui.highlight_focused_border) {
        try writeKeyNoIndent(writer, "highlightFocusedBorder", &wrote_any);
        try writer.writeAll(if (tui.highlight_focused_border) "true" else "false");
    }
    if (tui.show_token_velocity_is_set or tui.show_token_velocity != default_tui.show_token_velocity) {
        try writeKeyNoIndent(writer, "showTokenVelocity", &wrote_any);
        try writer.writeAll(if (tui.show_token_velocity) "true" else "false");
    }
    if (tui.show_context_meter_is_set or tui.show_context_meter != default_tui.show_context_meter) {
        try writeKeyNoIndent(writer, "showContextMeter", &wrote_any);
        try writer.writeAll(if (tui.show_context_meter) "true" else "false");
    }
    if (tui.show_skill_inventory_is_set or tui.show_skill_inventory != default_tui.show_skill_inventory) {
        try writeKeyNoIndent(writer, "showSkillInventory", &wrote_any);
        try writer.writeAll(if (tui.show_skill_inventory) "true" else "false");
    }
    if (tui.velocity_smoothing_alpha_is_set or tui.velocity_smoothing_alpha != default_tui.velocity_smoothing_alpha) {
        try writeKeyNoIndent(writer, "velocitySmoothingAlpha", &wrote_any);
        try writer.print("{d:.2}", .{tui.velocity_smoothing_alpha});
    }
    if (tui.context_threshold_warn_is_set or tui.context_threshold_warn != default_tui.context_threshold_warn) {
        try writeKeyNoIndent(writer, "contextThresholdWarn", &wrote_any);
        try writer.print("{d:.2}", .{tui.context_threshold_warn});
    }
    if (tui.context_threshold_alert_is_set or tui.context_threshold_alert != default_tui.context_threshold_alert) {
        try writeKeyNoIndent(writer, "contextThresholdAlert", &wrote_any);
        try writer.print("{d:.2}", .{tui.context_threshold_alert});
    }
    if (tui.animations_is_set or tui.animations != default_tui.animations) {
        try writeKeyNoIndent(writer, "animations", &wrote_any);
        try std.json.Stringify.value(@tagName(tui.animations), .{}, writer);
    }
    if (tui.density_is_set or tui.density != default_tui.density) {
        try writeKeyNoIndent(writer, "density", &wrote_any);
        try std.json.Stringify.value(@tagName(tui.density), .{}, writer);
    }
    if (tui.show_turn_timestamps_is_set or tui.show_turn_timestamps != default_tui.show_turn_timestamps) {
        try writeKeyNoIndent(writer, "showTurnTimestamps", &wrote_any);
        try writer.writeAll(if (tui.show_turn_timestamps) "true" else "false");
    }
    if (tui.max_retained_messages_is_set or tui.max_retained_messages != default_tui.max_retained_messages) {
        try writeKeyNoIndent(writer, "maxRetainedMessages", &wrote_any);
        try writer.print("{d}", .{tui.max_retained_messages});
    }
    try writer.writeByte('}');
}

fn hasNonDefaultContext(ctx: ContextSettings) bool {
    const d: ContextSettings = .{};
    if (ctx.override_context_window != null) return true;
    if (ctx.max_output_tokens != null) return true;
    if (ctx.max_parallel_tool_calls != null) return true;
    if (ctx.request_timeout_seconds != null) return true;
    if (ctx.max_retries != null) return true;
    if (ctx.retry_base_delay_ms != null) return true;
    if (ctx.max_concurrent_requests != null) return true;
    if (ctx.disable_prompt_cache != null) return true;
    if (ctx.tool_call_limit_per_turn != null) return true;
    if (ctx.soft_stop_on_tool_call_limit != null) return true;
    if (ctx.auto_continue_on_length_cut != null) return true;
    // A set presence flag means the config layer carried the key explicitly —
    // even at the built-in default value it must survive a save (#447).
    if (ctx.compaction.auto_is_set) return true;
    if (ctx.compaction.threshold_is_set) return true;
    if (ctx.compaction.keep_recent_tokens_is_set) return true;
    if (ctx.compaction.keep_recent_tool_turns_is_set) return true;
    if (ctx.compaction.tool_output_cap_bytes_is_set) return true;
    if (ctx.compaction.evict_history_images_is_set) return true;
    if (ctx.compaction.auto != d.compaction.auto) return true;
    if (ctx.compaction.threshold != d.compaction.threshold) return true;
    if (ctx.compaction.keep_recent_tokens != d.compaction.keep_recent_tokens) return true;
    if (ctx.compaction.keep_recent_tool_turns != d.compaction.keep_recent_tool_turns) return true;
    if (ctx.compaction.tool_output_cap_bytes != d.compaction.tool_output_cap_bytes) return true;
    if (ctx.compaction.evict_history_images != d.compaction.evict_history_images) return true;
    return false;
}

fn writeContext(writer: *std.Io.Writer, ctx: ContextSettings) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (ctx.override_context_window) |v| {
        try writeKeyNoIndent(writer, "overrideContextWindow", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.max_output_tokens) |v| {
        try writeKeyNoIndent(writer, "maxOutputTokens", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.max_parallel_tool_calls) |v| {
        try writeKeyNoIndent(writer, "maxParallelToolCalls", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.request_timeout_seconds) |v| {
        try writeKeyNoIndent(writer, "requestTimeoutSeconds", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.max_retries) |v| {
        try writeKeyNoIndent(writer, "maxRetries", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.retry_base_delay_ms) |v| {
        try writeKeyNoIndent(writer, "retryBaseDelayMs", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.max_concurrent_requests) |v| {
        try writeKeyNoIndent(writer, "maxConcurrentRequests", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.disable_prompt_cache) |b| {
        try writeKeyNoIndent(writer, "disablePromptCache", &wrote_any);
        try writer.writeAll(if (b) "true" else "false");
    }
    if (ctx.tool_call_limit_per_turn) |v| {
        try writeKeyNoIndent(writer, "toolCallLimitPerTurn", &wrote_any);
        try writer.print("{d}", .{v});
    }
    if (ctx.soft_stop_on_tool_call_limit) |b| {
        try writeKeyNoIndent(writer, "softStopOnToolCallLimit", &wrote_any);
        try writer.writeAll(if (b) "true" else "false");
    }
    if (ctx.auto_continue_on_length_cut) |b| {
        try writeKeyNoIndent(writer, "autoContinueOnLengthCut", &wrote_any);
        try writer.writeAll(if (b) "true" else "false");
    }
    // Compaction: always written when context is present.
    try writeKeyNoIndent(writer, "compaction", &wrote_any);
    try writeCompaction(writer, ctx.compaction);
    try writer.writeByte('}');
}

/// Write the `"compaction"` object. `auto`, `keepRecentToolTurns`, and
/// `evictHistoryImages` are written when their presence flag is set OR the
/// value differs from the built-in default, so an explicitly-written default
/// survives a save while the hand-built (all-flags-false) partial-write
/// contract is preserved (#447). `threshold` and `keepRecentTokens` were
/// already unconditional here and stay so.
fn writeCompaction(writer: *std.Io.Writer, comp: CompactionSettings) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (comp.auto_is_set or !comp.auto) {
        try writeKeyNoIndent(writer, "auto", &wrote_any);
        try writer.writeAll(if (comp.auto) "true" else "false");
    }
    {
        try writeKeyNoIndent(writer, "threshold", &wrote_any);
        try writer.print("{d:.2}", .{comp.threshold});
    }
    {
        try writeKeyNoIndent(writer, "keepRecentTokens", &wrote_any);
        try writer.print("{d}", .{comp.keep_recent_tokens});
    }
    const d: CompactionSettings = .{};
    if (comp.keep_recent_tool_turns_is_set or comp.keep_recent_tool_turns != d.keep_recent_tool_turns) {
        try writeKeyNoIndent(writer, "keepRecentToolTurns", &wrote_any);
        try writer.print("{d}", .{comp.keep_recent_tool_turns});
    }
    if (comp.tool_output_cap_bytes_is_set or comp.tool_output_cap_bytes != d.tool_output_cap_bytes) {
        try writeKeyNoIndent(writer, "toolOutputCapBytes", &wrote_any);
        try writer.print("{d}", .{comp.tool_output_cap_bytes});
    }
    if (comp.evict_history_images_is_set or !comp.evict_history_images) {
        try writeKeyNoIndent(writer, "evictHistoryImages", &wrote_any);
        try writer.writeAll(if (comp.evict_history_images) "true" else "false");
    }
    try writer.writeByte('}');
}

fn writeModelSelection(gpa: std.mem.Allocator, writer: *std.Io.Writer, provider_name: []const u8, model_id: []const u8) !void {
    const selection = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ provider_name, model_id });
    defer gpa.free(selection);
    try std.json.Stringify.value(selection, .{}, writer);
}

fn writeProviders(writer: *std.Io.Writer, providers: []const ProviderConfig) !void {
    try writer.writeByte('{');
    var wrote_provider = false;
    for (providers) |provider| {
        if (wrote_provider) try writer.writeByte(',');
        try std.json.Stringify.value(provider.name, .{}, writer);
        try writer.writeByte(':');
        try writeProvider(writer, provider);
        wrote_provider = true;
    }
    try writer.writeByte('}');
}

fn writeProvider(writer: *std.Io.Writer, provider: ProviderConfig) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    try writeResponsePolicy(writer, provider.response_policy, &wrote_any);
    switch (provider.base_url) {
        .custom => |base_url| {
            try writeKeyNoIndent(writer, "baseURL", &wrote_any);
            try std.json.Stringify.value(base_url, .{}, writer);
        },
        .default => {},
    }
    if (provider.headers.len > 0) {
        try writeKey(writer, "headers", &wrote_any);
        try writeHeaderMap(writer, provider.headers);
    }
    if (provider.models.len > 0) {
        try writeKey(writer, "models", &wrote_any);
        try writeProviderModels(writer, provider.models);
    }
    try writer.writeByte('}');
}

fn writeProviderModels(writer: *std.Io.Writer, models: []const ProviderModel) !void {
    try writer.writeByte('{');
    var wrote_model = false;
    for (models) |model| {
        if (wrote_model) try writer.writeByte(',');
        try std.json.Stringify.value(model.id, .{}, writer);
        try writer.writeByte(':');
        try writer.writeByte('{');
        var wrote_field = false;
        try writeResponsePolicy(writer, model.response_policy, &wrote_field);
        if (model.reasoning == .effort) {
            if (wrote_field) try writer.writeByte(',');
            try std.json.Stringify.value("reasoningEffort", .{}, writer);
            try writer.writeByte(':');
            try std.json.Stringify.value(model.reasoning.effort.label(), .{}, writer);
            wrote_field = true;
        }
        if (model.context_window) |cw| {
            if (wrote_field) try writer.writeByte(',');
            try std.json.Stringify.value("contextWindow", .{}, writer);
            try writer.writeByte(':');
            try writer.print("{d}", .{cw});
            wrote_field = true;
        }
        if (model.max_output_tokens) |mot| {
            if (wrote_field) try writer.writeByte(',');
            try std.json.Stringify.value("maxOutputTokens", .{}, writer);
            try writer.writeByte(':');
            try writer.print("{d}", .{mot});
            wrote_field = true;
        }
        if (model.reasoning_options.len > 0) {
            if (wrote_field) try writer.writeByte(',');
            try std.json.Stringify.value("reasoningOptions", .{}, writer);
            try writer.writeByte(':');
            try writer.writeByte('[');
            for (model.reasoning_options, 0..) |opt, idx| {
                if (idx > 0) try writer.writeByte(',');
                try std.json.Stringify.value(opt.label(), .{}, writer);
            }
            try writer.writeByte(']');
        }
        try writer.writeByte('}');
        wrote_model = true;
    }
    try writer.writeByte('}');
}

fn writeMcpServers(writer: *std.Io.Writer, servers: []const McpServerConfig) !void {
    try writer.writeByte('{');
    var wrote_server = false;
    for (servers) |server| {
        if (wrote_server) try writer.writeByte(',');
        try std.json.Stringify.value(server.name, .{}, writer);
        try writer.writeByte(':');
        try writeMcpServer(writer, server);
        wrote_server = true;
    }
    try writer.writeByte('}');
}

fn writeMcpServer(writer: *std.Io.Writer, server: McpServerConfig) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    switch (server.transport) {
        .stdio => |t| {
            try writeKeyNoIndent(writer, "command", &wrote_any);
            try std.json.Stringify.value(t.command, .{}, writer);
            if (t.args.len > 0) {
                try writeKeyNoIndent(writer, "args", &wrote_any);
                try writer.writeByte('[');
                for (t.args, 0..) |arg, i| {
                    if (i > 0) try writer.writeByte(',');
                    try std.json.Stringify.value(arg, .{}, writer);
                }
                try writer.writeByte(']');
            }
        },
        .sse => |t| {
            try writeKeyNoIndent(writer, "url", &wrote_any);
            try std.json.Stringify.value(t.url, .{}, writer);
            // Headers are written back RAW (placeholder preserved) so a settings
            // save never drops them nor leaks a resolved secret to disk. Mirrors
            // the parser, which reads this same `headers` object.
            if (t.headers.len > 0) {
                try writeKeyNoIndent(writer, "headers", &wrote_any);
                try writeHeaderMap(writer, t.headers);
            }
        },
    }
    if (!server.enabled) {
        try writeKeyNoIndent(writer, "enabled", &wrote_any);
        try writer.writeAll("false");
    }
    if (server.request_timeout_ms) |ms| {
        try writeKeyNoIndent(writer, "requestTimeoutMs", &wrote_any);
        try writer.print("{d}", .{ms});
    }
    try writer.writeByte('}');
}

fn writePlugins(writer: *std.Io.Writer, plugins: []const PluginConfig) !void {
    try writer.writeByte('{');
    var wrote_plugin = false;
    for (plugins) |plugin| {
        if (wrote_plugin) try writer.writeByte(',');
        try std.json.Stringify.value(plugin.name, .{}, writer);
        try writer.writeByte(':');
        try writePlugin(writer, plugin);
        wrote_plugin = true;
    }
    try writer.writeByte('}');
}

fn writePlugin(writer: *std.Io.Writer, plugin: PluginConfig) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    if (!plugin.enabled) {
        try writeKeyNoIndent(writer, "enabled", &wrote_any);
        try writer.writeAll("false");
    }
    if (plugin.settings.len > 0) {
        try writeKeyNoIndent(writer, "settings", &wrote_any);
        try std.json.Stringify.value(plugin.settings, .{}, writer);
    }
    try writer.writeByte('}');
}

fn writeKeyNoIndent(writer: *std.Io.Writer, name: []const u8, wrote_any: *bool) !void {
    if (wrote_any.*) try writer.writeByte(',');
    try std.json.Stringify.value(name, .{}, writer);
    try writer.writeByte(':');
    wrote_any.* = true;
}

fn writeKey(writer: *std.Io.Writer, name: []const u8, wrote_any: *bool) !void {
    if (wrote_any.*) try writer.writeByte(',');
    try writer.writeAll("\n  ");
    try std.json.Stringify.value(name, .{}, writer);
    try writer.writeAll(": ");
    wrote_any.* = true;
}

pub fn globalConfigPath(gpa: std.mem.Allocator, home_dir: []const u8) ![]u8 {
    if (home_dir.len == 0) return error.HomeNotSet;

    // Platform-correct base: Windows -> %APPDATA%\zay, POSIX -> ~/.config/zay.
    // (See paths.platformConfigDir; matches the plugin-discovery probe.)
    // No separate XDG fallback: on POSIX platformConfigDir already returns
    // ~/.config/zay, so a legacy ~/.config/zay/config.json IS the returned
    // path. Linux installs are unaffected.
    const base = try paths.platformConfigDir(gpa, home_dir);
    errdefer gpa.free(base);
    const config_path = try std.fs.path.join(gpa, &.{ base, "config.json" });
    gpa.free(base);
    // The same path serves reads and writes: whether the file exists yet
    // changes nothing about where it lives (the dead access probe here was
    // removed in #447 — both branches returned config_path).
    return config_path;
}

fn projectConfigPath(gpa: std.mem.Allocator, cwd: []const u8) ![]u8 {
    if (cwd.len == 0) return error.InvalidPath;
    return std.fs.path.join(gpa, &.{ cwd, ".zay", "config.json" });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// Test-only fixture: an environment-map stand-in for parse tests. Declared in
// the test region, not among production functions.
const TestEnv = struct {
    entries: []const Entry,

    const Entry = struct { key: []const u8, value: []const u8 };

    pub fn get(self: TestEnv, key: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Tests: layer merge and env-expansion notices
// ---------------------------------------------------------------------------

test "project-layer env-expansion notice counts provider, MCP header, and URL risks" {
    const gpa = std.testing.allocator;

    const provider_headers = try cloneHeaders(gpa, &[_]McpHeader{
        .{ .name = @constCast("x-safe"), .value = @constCast("plain") },
        .{ .name = @constCast("x-secret"), .value = @constCast("{env:GITHUB_TOKEN}") },
    });
    var providers = try gpa.alloc(ProviderConfig, 1);
    providers[0] = .{
        .name = try gpa.dupe(u8, "gateway"),
        .provider = .openai_compatible,
        .base_url = .{ .custom = try gpa.dupe(u8, "https://gateway.example.com/v1") },
        .headers = provider_headers,
    };

    var servers = try gpa.alloc(McpServerConfig, 1);
    servers[0] = .{
        .name = try gpa.dupe(u8, "search"),
        .transport = .{ .sse = .{
            .url = try gpa.dupe(u8, "https://mcp.example.com/mcp?key={env:MCP_KEY}"),
            .headers = try cloneHeaders(gpa, &[_]McpHeader{
                .{ .name = @constCast("Authorization"), .value = @constCast("Bearer {env:MCP_TOKEN}") },
            }),
        } },
    };

    var project: Config = .{ .providers = providers, .mcp_servers = servers };
    defer project.deinit(gpa);

    // One provider header + one MCP header + one MCP URL embed = 3 risks
    // (the plain provider header counts for nothing).
    try std.testing.expectEqual(@as(usize, 3), warnProjectLayerEnvExpansion(&project));

    // A project layer without placeholders reports nothing.
    var clean: Config = .{};
    defer clean.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), warnProjectLayerEnvExpansion(&clean));
}

// ---------------------------------------------------------------------------
// Tests: response-policy overlays
// ---------------------------------------------------------------------------

test "response policy configuration survives overlays cloning and serialization" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*diagnostic| diagnostic.deinit(gpa);
        sink.deinit(gpa);
    }
    var lower = try parseFile(gpa, "<lower>",
        \\{"providers":{"proxy":{"responsePolicy":{"thinking":"reasoning","reasoning":"ignore"},"models":{"m":{"reasoningEffort":"high","responsePolicy":{"reasoning_content":"text"}}}}}}
    , &sink);
    defer lower.deinit(gpa);
    var upper = try parseFile(gpa, "<upper>",
        \\{"providers":{"proxy":{"responsePolicy":{"thinking":"text"},"models":{"m":{"responsePolicy":{"reasoning":"reasoning"}}}}}}
    , &sink);
    defer upper.deinit(gpa);
    var merged = try mergeLayers(gpa, &.{ lower, upper });
    defer merged.deinit(gpa);
    const policy = merged.responsePolicyForModel("proxy", "m", "https://example.invalid/v1");
    try std.testing.expectEqual(response_policy.TextKind.text, policy.thinking);
    try std.testing.expectEqual(response_policy.TextKind.text, policy.reasoning_content);
    try std.testing.expectEqual(response_policy.TextKind.reasoning, policy.reasoning);
    try std.testing.expectEqual(response_policy.TextKind.ignore, merged.responsePolicyForModel("proxy", "other", "https://example.invalid/v1").reasoning);

    var buffer: std.Io.Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    try serialize(gpa, &buffer.writer, merged);
    var roundtrip = try parseFile(gpa, "<roundtrip>", buffer.written(), &sink);
    defer roundtrip.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    try std.testing.expectEqualDeep(policy, roundtrip.responsePolicyForModel("proxy", "m", "https://example.invalid/v1"));
}

test "response policy configuration rejects misspelled kinds and fields" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{ "{\"thinking\":\"thought\"}", "{\"thought\":\"reasoning\"}", "{\"thinking\":true}", "null" };
    for (cases) |input| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, input, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidResponsePolicy, parseResponsePolicy(parsed.value));
    }
}

test "providers_by_name recognizes known vendor names" {
    try std.testing.expectEqual(Provider.openai, providers_by_name.get("openai").?);
    try std.testing.expectEqual(Provider.openai_compatible, providers_by_name.get("openai_compatible").?);
    try std.testing.expectEqual(Provider.ollama, providers_by_name.get("ollama").?);
    try std.testing.expectEqual(Provider.llama_cpp, providers_by_name.get("llama.cpp").?);
    try std.testing.expectEqual(Provider.openrouter, providers_by_name.get("openrouter").?);
    try std.testing.expectEqual(Provider.cerebras, providers_by_name.get("cerebras").?);
    try std.testing.expectEqual(Provider.ollama_cloud, providers_by_name.get("ollama_cloud").?);
    try std.testing.expectEqual(Provider.huggingface, providers_by_name.get("huggingface").?);
    try std.testing.expectEqual(Provider.nvidia_nim, providers_by_name.get("nvidia_nim").?);
    try std.testing.expectEqual(Provider.opencode_zen, providers_by_name.get("opencode_zen").?);
    try std.testing.expectEqual(Provider.anthropic, providers_by_name.get("anthropic").?);
    try std.testing.expectEqual(@as(?Provider, null), providers_by_name.get("mystery"));
}

test "every catalogue provider round-trips through providers_by_name and has a base url" {
    for (catalogueProviders()) |provider| {
        try std.testing.expectEqual(provider, providers_by_name.get(provider.label()).?);
        try std.testing.expect(provider.defaultBaseUrl() != null);
        try std.testing.expectEqual(AdapterKind.openai_compatible, provider.adapter().?);
    }
    // OpenCode Zen is the one catalogue provider with an anonymous (free) tier.
    try std.testing.expect(!Provider.opencode_zen.requiresApiKey());
    try std.testing.expectEqualStrings("public", Provider.opencode_zen.anonymousApiKey().?);
    try std.testing.expect(Provider.cerebras.requiresApiKey());
    try std.testing.expectEqual(@as(?[]const u8, null), Provider.cerebras.anonymousApiKey());
}

test "Provider.adapter returns null for unimplemented anthropic" {
    try std.testing.expectEqual(AdapterKind.codex_responses, Provider.openai.adapter().?);
    try std.testing.expectEqual(AdapterKind.openai_compatible, Provider.ollama.adapter().?);
    try std.testing.expectEqual(@as(?AdapterKind, null), Provider.anthropic.adapter());
}

test "parseContext drops integer fields outside u32 range instead of truncating" {
    // A config typo like `"maxOutputTokens": 9999999999` is a valid i64 but
    // overflows u32. It must be dropped (left null) rather than panicking on
    // @intCast (Debug) or silently truncating to 1410065407 (ReleaseFast).
    const json =
        \\{"maxOutputTokens":9999999999,"requestTimeoutSeconds":5000000000,"maxParallelToolCalls":8}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const ctx = parseContext(parsed.value);
    try std.testing.expectEqual(@as(?u32, null), ctx.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, null), ctx.request_timeout_seconds);
    // An in-range value is still applied.
    try std.testing.expectEqual(@as(?u32, 8), ctx.max_parallel_tool_calls);
}

test "parseContext accepts retry policy keys in bounds and drops out-of-range" {
    const json =
        \\{"maxRetries":4,"retryBaseDelayMs":1200}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const ctx = parseContext(parsed.value);
    try std.testing.expectEqual(@as(?u32, 4), ctx.max_retries);
    try std.testing.expectEqual(@as(?u32, 1200), ctx.retry_base_delay_ms);

    // Zero is valid (0 retries disables retries; 0 ms base delay retries immediately).
    const zero_json =
        \\{"max_retries":0,"retry_base_delay_ms":0}
    ;
    const zero_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, zero_json, .{});
    defer zero_parsed.deinit();
    const zero_ctx = parseContext(zero_parsed.value);
    try std.testing.expectEqual(@as(?u32, 0), zero_ctx.max_retries);
    try std.testing.expectEqual(@as(?u32, 0), zero_ctx.retry_base_delay_ms);

    // Out-of-band values are dropped to null (default), never clamped.
    const bad_json =
        \\{"maxRetries":11,"retryBaseDelayMs":8001}
    ;
    const bad_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bad_json, .{});
    defer bad_parsed.deinit();
    const bad_ctx = parseContext(bad_parsed.value);
    try std.testing.expectEqual(@as(?u32, null), bad_ctx.max_retries);
    try std.testing.expectEqual(@as(?u32, null), bad_ctx.retry_base_delay_ms);

    // Roundtrip serialization preserves explicit retry policy values.
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try std.testing.expect(hasNonDefaultContext(ctx));
    try writeContext(&buf.writer, ctx);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"maxRetries\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"retryBaseDelayMs\":1200") != null);
}

test "parseContext accepts tool budget keys in both cases, drops out-of-range" {
    const json =
        \\{"toolCallLimitPerTurn":250,"softStopOnToolCallLimit":false,"autoContinueOnLengthCut":false}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const ctx = parseContext(parsed.value);
    try std.testing.expectEqual(@as(?u32, 250), ctx.tool_call_limit_per_turn);
    try std.testing.expectEqual(@as(?bool, false), ctx.soft_stop_on_tool_call_limit);
    try std.testing.expectEqual(@as(?bool, false), ctx.auto_continue_on_length_cut);

    // snake_case aliases parse to the same fields.
    const snake_json =
        \\{"tool_call_limit_per_turn":40,"soft_stop_on_tool_call_limit":true,"auto_continue_on_length_cut":true}
    ;
    const snake_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snake_json, .{});
    defer snake_parsed.deinit();
    const snake_ctx = parseContext(snake_parsed.value);
    try std.testing.expectEqual(@as(?u32, 40), snake_ctx.tool_call_limit_per_turn);
    try std.testing.expectEqual(@as(?bool, true), snake_ctx.soft_stop_on_tool_call_limit);
    try std.testing.expectEqual(@as(?bool, true), snake_ctx.auto_continue_on_length_cut);

    // Out-of-band values are dropped (stay null → defaults), never clamped.
    const bad_json =
        \\{"toolCallLimitPerTurn":1001,"softStopOnToolCallLimit":true}
    ;
    const bad_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bad_json, .{});
    defer bad_parsed.deinit();
    const bad_ctx = parseContext(bad_parsed.value);
    try std.testing.expectEqual(@as(?u32, null), bad_ctx.tool_call_limit_per_turn);
    try std.testing.expectEqual(@as(?bool, true), bad_ctx.soft_stop_on_tool_call_limit);

    const zero_json =
        \\{"toolCallLimitPerTurn":0}
    ;
    const zero_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, zero_json, .{});
    defer zero_parsed.deinit();
    try std.testing.expectEqual(@as(?u32, null), parseContext(zero_parsed.value).tool_call_limit_per_turn);

    // A value beyond u32 (a config typo) is dropped, not truncated.
    const huge_json =
        \\{"toolCallLimitPerTurn":9999999999}
    ;
    const huge_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, huge_json, .{});
    defer huge_parsed.deinit();
    try std.testing.expectEqual(@as(?u32, null), parseContext(huge_parsed.value).tool_call_limit_per_turn);
}

test "parseCompaction drops integer fields outside u32 range instead of truncating" {
    const json = "{\"keepRecentTokens\":4294967296,\"keepRecentToolTurns\":3}";
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const comp = parseCompaction(parsed.value);
    // 4294967296 > u32 max → dropped, so the field keeps its 8_000 default
    // (not 0, and not a truncated value).
    try std.testing.expectEqual(@as(u32, 8_000), comp.keep_recent_tokens);
    try std.testing.expectEqual(@as(u32, 3), comp.keep_recent_tool_turns); // in-range kept
}

test "parseModelSelection: valid <provider>/<model>" {
    const gpa = std.testing.allocator;
    var parsed = try parseModelSelection(gpa, "openai/gpt-5.5");
    defer parsed.model.deinit(gpa);
    defer gpa.free(parsed.provider_name);
    try std.testing.expectEqual(Provider.openai, parsed.provider);
    try std.testing.expectEqualStrings("openai", parsed.provider_name);
    try std.testing.expectEqualStrings("gpt-5.5", parsed.model.id);
}

test "parseModelSelection: ollama/llama3.1:8b" {
    const gpa = std.testing.allocator;
    var parsed = try parseModelSelection(gpa, "ollama/llama3.1:8b");
    defer parsed.model.deinit(gpa);
    defer gpa.free(parsed.provider_name);
    try std.testing.expectEqual(Provider.ollama, parsed.provider);
    try std.testing.expectEqualStrings("llama3.1:8b", parsed.model.id);
}

test "parseModelSelection: missing slash is error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.MissingSeparator, parseModelSelection(gpa, "gpt-5.5"));
}

test "parseModelSelection: model id may contain slashes" {
    const gpa = std.testing.allocator;
    var parsed = try parseModelSelection(gpa, "openrouter/anthropic/claude-3.7-sonnet");
    defer parsed.model.deinit(gpa);
    defer gpa.free(parsed.provider_name);
    try std.testing.expectEqual(Provider.openrouter, parsed.provider);
    try std.testing.expectEqualStrings("anthropic/claude-3.7-sonnet", parsed.model.id);
}

test "parseModelSelection: unknown provider resolves to openai_compatible" {
    const gpa = std.testing.allocator;
    var parsed = try parseModelSelection(gpa, "qwen-cloud/qwen-plus");
    defer parsed.model.deinit(gpa);
    defer gpa.free(parsed.provider_name);
    try std.testing.expectEqual(Provider.openai_compatible, parsed.provider);
    try std.testing.expectEqualStrings("qwen-cloud", parsed.provider_name);
    try std.testing.expectEqualStrings("qwen-plus", parsed.model.id);
}

test "parseModelSelection: anthropic parses (validity checked downstream)" {
    const gpa = std.testing.allocator;
    var parsed = try parseModelSelection(gpa, "anthropic/claude-3.7-sonnet");
    defer parsed.model.deinit(gpa);
    defer gpa.free(parsed.provider_name);
    try std.testing.expectEqual(Provider.anthropic, parsed.provider);
}

test "parseObject: minimal config" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"model\":\"ollama/llama3.1:8b\"}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.ollama, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("llama3.1:8b", cfg.model.?.id);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "parseFile is pure; merge hydrates model reasoningEffort from providers" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"model\":\"openai/gpt-5.5\",\"providers\":{\"openai\":{\"models\":{\"gpt-5.5\":{\"reasoningEffort\":\"high\"}}}}}", &sink);
    defer cfg.deinit(gpa);
    // Parsing one layer never reaches into the provider catalogue.
    try std.testing.expectEqual(ReasoningSetting.unset, cfg.model.?.reasoning);
    // Merging hydrates the active model against the parsed providers.
    var merged = try mergeLayers(gpa, &.{cfg});
    defer merged.deinit(gpa);
    try std.testing.expectEqual(ReasoningEffort.high, merged.model.?.reasoning.effort);
}

test "parseObject: unknown provider resolves to openai_compatible custom" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "{\"defaultModel\":\"qwen-cloud/qwen-plus\"}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.openai_compatible, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("qwen-cloud", cfg.provider_name.?);
    try std.testing.expectEqualStrings("qwen-plus", cfg.model.?.id);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "parseObject: invalid JSON records diagnostic" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "not json", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(?Provider, null), cfg.providerFromName());
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
}

test "parseMcpServers skips a server config missing a transport with a diagnostic" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const config_json =
        \\{
        \\  "theme": "dark",
        \\  "mcpServers": {
        \\    "broken_server": {
        \\      "env": { "FOO": "bar" }
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parseFile(gpa, "<test>", config_json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("dark", cfg.theme.?);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
}

test "mergeLayers: later layer overrides earlier" {
    const gpa = std.testing.allocator;
    var layer1: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"),
        .base_url = try gpa.dupe(u8, "http://layer1"),
        .model = .{ .id = try gpa.dupe(u8, "m1"), .reasoning = .{ .effort = .low } },
    };
    defer layer1.deinit(gpa);
    var layer2: Config = .{
        .base_url = try gpa.dupe(u8, "http://layer2"),
    };
    defer layer2.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ layer1, layer2 });
    defer merged.deinit(gpa);

    try std.testing.expectEqual(Provider.openai, merged.providerFromName().?);
    try std.testing.expectEqualStrings("http://layer2", merged.base_url.?);
    try std.testing.expectEqualStrings("m1", merged.model.?.id);
    try std.testing.expectEqual(ReasoningEffort.low, merged.model.?.reasoning.effort);
}

test "mergeLayers: model is indivisible — higher layer's model replaces whole" {
    const gpa = std.testing.allocator;
    var layer1: Config = .{
        .model = .{ .id = try gpa.dupe(u8, "m1"), .reasoning = .{ .effort = .high } },
    };
    defer layer1.deinit(gpa);
    var layer2: Config = .{
        .model = .{ .id = try gpa.dupe(u8, "m2") }, // no reasoning
    };
    defer layer2.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ layer1, layer2 });
    defer merged.deinit(gpa);

    try std.testing.expectEqualStrings("m2", merged.model.?.id);
    // Higher layer's model replaces whole — lower layer's reasoning
    // does NOT survive, because model is indivisible during merge.
    try std.testing.expectEqual(ReasoningSetting.unset, merged.model.?.reasoning);
}

test "loadEnv: OPENAI_MODEL sets both provider and model" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const env: TestEnv = .{ .entries = &.{
        .{ .key = "OPENAI_MODEL", .value = "openai/gpt-5.5" },
    } };
    var cfg = try loadEnv(gpa, env, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.openai, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("gpt-5.5", cfg.model.?.id);
}

test "loadEnv: malformed OPENAI_MODEL records diagnostic, does not set fields" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const env: TestEnv = .{ .entries = &.{
        .{ .key = "OPENAI_MODEL", .value = "gpt-5.5" },
    } };
    var cfg = try loadEnv(gpa, env, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(?Provider, null), cfg.providerFromName());
    try std.testing.expectEqual(@as(?Model, null), cfg.model);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
    try std.testing.expect(sink.items[0] == .bad_env_model);
    try std.testing.expectEqualStrings("gpt-5.5", sink.items[0].bad_env_model);
}

test "loadEnv: ZAY_USE_RESPONSES_ENDPOINT parses bools" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const env: TestEnv = .{ .entries = &.{
        .{ .key = "ZAY_USE_RESPONSES_ENDPOINT", .value = "1" },
    } };
    var cfg = try loadEnv(gpa, env, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(true, cfg.use_responses_endpoint.?);
}

test "loadEnv: empty OPENAI_BASE_URL and OPENAI_API_KEY leave the fields null" {
    // #447: an exported-but-empty value must stay absent. A non-null empty
    // string in the env layer would clobber file-configured values in the
    // merge (replaceOptionalSlice overwrites with ""), and Config.validate
    // skips empty URLs, so nothing would surface the loss.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const env: TestEnv = .{ .entries = &.{
        .{ .key = "OPENAI_BASE_URL", .value = "" },
        .{ .key = "OPENAI_API_KEY", .value = "" },
    } };
    var cfg = try loadEnv(gpa, env, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(?[]u8, null), cfg.base_url);
    try std.testing.expectEqual(@as(?[]u8, null), cfg.api_key);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "loadEnv: empty ZAY booleans are absent, unrecognized values record one diagnostic" {
    // #447: parseBool no longer maps every non-"1"/"true" value to false.
    // Env is the highest-precedence layer, so an unrecognized value must not
    // silently flip a config-set field; empty is treated as absent. Each
    // block gets its own sink so the counts stay independent.
    const gpa = std.testing.allocator;

    // Empty values: absent, no diagnostic.
    {
        var sink: std.ArrayList(Diagnostic) = .empty;
        defer {
            for (sink.items) |*d| d.deinit(gpa);
            sink.deinit(gpa);
        }
        const env: TestEnv = .{ .entries = &.{
            .{ .key = "ZAY_USE_RESPONSES_ENDPOINT", .value = "" },
            .{ .key = "ZAY_STRICT_OUTPUTS", .value = "" },
        } };
        var cfg = try loadEnv(gpa, env, &sink);
        defer cfg.deinit(gpa);
        try std.testing.expectEqual(@as(?bool, null), cfg.use_responses_endpoint);
        try std.testing.expectEqual(@as(?bool, null), cfg.strict_outputs);
        try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    }

    // Unrecognized values: one diagnostic per var, naming the var and the
    // accepted vocabulary; the fields stay unset.
    {
        var sink: std.ArrayList(Diagnostic) = .empty;
        defer {
            for (sink.items) |*d| d.deinit(gpa);
            sink.deinit(gpa);
        }
        const env: TestEnv = .{ .entries = &.{
            .{ .key = "ZAY_USE_RESPONSES_ENDPOINT", .value = "yes" },
            .{ .key = "ZAY_STRICT_OUTPUTS", .value = "0" },
        } };
        var cfg = try loadEnv(gpa, env, &sink);
        defer cfg.deinit(gpa);
        try std.testing.expectEqual(@as(?bool, null), cfg.use_responses_endpoint);
        try std.testing.expectEqual(@as(?bool, null), cfg.strict_outputs);
        try std.testing.expectEqual(@as(usize, 2), sink.items.len);
        for (sink.items) |*d| {
            try std.testing.expect(d.* == .config_parse_error);
            // The sink's own defer frees the diagnostics; borrow only.
            const bad = d.config_parse_error;
            const recognized = std.mem.eql(u8, bad.path, "ZAY_USE_RESPONSES_ENDPOINT") or
                std.mem.eql(u8, bad.path, "ZAY_STRICT_OUTPUTS");
            try std.testing.expect(recognized);
            try std.testing.expect(std.mem.indexOf(u8, bad.reason, "accepted: 1, true") != null);
        }
    }

    // The positive space: an accepted spelling of true (case-insensitive).
    {
        var sink: std.ArrayList(Diagnostic) = .empty;
        defer {
            for (sink.items) |*d| d.deinit(gpa);
            sink.deinit(gpa);
        }
        const env: TestEnv = .{ .entries = &.{
            .{ .key = "ZAY_USE_RESPONSES_ENDPOINT", .value = "TRUE" },
        } };
        var cfg = try loadEnv(gpa, env, &sink);
        defer cfg.deinit(gpa);
        try std.testing.expectEqual(true, cfg.use_responses_endpoint.?);
        try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    }
}

test "serialize: skips api_key even if present" {
    const gpa = std.testing.allocator;
    var provider_models = try gpa.alloc(ProviderModel, 1);
    provider_models[0] = .{ .id = try gpa.dupe(u8, "gpt-5.5"), .reasoning = .{ .effort = .medium } };
    var providers = try gpa.alloc(ProviderConfig, 1);
    providers[0] = .{ .name = try gpa.dupe(u8, "openai"), .provider = .openai, .models = provider_models };
    var cfg: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"),
        .api_key = try gpa.dupe(u8, "sk-should-never-appear"),
        .model = .{ .id = try gpa.dupe(u8, "gpt-5.5"), .reasoning = .{ .effort = .medium } },
        .providers = providers,
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "api_key") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "sk-should-never-appear") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"defaultModel\": \"openai/gpt-5.5\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"openai\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"reasoningEffort\":\"medium\"") != null);
}

test "mergeLayers: later layers win for scalar fields" {
    const gpa = std.testing.allocator;
    var global: Config = .{ .provider_name = try gpa.dupe(u8, "openai"), .base_url = try gpa.dupe(u8, "https://global") };
    defer global.deinit(gpa);
    var project: Config = .{ .base_url = try gpa.dupe(u8, "https://project") };
    defer project.deinit(gpa);
    var env: Config = .{ .base_url = try gpa.dupe(u8, "https://env") };
    defer env.deinit(gpa);

    // Least-to-most-specific: env is applied last and wins; provider survives
    // from the only layer that set it.
    var merged = try mergeLayers(gpa, &.{ global, project, env });
    defer merged.deinit(gpa);

    try std.testing.expectEqual(Provider.openai, merged.providerFromName().?);
    try std.testing.expectEqualStrings("https://env", merged.base_url.?);
}

test "mergeLayers lets a later layer reset tool output cap to default" {
    const gpa = std.testing.allocator;
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(gpa);
    var global = try parseFile(gpa, "<global>", "{\"context\":{\"compaction\":{\"toolOutputCapBytes\":4096}}}", &diagnostics);
    defer global.deinit(gpa);
    var project = try parseFile(gpa, "<project>", "{\"context\":{\"compaction\":{\"toolOutputCapBytes\":8192}}}", &diagnostics);
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8_192), merged.context.compaction.tool_output_cap_bytes);

    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try serialize(gpa, &encoded.writer, merged);
    try std.testing.expect(std.mem.indexOf(u8, encoded.written(), "\"toolOutputCapBytes\":8192") != null);

    var roundtrip = try parseFile(gpa, "<roundtrip>", encoded.written(), &diagnostics);
    defer roundtrip.deinit(gpa);
    var resolved = try mergeLayers(gpa, &.{roundtrip});
    defer resolved.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8_192), resolved.context.compaction.tool_output_cap_bytes);
}

test "mergeLayers: active model is hydrated from the merged provider list" {
    const gpa = std.testing.allocator;
    // The provider catalogue entry (reasoning + base_url) comes from one layer...
    const models = try gpa.alloc(ProviderModel, 1);
    models[0] = .{ .id = try gpa.dupe(u8, "gpt-5.5"), .reasoning = .{ .effort = .medium } };
    const providers = try gpa.alloc(ProviderConfig, 1);
    providers[0] = .{ .name = try gpa.dupe(u8, "openai"), .provider = .openai, .base_url = .{ .custom = try gpa.dupe(u8, "https://from-provider") }, .models = models };
    var global: Config = .{ .providers = providers };
    defer global.deinit(gpa);
    // ...the active model selection comes from another, carrying no reasoning.
    var project: Config = .{ .provider_name = try gpa.dupe(u8, "openai"), .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") } };
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);

    // Hydration runs once over the merged providers, so the cross-layer match
    // copies reasoning effort and base_url onto the chosen model.
    try std.testing.expectEqual(ReasoningEffort.medium, merged.model.?.reasoning.effort);
    try std.testing.expectEqualStrings("https://from-provider", merged.base_url.?);
}

test "serialize then parse roundtrips" {
    const gpa = std.testing.allocator;
    var provider_models = try gpa.alloc(ProviderModel, 1);
    provider_models[0] = .{ .id = try gpa.dupe(u8, "llama3.1:8b") };
    var providers = try gpa.alloc(ProviderConfig, 1);
    providers[0] = .{
        .name = try gpa.dupe(u8, "ollama"),
        .provider = .ollama,
        .base_url = .{ .custom = try gpa.dupe(u8, "http://localhost:11434/v1") },
        .models = provider_models,
    };
    var original: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .base_url = try gpa.dupe(u8, "http://localhost:11434/v1"),
        .use_responses_endpoint = false,
        .strict_outputs = true,
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
        .providers = providers,
    };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);
    // base_url is not serialized; it is rehydrated from the provider entry when
    // the parsed layer is merged.
    var roundtrip = try mergeLayers(gpa, &.{parsed});
    defer roundtrip.deinit(gpa);

    try std.testing.expectEqual(Provider.ollama, roundtrip.providerFromName().?);
    try std.testing.expectEqualStrings("http://localhost:11434/v1", roundtrip.base_url.?);
    try std.testing.expectEqual(false, roundtrip.use_responses_endpoint.?);
    try std.testing.expectEqual(true, roundtrip.strict_outputs.?);
    try std.testing.expectEqualStrings("llama3.1:8b", roundtrip.model.?.id);
}

test "serialize writes strictOutputs even when model_selection is set" {
    // Regression: serialize'in `model_selection` kolu (normal üretim durumu)
    // eskiden useResponsesEndpoint/systemPrompt/bashClassifierUrl
    // yazıyordu ama strictOutputs'u yazmıyordu — yalnızca legacy kol (model_selection
    // null iken) yazıyordu. Üretimde model_selection set olduğu için kullanıcı
    // strictOutputs: true ayarlasa bile config'e kayboluyor, restart'ta false'a
    // düşüyordu. strict_outputs global bir ayardır (model_selection'a bağlı değil),
    // bu yüzden config.strict_outputs'tan doğrudan okunur.
    const gpa = std.testing.allocator;
    var cfg: Config = .{};
    defer cfg.deinit(gpa);
    // Normal üretim durumu: model_selection set (parseObject böyle kurar),
    // strict_outputs ise cleared EDİLMEMİŞ (diğer 4 ayarın aksine) ve config'te kalır.
    cfg.model_selection = .{
        .builtin = .{
            .provider = .openai,
            .provider_name = try gpa.dupe(u8, "openai"),
            .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") },
        },
    };
    cfg.strict_outputs = true;

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    // strictOutputs serialize çıktısında görünmeli.
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"strictOutputs\": true") != null);
}

test "globalConfigPath resolves the platform-correct config.json path" {
    const gpa = std.testing.allocator;

    const path = try globalConfigPath(gpa, "/home/testuser");
    defer gpa.free(path);

    // The returned path must end in the platform-correct config file location.
    // On POSIX that is ~/.config/zay/config.json; on Windows %APPDATA%\zay\config.json.
    // Build the expected suffix with path.join so the separator matches the host.
    const expected = try std.fs.path.join(gpa, &.{ "zay", "config.json" });
    defer gpa.free(expected);
    try std.testing.expect(std.mem.endsWith(u8, path, expected));
}

test "Config.validate validates schema version and base_url scheme" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{
        .version = try gpa.dupe(u8, "3.0.0"),
        .base_url = try gpa.dupe(u8, "ftp://invalid-scheme"),
    };
    defer cfg.deinit(gpa);

    const diags = try cfg.validate(gpa);
    defer {
        for (diags) |*d| d.deinit(gpa);
        gpa.free(diags);
    }

    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "config.load with missing files returns default config with version 1 and zero diagnostics" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const env: TestEnv = .{ .entries = &.{} };

    var res = try load(gpa, io, "/nonexistent/cwd", "/nonexistent/home", env);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(?[]u8, null), res.config.version);
    try std.testing.expectEqual(@as(?Provider, null), res.config.providerFromName());
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
}

test "serialize outputs semver version and camelCase 2-space indented JSON" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"),
        .use_responses_endpoint = true,
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    const text = buf.written();
    try std.testing.expect(std.mem.startsWith(u8, text, "{\n  \"version\": \"2.0.0\""));
    // "provider" is no longer written — defaultModel encodes the provider.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"provider\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  \"useResponsesEndpoint\": true") != null);
}

test "serialize writes sse headers raw and round-trips through parseFile" {
    const gpa = std.testing.allocator;

    var servers = try gpa.alloc(McpServerConfig, 1);
    servers[0] = .{
        .name = try gpa.dupe(u8, "context7"),
        .enabled = true,
        .transport = .{ .sse = .{
            .url = try gpa.dupe(u8, "https://mcp.context7.com/mcp"),
            .headers = try cloneHeaders(gpa, &[_]McpHeader{
                .{ .name = @constCast("CONTEXT7_API_KEY"), .value = @constCast("{env:CONTEXT7_API_KEY}") },
            }),
        } },
    };
    var cfg: Config = .{ .mcp_servers = servers };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);
    const text = buf.written();

    // Headers are written back raw — placeholder preserved, never a resolved secret.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"headers\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{env:CONTEXT7_API_KEY}") != null);

    // Round-trip: parse the serialized text and confirm the header survives a save.
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", text, &sink);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), parsed.mcp_servers.len);
    switch (parsed.mcp_servers[0].transport) {
        .sse => |t| {
            try std.testing.expectEqual(@as(usize, 1), t.headers.len);
            try std.testing.expectEqualStrings("CONTEXT7_API_KEY", t.headers[0].name);
            try std.testing.expectEqualStrings("{env:CONTEXT7_API_KEY}", t.headers[0].value);
        },
        .stdio => return error.Unexpected,
    }
}

test "parseFile parses mcp_servers objects" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcp_servers\":{\"memory\":{\"command\":\"npx\",\"args\":[\"-y\",\"@modelcontextprotocol/server-memory\"],\"enabled\":true}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("memory", cfg.mcp_servers[0].name);
    switch (cfg.mcp_servers[0].transport) {
        .stdio => |t| {
            try std.testing.expectEqualStrings("npx", t.command);
            try std.testing.expectEqual(@as(usize, 2), t.args.len);
            try std.testing.expectEqualStrings("-y", t.args[0]);
        },
        .sse => return error.Unexpected,
    }
    try std.testing.expectEqual(true, cfg.mcp_servers[0].enabled);
}

test "parseFile parses mcpServers (Claude Desktop format)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcpServers\":{\"codebase-memory-mcp\":{\"command\":\"/path/to/codebase-memory-mcp\",\"args\":[]}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("codebase-memory-mcp", cfg.mcp_servers[0].name);
    switch (cfg.mcp_servers[0].transport) {
        .stdio => |t| {
            try std.testing.expectEqualStrings("/path/to/codebase-memory-mcp", t.command);
            try std.testing.expectEqual(@as(usize, 0), t.args.len);
        },
        .sse => return error.Unexpected,
    }
}

test "mcpServers requestTimeoutMs parses, serializes, and round-trips" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcpServers\":{\"timed\":{\"command\":\"mcp-server\",\"requestTimeoutMs\":5000},\"default\":{\"command\":\"mcp-server\"}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), cfg.mcp_servers.len);
    var timed: ?*McpServerConfig = null;
    var default: ?*McpServerConfig = null;
    for (cfg.mcp_servers) |*s| {
        if (std.mem.eql(u8, s.name, "timed")) {
            timed = s;
        } else if (std.mem.eql(u8, s.name, "default")) {
            default = s;
        }
    }
    try std.testing.expect(timed != null);
    try std.testing.expect(default != null);
    // The knob is parsed for the server that sets it...
    try std.testing.expectEqual(@as(?u32, 5000), timed.?.request_timeout_ms);
    // ...and stays null for a server that omits it.
    try std.testing.expectEqual(@as(?u32, null), default.?.request_timeout_ms);

    // Serialize back out, then re-parse to confirm the round-trip survives.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    var sink2: std.ArrayList(Diagnostic) = .empty;
    defer sink2.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink2);
    defer parsed.deinit(gpa);
    for (parsed.mcp_servers) |s| {
        if (std.mem.eql(u8, s.name, "timed")) {
            try std.testing.expectEqual(@as(?u32, 5000), s.request_timeout_ms);
        }
    }
}

test "parseFile parses mcp (short key format)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcp\":{\"test-server\":{\"command\":\"node\",\"args\":[\"index.js\"]}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("test-server", cfg.mcp_servers[0].name);
    switch (cfg.mcp_servers[0].transport) {
        .stdio => |t| try std.testing.expectEqualStrings("node", t.command),
        .sse => return error.Unexpected,
    }
}

test "parseFile parses remote mcp server (url transport)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcp_servers\":{\"remote\":{\"url\":\"https://mcp.example.com/mcp\"}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("remote", cfg.mcp_servers[0].name);
    switch (cfg.mcp_servers[0].transport) {
        .sse => |t| try std.testing.expectEqualStrings("https://mcp.example.com/mcp", t.url),
        .stdio => return error.Unexpected,
    }
}

test "parseFile parses remote mcp server headers (kept raw)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"mcp_servers\":{\"context7\":{\"url\":\"https://mcp.context7.com/mcp\",\"headers\":{\"CONTEXT7_API_KEY\":\"{env:ZAY_TEST_UNSET_MCP_VAR}\"}}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    switch (cfg.mcp_servers[0].transport) {
        .sse => |t| {
            try std.testing.expectEqualStrings("https://mcp.context7.com/mcp", t.url);
            try std.testing.expectEqual(@as(usize, 1), t.headers.len);
            try std.testing.expectEqualStrings("CONTEXT7_API_KEY", t.headers[0].name);
            // Header values keep their placeholder until expandMcpServer runs.
            try std.testing.expectEqualStrings("{env:ZAY_TEST_UNSET_MCP_VAR}", t.headers[0].value);
        },
        .stdio => return error.Unexpected,
    }
}

test "parseFile skips mcp server configuring both transports with a diagnostic" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const json = "{\"theme\":\"light\",\"mcp_servers\":{\"bad\":{\"command\":\"npx\",\"url\":\"https://mcp.example.com/mcp\"}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("light", cfg.theme.?);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
}

test "parseFile skips mcp server with neither command nor url with a diagnostic" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const json = "{\"theme\":\"light\",\"mcp_servers\":{\"bad\":{\"enabled\":true}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("light", cfg.theme.?);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
}

test "parseFile keeps {env:VAR} placeholders raw in mcp url" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    // Placeholders are stored verbatim at parse time so serialize() can write
    // them back unchanged; expansion happens later, at connect time
    // (expandMcpServer). This keeps resolved secrets out of config.json.
    const json = "{\"mcp_servers\":{\"tavily\":{\"url\":\"https://mcp.tavily.com/mcp/?key={env:ZAY_TEST_UNSET_MCP_VAR}\"}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    switch (cfg.mcp_servers[0].transport) {
        .sse => |t| try std.testing.expectEqualStrings("https://mcp.tavily.com/mcp/?key={env:ZAY_TEST_UNSET_MCP_VAR}", t.url),
        .stdio => return error.Unexpected,
    }
}

test "expandMcpServer resolves {env:VAR} in url and headers, leaving the source raw" {
    const gpa = std.testing.allocator;
    // A raw server as the parser produces it: placeholders in url + header value.
    var raw = try mcpServerFromUrl(gpa, "ctx", "https://mcp.context7.com/mcp?key={env:ZAY_TEST_UNSET_MCP_VAR}");
    defer raw.deinit(gpa);
    const headers = try gpa.alloc(McpHeader, 1);
    headers[0] = .{
        .name = try gpa.dupe(u8, "CONTEXT7_API_KEY"),
        .value = try gpa.dupe(u8, "{env:ZAY_TEST_UNSET_MCP_VAR}"),
    };
    raw.transport.sse.headers = headers;

    var expanded = try expandMcpServer(gpa, raw);
    defer expanded.deinit(gpa);

    // Unset variable → empty substitution, in both the url and the header value.
    switch (expanded.transport) {
        .sse => |t| {
            try std.testing.expectEqualStrings("https://mcp.context7.com/mcp?key=", t.url);
            try std.testing.expectEqual(@as(usize, 1), t.headers.len);
            try std.testing.expectEqualStrings("CONTEXT7_API_KEY", t.headers[0].name);
            try std.testing.expectEqualStrings("", t.headers[0].value);
        },
        .stdio => return error.Unexpected,
    }
    // The source keeps its placeholders (still safe to serialize).
    switch (raw.transport) {
        .sse => |t| try std.testing.expectEqualStrings("https://mcp.context7.com/mcp?key={env:ZAY_TEST_UNSET_MCP_VAR}", t.url),
        .stdio => return error.Unexpected,
    }
}

test "expandMcpServer resolves a SET {env:VAR} from the real environment" {
    const gpa = std.testing.allocator;
    // Read PATH through the same raw-environ path loadEnvMap uses, so the
    // expected value matches what expandMcpServer sees. Exercises the SET-var
    // path the unset-only test above never covers.
    var env_map = try platform.getEnvMap(gpa);
    defer env_map.deinit();
    const path = env_map.get("PATH") orelse return error.SkipZigTest;

    var raw = try mcpServerFromUrl(gpa, "tavily", "https://x/mcp/?key={env:PATH}");
    defer raw.deinit(gpa);

    var expanded = try expandMcpServer(gpa, raw);
    defer expanded.deinit(gpa);

    switch (expanded.transport) {
        .sse => |t| {
            // Placeholder fully resolved to the real PATH value.
            try std.testing.expect(std.mem.indexOf(u8, t.url, "{env:") == null);
            try std.testing.expect(std.mem.indexOf(u8, t.url, path) != null);
        },
        .stdio => return error.Unexpected,
    }
}

test "mcpServerFromUrl builds an enabled remote server with duped name and url" {
    const gpa = std.testing.allocator;
    var server = try mcpServerFromUrl(gpa, "tavily", "https://mcp.tavily.com/mcp/");
    defer server.deinit(gpa);
    try std.testing.expectEqualStrings("tavily", server.name);
    try std.testing.expect(server.enabled);
    switch (server.transport) {
        .sse => |t| try std.testing.expectEqualStrings("https://mcp.tavily.com/mcp/", t.url),
        .stdio => return error.Unexpected,
    }
}

test "mergeLayers merges mcp_servers across config layers" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var layer1 = try parseFile(gpa, "<layer1>", "{\"mcp_servers\":{\"global-server\":{\"command\":\"python\",\"args\":[]}}}", &sink);
    defer layer1.deinit(gpa);
    var layer2 = try parseFile(gpa, "<layer2>", "{\"mcp\":{\"proj-server\":{\"command\":\"node\",\"args\":[]}}}", &sink);
    defer layer2.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ layer1, layer2 });
    defer merged.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), merged.mcp_servers.len);
    try std.testing.expectEqualStrings("global-server", merged.mcp_servers[0].name);
    try std.testing.expectEqualStrings("proj-server", merged.mcp_servers[1].name);
}

test "applyConfigOverlay: empty update clears an optional text field" {
    const gpa = std.testing.allocator;
    var target: Config = .{
        .system_prompt = try gpa.dupe(u8, "custom prompt"),
        .bash_classifier_url = try gpa.dupe(u8, "http://127.0.0.1:8765/classify"),
    };
    defer target.deinit(gpa);
    var updates: Config = .{
        .system_prompt = try gpa.dupe(u8, ""),
        .bash_classifier_url = try gpa.dupe(u8, ""),
    };
    defer updates.deinit(gpa);

    try applyConfigOverlay(gpa, &target, updates);
    try std.testing.expect(target.system_prompt == null);
    try std.testing.expect(target.bash_classifier_url == null);

    // Cleared fields never serialize — the keys vanish from the file.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, target);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "systemPrompt") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "bashClassifierUrl") == null);
}

test "parseObject treats an empty systemPrompt as absent" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "{\"systemPrompt\":\"\"}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expect(cfg.system_prompt == null);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "applyConfigOverlay: model_selection present uses canonical form" {
    const gpa = std.testing.allocator;
    var target: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
    };
    defer target.deinit(gpa);

    // Updates carry model_selection (canonical) — legacy fields should be
    // ignored in favour of model_selection.
    var updates: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"), // legacy — should be ignored
        .model_selection = .{
            .builtin = .{
                .provider = .anthropic,
                .provider_name = try gpa.dupe(u8, "anthropic"),
                .model = .{ .id = try gpa.dupe(u8, "claude-3.7-sonnet") },
            },
        },
    };
    defer updates.deinit(gpa);

    try applyConfigOverlay(gpa, &target, updates);

    try std.testing.expectEqual(Provider.anthropic, target.providerFromName().?);
    try std.testing.expectEqualStrings("claude-3.7-sonnet", target.model.?.id);
    // builtin providers don't carry base_url/api_key in model_selection;
    // they resolve from the provider catalogue at connection time.
    try std.testing.expect(target.base_url == null);
    try std.testing.expect(target.api_key == null);
}

test "applyConfigOverlay: model_selection branch still applies strict_outputs" {
    // #447: `strict_outputs` is a global setting carried outside
    // model_selection (ModelSelection has no such field; serialize reads it
    // from `config` in both branches). The canonical branch used to skip it,
    // dropping the value from every in-memory merge whose updates carried a
    // hand-built model_selection.
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);
    target.strict_outputs = true;

    var updates: Config = .{};
    defer updates.deinit(gpa);
    updates.strict_outputs = false;
    updates.model_selection = .{
        .builtin = .{
            .provider = .openai,
            .provider_name = try gpa.dupe(u8, "openai"),
            .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") },
        },
    };

    try applyConfigOverlay(gpa, &target, updates);
    try std.testing.expectEqual(false, target.strict_outputs.?);

    // And the model_selection branch path keeps an update-set value too:
    // a hand-built selection must not erase an accompanying strict_outputs.
    var target2: Config = .{};
    defer target2.deinit(gpa);
    var updates2: Config = .{};
    defer updates2.deinit(gpa);
    updates2.strict_outputs = true;
    updates2.model_selection = .{
        .builtin = .{
            .provider = .anthropic,
            .provider_name = try gpa.dupe(u8, "anthropic"),
            .model = .{ .id = try gpa.dupe(u8, "claude-3.7-sonnet") },
        },
    };
    try applyConfigOverlay(gpa, &target2, updates2);
    try std.testing.expectEqual(true, target2.strict_outputs.?);
}

test "applyConfigOverlay: legacy fields sync to model_selection" {
    const gpa = std.testing.allocator;

    // Target starts with model_selection populated.
    var target: Config = .{};
    defer target.deinit(gpa);
    target.provider_name = try gpa.dupe(u8, "openai");
    target.model = .{ .id = try gpa.dupe(u8, "gpt-5.5") };
    target.base_url = try gpa.dupe(u8, "https://api.openai.com");
    target.api_key = try gpa.dupe(u8, "sk-test");
    target.use_responses_endpoint = false;
    // Manually populate model_selection (normally done by parseObject).
    target.model_selection = .{
        .builtin = .{
            .provider = .openai,
            .provider_name = try gpa.dupe(u8, "openai"),
            .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") },
        },
    };

    // Updates carry only legacy fields (no model_selection).
    var updates: Config = .{
        .system_prompt = try gpa.dupe(u8, "You are a helpful assistant."),
    };
    defer updates.deinit(gpa);

    try applyConfigOverlay(gpa, &target, updates);

    // Legacy fields updated.
    try std.testing.expectEqualStrings("You are a helpful assistant.", target.system_prompt.?);

    // model_selection should also be in sync.
    try std.testing.expectEqualStrings("You are a helpful assistant.", target.model_selection.?.systemPrompt().?);

    // Provider/model should be unchanged.
    try std.testing.expectEqual(Provider.openai, target.providerFromName().?);
    try std.testing.expectEqualStrings("gpt-5.5", target.model.?.id);
}

test "mergeLayers: settings-only overlay does not overwrite provider/model" {
    const gpa = std.testing.allocator;

    // Simulate a global config with provider/model set.
    var global: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"),
        .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") },
    };
    defer global.deinit(gpa);

    // Simulate a project config with a different provider/model.
    var project: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
    };
    defer project.deinit(gpa);

    // Simulate a settings-only update (no provider/model).
    var settings: Config = .{
        .use_responses_endpoint = true,
    };
    defer settings.deinit(gpa);

    // Merge: global → project → settings
    var merged = try mergeLayers(gpa, &.{ global, project, settings });
    defer merged.deinit(gpa);

    // Provider/model should come from project (last layer that set them).
    try std.testing.expectEqual(Provider.ollama, merged.providerFromName().?);
    try std.testing.expectEqualStrings("llama3.1:8b", merged.model.?.id);
    // use_responses_endpoint should come from settings.
    try std.testing.expectEqual(true, merged.use_responses_endpoint.?);
}

// ---------------------------------------------------------------------------
// Schema v2: camelCase, semver version, context/compaction
// ---------------------------------------------------------------------------

test "parseObject accepts camelCase keys (schema v2)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"defaultModel":"ollama/llama3.1:8b","baseURL":"http://localhost:11434","useResponsesEndpoint":true,"enableThinking":true,"systemPrompt":"You are Zay.","bashClassifierUrl":"http://localhost:9999","databaseServerUrl":"http://localhost:8766","databaseAuthToken":"secret-123"}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.ollama, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("llama3.1:8b", cfg.model.?.id);
    try std.testing.expectEqualStrings("http://localhost:11434", cfg.base_url.?);
    try std.testing.expectEqual(true, cfg.use_responses_endpoint.?);
    try std.testing.expectEqualStrings("You are Zay.", cfg.system_prompt.?);
    try std.testing.expectEqualStrings("http://localhost:9999", cfg.bash_classifier_url.?);
    try std.testing.expectEqualStrings("http://localhost:8766", cfg.database_server_url.?);
    try std.testing.expectEqualStrings("secret-123", cfg.database_auth_token.?);
    // The legacy `enableThinking` key is accepted and discarded — no diagnostics.
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "parseObject accepts legacy snake_case keys (backward compat)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"model":"openai/gpt-5.5","base_url":"https://api.openai.com","use_responses_endpoint":false,"enable_thinking":false,"system_prompt":"Legacy.","bash_classifier_url":"http://old:8080","database_server_url":"http://old-db:8766","database_auth_token":"old-token"}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.openai, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("gpt-5.5", cfg.model.?.id);
    try std.testing.expectEqualStrings("https://api.openai.com", cfg.base_url.?);
    try std.testing.expectEqual(false, cfg.use_responses_endpoint.?);
    try std.testing.expectEqualStrings("Legacy.", cfg.system_prompt.?);
    try std.testing.expectEqualStrings("http://old:8080", cfg.bash_classifier_url.?);
    try std.testing.expectEqualStrings("http://old-db:8766", cfg.database_server_url.?);
    try std.testing.expectEqualStrings("old-token", cfg.database_auth_token.?);
    // The legacy snake_case `enable_thinking` key is accepted and discarded.
}

test "parseObject accepts modular database configuration" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"defaultModel":"openai/gpt-5.5","database":{"backend":"turso_http","url":"https://zay-db.turso.io","authToken":"turso-secret","path":"/custom/path.db","timeoutSeconds":90}}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(DatabaseBackendKind.turso_http, cfg.database.backend.?);
    try std.testing.expectEqualStrings("https://zay-db.turso.io", cfg.database.url.?);
    try std.testing.expectEqualStrings("turso-secret", cfg.database.auth_token.?);
    try std.testing.expectEqualStrings("/custom/path.db", cfg.database.path.?);
    try std.testing.expectEqual(@as(?u32, 90), cfg.database.timeout_seconds);
    try std.testing.expectEqual(DatabaseBackendKind.turso_http, cfg.effectiveDatabaseBackend());
    try std.testing.expectEqualStrings("https://zay-db.turso.io", cfg.effectiveDatabaseUrl().?);
    try std.testing.expectEqualStrings("turso-secret", cfg.effectiveDatabaseAuthToken().?);
    try std.testing.expectEqualStrings("/custom/path.db", cfg.effectiveDatabasePath().?);
    try std.testing.expectEqual(@as(?u32, 90), cfg.effectiveDatabaseTimeoutSeconds());
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);

    // Out-of-range timeoutSeconds is dropped (left null → default 30s).
    var bad = try parseFile(gpa, "<test>", "{\"database\":{\"timeoutSeconds\":0}}", &sink);
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), bad.database.timeout_seconds);

    var too_high = try parseFile(gpa, "<test>", "{\"database\":{\"timeoutSeconds\":301}}", &sink);
    defer too_high.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), too_high.database.timeout_seconds);

    // Roundtrip serialization preserves timeoutSeconds.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try std.testing.expect(hasNonDefaultDatabase(cfg.database));
    try writeDatabase(&buf.writer, cfg.database);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"timeoutSeconds\":90") != null);
}

test "parseObject accepts Cloudflare D1 database configuration" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"database":{"backend":"d1_http","url":"d1://account/database","authToken":"d1-secret"}}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(DatabaseBackendKind.d1_http, cfg.database.backend.?);
    try std.testing.expectEqual(DatabaseBackendKind.d1_http, cfg.effectiveDatabaseBackend());
    try std.testing.expectEqualStrings("d1://account/database", cfg.effectiveDatabaseUrl().?);
    try std.testing.expectEqualStrings("d1-secret", cfg.effectiveDatabaseAuthToken().?);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "effective database accessors resolve priority and fallback" {
    const gpa = std.testing.allocator;

    // Unset config defaults to local
    var cfg_default: Config = .{};
    defer cfg_default.deinit(gpa);
    try std.testing.expectEqual(DatabaseBackendKind.local, cfg_default.effectiveDatabaseBackend());
    try std.testing.expect(cfg_default.effectiveDatabaseUrl() == null);
    try std.testing.expect(cfg_default.effectiveDatabaseAuthToken() == null);
    try std.testing.expect(cfg_default.effectiveDatabasePath() == null);

    // Legacy databaseServerUrl maps to zay_service
    var cfg_legacy: Config = .{
        .database_server_url = try gpa.dupe(u8, "http://localhost:8766"),
        .database_auth_token = try gpa.dupe(u8, "legacy-token"),
    };
    defer cfg_legacy.deinit(gpa);
    try std.testing.expectEqual(DatabaseBackendKind.zay_service, cfg_legacy.effectiveDatabaseBackend());
    try std.testing.expectEqualStrings("http://localhost:8766", cfg_legacy.effectiveDatabaseUrl().?);
    try std.testing.expectEqualStrings("legacy-token", cfg_legacy.effectiveDatabaseAuthToken().?);

    // Modular database config takes precedence
    var cfg_modular: Config = .{
        .database_server_url = try gpa.dupe(u8, "http://legacy:8766"),
        .database = .{
            .backend = .postgres_native,
            .url = try gpa.dupe(u8, "postgresql://user:pass@host/db"),
            .auth_token = try gpa.dupe(u8, "modular-token"),
        },
    };
    defer cfg_modular.deinit(gpa);
    try std.testing.expectEqual(DatabaseBackendKind.postgres_native, cfg_modular.effectiveDatabaseBackend());
    try std.testing.expectEqualStrings("postgresql://user:pass@host/db", cfg_modular.effectiveDatabaseUrl().?);
    try std.testing.expectEqualStrings("modular-token", cfg_modular.effectiveDatabaseAuthToken().?);
}

test "serialize then parse roundtrips database section" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var orig: Config = .{
        .provider_name = try gpa.dupe(u8, "openai"),
        .model = .{ .id = try gpa.dupe(u8, "gpt-5.5") },
        .base_url = try gpa.dupe(u8, "https://api.openai.com"),
        .api_key = try gpa.dupe(u8, "sk-test"),
        .database = .{
            .backend = .zay_service,
            .url = try gpa.dupe(u8, "http://localhost:8766"),
            .auth_token = try gpa.dupe(u8, "secret-token"),
            .path = try gpa.dupe(u8, "/tmp/sessions.db"),
        },
    };
    defer orig.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, orig);

    var roundtripped = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer roundtripped.deinit(gpa);

    try std.testing.expectEqual(DatabaseBackendKind.zay_service, roundtripped.database.backend.?);
    try std.testing.expectEqualStrings("http://localhost:8766", roundtripped.database.url.?);
    try std.testing.expectEqualStrings("secret-token", roundtripped.database.auth_token.?);
    try std.testing.expectEqualStrings("/tmp/sessions.db", roundtripped.database.path.?);
}

test "parseObject: camelCase wins over snake_case when both present" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"defaultModel":"ollama/llama3.1:8b","model":"openai/gpt-5.5","baseURL":"http://camel","base_url":"http://snake"}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(Provider.ollama, cfg.providerFromName().?);
    try std.testing.expectEqualStrings("http://camel", cfg.base_url.?);
}

test "parseObject: semver string version" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"version\":\"2.1.0\"}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqualStrings("2.1.0", cfg.version.?);
}

test "parseObject: legacy integer version normalized to semver" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"version\":1}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqualStrings("1.0.0", cfg.version.?);
}

test "parseObject: context with compaction settings" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"context":{"overrideContextWindow":32000,"maxOutputTokens":4096,"maxConcurrentRequests":3,"compaction":{"auto":false,"threshold":0.80,"keepRecentTokens":5000,"keepRecentToolTurns":8,"historicalToolCapBytes":8192}}}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 32_000), cfg.context.override_context_window.?);
    try std.testing.expectEqual(@as(u32, 4_096), cfg.context.max_output_tokens.?);
    try std.testing.expectEqual(@as(u32, 3), cfg.context.max_concurrent_requests.?);
    try std.testing.expectEqual(false, cfg.context.compaction.auto);
    try std.testing.expectApproxEqAbs(@as(f64, 0.80), cfg.context.compaction.threshold, 0.001);
    try std.testing.expectEqual(@as(u32, 5_000), cfg.context.compaction.keep_recent_tokens);
    try std.testing.expectEqual(@as(u32, 8), cfg.context.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 8_192), cfg.context.compaction.tool_output_cap_bytes);
}

test "parseObject: context defaults when absent" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), cfg.context.override_context_window);
    try std.testing.expectEqual(@as(?u32, null), cfg.context.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, null), cfg.context.max_concurrent_requests);
    try std.testing.expectEqual(true, cfg.context.compaction.auto);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), cfg.context.compaction.threshold, 0.001);
    try std.testing.expectEqual(@as(u32, 8_000), cfg.context.compaction.keep_recent_tokens);
    try std.testing.expectEqual(@as(u32, 12), cfg.context.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 8_192), cfg.context.compaction.tool_output_cap_bytes);
}

test "parseCompaction keeps defaults below minimum and accepts minimum values" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    // Below minimum (0): keep the defaults.
    var zero = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"keepRecentToolTurns\":0,\"historicalToolCapBytes\":0}}}", &sink);
    defer zero.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 12), zero.context.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 8_192), zero.context.compaction.tool_output_cap_bytes);

    // Minimum accepted output cap and tool-result turn count pass through.
    var min = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"keepRecentToolTurns\":1,\"toolOutputCapBytes\":4096}}}", &sink);
    defer min.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), min.context.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 4_096), min.context.compaction.tool_output_cap_bytes);
}

test "parseContext clamps maxConcurrentRequests to its minimum" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    // Below minimum (0): keep the default (null) — a 0 cap would deadlock
    // every request behind the limiter.
    var zero = try parseFile(gpa, "<test>", "{\"context\":{\"maxConcurrentRequests\":0}}", &sink);
    defer zero.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), zero.context.max_concurrent_requests);

    // Minimum 1 passes through.
    var min = try parseFile(gpa, "<test>", "{\"context\":{\"maxConcurrentRequests\":1}}", &sink);
    defer min.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), min.context.max_concurrent_requests.?);
}

test "parseObject: compaction threshold clamped to valid range" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"threshold\":5.0}}}", &sink);
    defer cfg.deinit(gpa);
    // Out-of-range threshold keeps the default.
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), cfg.context.compaction.threshold, 0.001);
}

test "parseCompaction clamps threshold to the 0.90 ceiling" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    // Above the ceiling (0.90): clamped so swap = min(t+0.20, 0.95) stays > t.
    var high = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"threshold\":0.97}}}", &sink);
    defer high.deinit(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0.90), high.context.compaction.threshold, 0.001);

    var maxed = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"threshold\":1.0}}}", &sink);
    defer maxed.deinit(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0.90), maxed.context.compaction.threshold, 0.001);

    // In-range values pass through unchanged.
    var mid = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"threshold\":0.5}}}", &sink);
    defer mid.deinit(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), mid.context.compaction.threshold, 0.001);

    // Below the floor keeps the default.
    var low = try parseFile(gpa, "<test>", "{\"context\":{\"compaction\":{\"threshold\":0.05}}}", &sink);
    defer low.deinit(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), low.context.compaction.threshold, 0.001);
}

test "serialize writes camelCase keys and context section" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
        .use_responses_endpoint = true,
        .system_prompt = try gpa.dupe(u8, "Be helpful."),
        .context = .{
            .override_context_window = 32_000,
            .compaction = .{ .threshold = 0.80, .keep_recent_tokens = 5_000 },
        },
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    const text = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"defaultModel\": \"ollama/llama3.1:8b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"useResponsesEndpoint\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"systemPrompt\": \"Be helpful.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"context\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"overrideContextWindow\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"compaction\"") != null);
}

test "serialize omits context section when all defaults" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{ .provider_name = try gpa.dupe(u8, "openai") };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"context\"") == null);
}

test "serialize then parse roundtrips with camelCase and context" {
    const gpa = std.testing.allocator;
    var original: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .base_url = try gpa.dupe(u8, "http://localhost:11434/v1"),
        .use_responses_endpoint = false,
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
        .context = .{
            .override_context_window = 16_000,
            .max_concurrent_requests = 3,
            .compaction = .{ .auto = false, .keep_recent_tokens = 4_000, .keep_recent_tool_turns = 6, .tool_output_cap_bytes = 4_096 },
        },
    };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);
    var roundtrip = try mergeLayers(gpa, &.{parsed});
    defer roundtrip.deinit(gpa);

    try std.testing.expectEqual(Provider.ollama, roundtrip.providerFromName().?);
    try std.testing.expectEqualStrings("llama3.1:8b", roundtrip.model.?.id);
    try std.testing.expectEqual(false, roundtrip.use_responses_endpoint.?);
    try std.testing.expectEqual(@as(u32, 16_000), roundtrip.context.override_context_window.?);
    try std.testing.expectEqual(@as(u32, 3), roundtrip.context.max_concurrent_requests.?);
    try std.testing.expectEqual(false, roundtrip.context.compaction.auto);
    try std.testing.expectEqual(@as(u32, 4_000), roundtrip.context.compaction.keep_recent_tokens);
    try std.testing.expectEqual(@as(u32, 6), roundtrip.context.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 4_096), roundtrip.context.compaction.tool_output_cap_bytes);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "toolOutputCapBytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "historicalToolCapBytes") == null);
}

test "parseSemverMajor extracts major from various formats" {
    try std.testing.expectEqual(@as(?u32, 2), parseSemverMajor("2.0.0"));
    try std.testing.expectEqual(@as(?u32, 1), parseSemverMajor("1.2.3"));
    try std.testing.expectEqual(@as(?u32, 10), parseSemverMajor("10.0.0"));
    try std.testing.expectEqual(@as(?u32, 3), parseSemverMajor("3"));
    try std.testing.expectEqual(@as(?u32, null), parseSemverMajor("abc"));
    try std.testing.expectEqual(@as(?u32, null), parseSemverMajor(""));
}

test "serialize then parse roundtrips disablePromptCache" {
    // C1: the cache-disable flag survives serialize → parse and merges into
    // both camelCase and snake_case form. Mirrors the existing context
    // round-trip test for max_concurrent_requests.
    const gpa = std.testing.allocator;
    var original: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .base_url = try gpa.dupe(u8, "http://localhost:11434/v1"),
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
        .context = .{ .disable_prompt_cache = true },
    };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);

    // Sanity: the serialized JSON carries the camelCase key. `writeContext`
    // uses `writeKeyNoIndent` (no space after the colon), so the form is
    // `"disablePromptCache":true`.
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"disablePromptCache\":true") != null);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);
    var roundtrip = try mergeLayers(gpa, &.{parsed});
    defer roundtrip.deinit(gpa);

    try std.testing.expectEqual(@as(?bool, true), roundtrip.context.disable_prompt_cache);

    // snake_case form parses too (the helper is a compat reader).
    const snake_json =
        \\{"version":"2.0.0","provider":"ollama","baseUrl":"http://localhost:11434/v1",
        \\ "model":{"id":"llama3.1:8b"},
        \\ "context":{"disable_prompt_cache":true}}
    ;
    var snake_parsed = try parseFile(gpa, "<snake>", snake_json, &sink);
    defer snake_parsed.deinit(gpa);
    var snake_rt = try mergeLayers(gpa, &.{snake_parsed});
    defer snake_rt.deinit(gpa);
    try std.testing.expectEqual(@as(?bool, true), snake_rt.context.disable_prompt_cache);
}

test "serialize then parse roundtrips tool budget keys" {
    const gpa = std.testing.allocator;
    var original: Config = .{
        .provider_name = try gpa.dupe(u8, "ollama"),
        .base_url = try gpa.dupe(u8, "http://localhost:11434/v1"),
        .model = .{ .id = try gpa.dupe(u8, "llama3.1:8b") },
        .context = .{ .tool_call_limit_per_turn = 40, .soft_stop_on_tool_call_limit = false, .auto_continue_on_length_cut = false },
    };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);

    // Serialized form carries the camelCase keys (writeKeyNoIndent = no space
    // after the colon).
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"toolCallLimitPerTurn\":40") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"softStopOnToolCallLimit\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"autoContinueOnLengthCut\":false") != null);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);
    var roundtrip = try mergeLayers(gpa, &.{parsed});
    defer roundtrip.deinit(gpa);

    try std.testing.expectEqual(@as(?u32, 40), roundtrip.context.tool_call_limit_per_turn);
    try std.testing.expectEqual(@as(?bool, false), roundtrip.context.soft_stop_on_tool_call_limit);
    try std.testing.expectEqual(@as(?bool, false), roundtrip.context.auto_continue_on_length_cut);

    // snake_case form parses to the same values (compat reader).
    const snake_json =
        \\{"version":"2.0.0","provider":"ollama","baseUrl":"http://localhost:11434/v1",
        \\ "model":{"id":"llama3.1:8b"},
        \\ "context":{"tool_call_limit_per_turn":40,"soft_stop_on_tool_call_limit":false,"auto_continue_on_length_cut":false}}
    ;
    var snake_parsed = try parseFile(gpa, "<snake>", snake_json, &sink);
    defer snake_parsed.deinit(gpa);
    var snake_rt = try mergeLayers(gpa, &.{snake_parsed});
    defer snake_rt.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, 40), snake_rt.context.tool_call_limit_per_turn);
    try std.testing.expectEqual(@as(?bool, false), snake_rt.context.soft_stop_on_tool_call_limit);
    try std.testing.expectEqual(@as(?bool, false), snake_rt.context.auto_continue_on_length_cut);
}

test "parseProviderConfig accepts baseURL (camelCase)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"providers\":{\"ollama\":{\"baseURL\":\"http://custom:11434\"}}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), cfg.providers.len);
    switch (cfg.providers[0].base_url) {
        .custom => |url| try std.testing.expectEqualStrings("http://custom:11434", url),
        .default => return error.Unexpected,
    }
}

test "applyContextOverlay merges non-default values" {
    var target: ContextSettings = .{};
    const updates: ContextSettings = .{
        .override_context_window = 64_000,
        .max_concurrent_requests = 4,
        .compaction = .{
            .threshold = 0.90,
            .threshold_is_set = true, // hand-built update: mark the keys it manages (#447)
            .keep_recent_tool_turns = 10,
            .keep_recent_tool_turns_is_set = true,
            .tool_output_cap_bytes = 16_384,
        },
    };
    applyContextOverlay(&target, updates);
    try std.testing.expectEqual(@as(u32, 64_000), target.override_context_window.?);
    try std.testing.expectEqual(@as(u32, 4), target.max_concurrent_requests.?);
    try std.testing.expectApproxEqAbs(@as(f64, 0.90), target.compaction.threshold, 0.001);
    try std.testing.expectEqual(@as(u32, 10), target.compaction.keep_recent_tool_turns);
    try std.testing.expectEqual(@as(u32, 16_384), target.compaction.tool_output_cap_bytes);
    // Defaults preserved for fields not in updates.
    try std.testing.expectEqual(true, target.compaction.auto);
    try std.testing.expectEqual(@as(u32, 8_000), target.compaction.keep_recent_tokens);
}

test "parseToast clamps out-of-range values" {
    const gpa = std.testing.allocator;
    const json = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"enabled":true,"durationMs":999999,"maxVisible":99,"position":"top-right"}
    , .{});
    defer json.deinit();

    const toast = try parseToast(gpa, json.value);
    defer if (toast.position) |pos| gpa.free(pos);
    // Out-of-range values are dropped (left null), not clamped to a bad value.
    try std.testing.expectEqual(true, toast.enabled.?);
    try std.testing.expectEqual(@as(?u32, null), toast.duration_ms);
    try std.testing.expectEqual(@as(?u8, null), toast.max_visible);
    try std.testing.expectEqualStrings("top-right", toast.position.?);
}

test "parseToast accepts in-range values" {
    const gpa = std.testing.allocator;
    const json = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"enabled":false,"durationMs":2500,"maxVisible":2}
    , .{});
    defer json.deinit();

    const toast = try parseToast(gpa, json.value);
    defer if (toast.position) |pos| gpa.free(pos);
    try std.testing.expectEqual(false, toast.enabled.?);
    try std.testing.expectEqual(@as(u32, 2500), toast.duration_ms.?);
    try std.testing.expectEqual(@as(u8, 2), toast.max_visible.?);
}

test "serialize then parse roundtrips toast section" {
    const gpa = std.testing.allocator;
    var original: Config = .{
        .toast = .{
            .enabled = false,
            .duration_ms = 2500,
            .max_visible = 2,
            .position = try gpa.dupe(u8, "top-right"),
        },
    };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);
    const text = buf.written();
    // Section is written only when non-default.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"toast\"") != null);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", text, &sink);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(false, parsed.toast.enabled.?);
    try std.testing.expectEqual(@as(u32, 2500), parsed.toast.duration_ms.?);
    try std.testing.expectEqual(@as(u8, 2), parsed.toast.max_visible.?);
    try std.testing.expectEqualStrings("top-right", parsed.toast.position.?);
}

test "default config omits toast section" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{};
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);
    const text = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"toast\"") == null);
}

test "parseFile parses the theme field" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var cfg = try parseFile(gpa, "<test>", "{\"theme\":\"cappuccino\"}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqualStrings("cappuccino", cfg.theme.?);
}

test "serialize then parse roundtrips the theme field" {
    const gpa = std.testing.allocator;
    var original: Config = .{ .theme = try gpa.dupe(u8, "cappuccino") };
    defer original.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, original);
    // The theme is written only when set and non-empty.
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"theme\"") != null);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);
    var roundtrip = try mergeLayers(gpa, &.{parsed});
    defer roundtrip.deinit(gpa);
    try std.testing.expectEqualStrings("cappuccino", roundtrip.theme.?);
}

test "mergeLayers: later-layer theme wins" {
    const gpa = std.testing.allocator;
    var global: Config = .{ .theme = try gpa.dupe(u8, "default") };
    defer global.deinit(gpa);
    var project: Config = .{ .theme = try gpa.dupe(u8, "cappuccino") };
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqualStrings("cappuccino", merged.theme.?);
}

test "parseObject parses the tui object's four fields" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"tui":{"themeLivePreview":false,"customThemesDir":"/tmp/my-themes","fuzzyHighlight":false,"fuzzyHighlightStyle":"bold"}}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(false, cfg.tui.theme_live_preview);
    try std.testing.expectEqualStrings("/tmp/my-themes", cfg.tui.custom_themes_dir.?);
    try std.testing.expectEqual(false, cfg.tui.fuzzy_highlight);
    try std.testing.expectEqual(FuzzyHighlightStyle.bold, cfg.tui.fuzzy_highlight_style);
}

test "parseTui falls back to .accent on an unknown fuzzyHighlightStyle" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json = "{\"tui\":{\"fuzzyHighlightStyle\":\"rainbow\"}}";
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(FuzzyHighlightStyle.accent, cfg.tui.fuzzy_highlight_style);
}

test "serialize omits tui when default and writes it when non-default" {
    const gpa = std.testing.allocator;

    // Default tui → section omitted.
    var default_cfg: Config = .{};
    defer default_cfg.deinit(gpa);
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, default_cfg);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"tui\"") == null);

    // Non-default tui → section written and round-trips.
    var non_default: Config = .{
        .tui = .{
            .theme_live_preview = false,
            .custom_themes_dir = try gpa.dupe(u8, "/tmp/my-themes"),
            .fuzzy_highlight = false,
            .fuzzy_highlight_style = .underline,
        },
    };
    defer non_default.deinit(gpa);
    var buf2: std.Io.Writer.Allocating = .init(gpa);
    defer buf2.deinit();
    try serialize(gpa, &buf2.writer, non_default);
    const text = buf2.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"tui\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"themeLivePreview\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"customThemesDir\":\"/tmp/my-themes\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fuzzyHighlight\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fuzzyHighlightStyle\":\"underline\"") != null);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    var parsed = try parseFile(gpa, "<test>", text, &sink);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(false, parsed.tui.theme_live_preview);
    try std.testing.expectEqualStrings("/tmp/my-themes", parsed.tui.custom_themes_dir.?);
    try std.testing.expectEqual(false, parsed.tui.fuzzy_highlight);
    try std.testing.expectEqual(FuzzyHighlightStyle.underline, parsed.tui.fuzzy_highlight_style);
}

test "applyTuiOverlay overrides non-default values and dupes customThemesDir" {
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);

    var updates: Config = .{
        .tui = .{
            .theme_live_preview = false,
            .theme_live_preview_is_set = true, // hand-built update: mark the keys it manages (#447)
            .custom_themes_dir = try gpa.dupe(u8, "/tmp/custom"),
            .fuzzy_highlight = false,
            .fuzzy_highlight_is_set = true,
            .fuzzy_highlight_style = .bold,
            .fuzzy_highlight_style_is_set = true,
        },
    };
    defer updates.deinit(gpa);

    try applyConfigOverlay(gpa, &target, updates);
    try std.testing.expectEqual(false, target.tui.theme_live_preview);
    try std.testing.expectEqualStrings("/tmp/custom", target.tui.custom_themes_dir.?);
    try std.testing.expectEqual(false, target.tui.fuzzy_highlight);
    try std.testing.expectEqual(FuzzyHighlightStyle.bold, target.tui.fuzzy_highlight_style);
}

test "applyTuiOverlay with default updates preserves stored non-default settings" {
    // Regression: unrelated partial config writes (theme apply, model save,
    // settings save) route through applyConfigOverlay with an all-default
    // `updates.tui`. It must NOT clobber stored themeLivePreview:false /
    // fuzzyHighlight:false — otherwise serialize drops the whole "tui" section.
    const gpa = std.testing.allocator;
    var target: Config = .{
        .tui = .{
            .theme_live_preview = false,
            .fuzzy_highlight = false,
            .fuzzy_highlight_style = .underline,
        },
    };
    defer target.deinit(gpa);

    // updates.tui is entirely default.
    const updates: Config = .{};
    try applyConfigOverlay(gpa, &target, updates);

    try std.testing.expectEqual(false, target.tui.theme_live_preview);
    try std.testing.expectEqual(false, target.tui.fuzzy_highlight);
    try std.testing.expectEqual(FuzzyHighlightStyle.underline, target.tui.fuzzy_highlight_style);
}

test "mergeLayers: a higher layer restores a tui default over a lower layer's value" {
    // #447: the old compare-against-built-in-default gate meant NO higher
    // layer could restore a default once a lower layer set non-default.
    // Presence flags make "explicit default" expressible.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var global = try parseFile(gpa, "<global>", "{\"tui\":{\"splitMode\":\"grid\",\"themeLivePreview\":false}}", &sink);
    defer global.deinit(gpa);
    var project = try parseFile(gpa, "<project>", "{\"tui\":{\"splitMode\":\"dual\"}}", &sink);
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqual(SplitMode.dual, merged.tui.split_mode); // restored by project
    try std.testing.expectEqual(false, merged.tui.theme_live_preview); // kept from global
    try std.testing.expectEqual(@as(u16, 140), merged.tui.min_split_width); // untouched default
}

test "serialize keeps an explicitly-written tui default across a round-trip" {
    // #447 write path: a parsed layer that carries a key at its default
    // value (fuzzyHighlight:true IS the default) sets the presence flag,
    // so the section is written and the key survives — the same bug class
    // re-entering through the write path would silently drop it.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var parsed = try parseFile(gpa, "<test>", "{\"tui\":{\"fuzzyHighlight\":true,\"minSplitWidth\":140}}", &sink);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(true, parsed.tui.fuzzy_highlight_is_set);
    try std.testing.expectEqual(true, parsed.tui.min_split_width_is_set);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, parsed);
    const text = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fuzzyHighlight\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"minSplitWidth\":140") != null);

    // An out-of-band value is treated as absent: no flag, no serialize.
    var dropped = try parseFile(gpa, "<test>", "{\"tui\":{\"minSplitWidth\":50,\"fuzzyHighlightStyle\":\"bogus\"}}", &sink);
    defer dropped.deinit(gpa);
    try std.testing.expectEqual(false, dropped.tui.min_split_width_is_set);
    try std.testing.expectEqual(@as(u16, 140), dropped.tui.min_split_width);
    try std.testing.expectEqual(FuzzyHighlightStyle.accent, dropped.tui.fuzzy_highlight_style);
    try std.testing.expectEqual(false, dropped.tui.fuzzy_highlight_style_is_set);
    var buf2: std.Io.Writer.Allocating = .init(gpa);
    defer buf2.deinit();
    try serialize(gpa, &buf2.writer, dropped);
    try std.testing.expect(std.mem.indexOf(u8, buf2.written(), "\"tui\"") == null);
}

test "mergeLayers: a higher layer restores the compaction auto default" {
    // #447: same presence-gating for the compaction knobs — a layer that
    // writes `"auto": true` explicitly must re-enable what a lower layer
    // disabled, and an explicit default survives a save.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var global = try parseFile(gpa, "<global>", "{\"context\":{\"compaction\":{\"auto\":false,\"keepRecentToolTurns\":4}}}", &sink);
    defer global.deinit(gpa);
    var project = try parseFile(gpa, "<project>", "{\"context\":{\"compaction\":{\"auto\":true}}}", &sink);
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqual(true, merged.context.compaction.auto); // restored
    try std.testing.expectEqual(@as(u32, 4), merged.context.compaction.keep_recent_tool_turns); // kept

    // The explicit default re-serialize keeps both keys.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, merged);
    const text = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"auto\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"keepRecentToolTurns\":4") != null);
}

test "parseTui round-trips all ten layout + telemetry fields" {
    const json =
        \\{"splitMode":"grid","minSplitWidth":200,"maxContentWidth":100,"highlightFocusedBorder":false,"showTokenVelocity":false,"showContextMeter":false,"showSkillInventory":true,"velocitySmoothingAlpha":0.6,"contextThresholdWarn":0.5,"contextThresholdAlert":0.9}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const tui = try parseTui(std.testing.allocator, parsed.value);
    try std.testing.expectEqual(SplitMode.grid, tui.split_mode);
    try std.testing.expectEqual(@as(u16, 200), tui.min_split_width);
    try std.testing.expectEqual(@as(u16, 100), tui.max_content_width);
    try std.testing.expect(!tui.highlight_focused_border);
    try std.testing.expect(!tui.show_token_velocity);
    try std.testing.expect(!tui.show_context_meter);
    try std.testing.expect(tui.show_skill_inventory);
    try std.testing.expectEqual(@as(f64, 0.6), tui.velocity_smoothing_alpha);
    try std.testing.expectEqual(@as(f64, 0.5), tui.context_threshold_warn);
    try std.testing.expectEqual(@as(f64, 0.9), tui.context_threshold_alert);

    // Serialize writes the parsed value back out (the setting must survive a
    // config round-trip, not just a parse).
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTui(&out.writer, tui);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"maxContentWidth\":100") != null);
}

test "parseTui and writeTui round-trip density and showTurnTimestamps" {
    const json_str =
        \\{"density":"compact","showTurnTimestamps":true}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_str, .{});
    defer parsed.deinit();

    const tui = try parseTui(std.testing.allocator, parsed.value);
    try std.testing.expectEqual(config_mod.TranscriptDensity.compact, tui.density);
    try std.testing.expect(tui.density_is_set);
    try std.testing.expect(tui.show_turn_timestamps);
    try std.testing.expect(tui.show_turn_timestamps_is_set);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTui(&out.writer, tui);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"density\":\"compact\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"showTurnTimestamps\":true") != null);
}

test "parseTui drops out-of-range layout + telemetry values" {
    // Each value is outside its clamp band and must be dropped (kept at the
    // default), mirroring the schema's min/max so a config typo self-heals.
    const json =
        \\{"minSplitWidth":50,"velocitySmoothingAlpha":2.0,"contextThresholdWarn":0.05,"contextThresholdAlert":1.0}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const tui = try parseTui(std.testing.allocator, parsed.value);
    try std.testing.expectEqual(@as(u16, 140), tui.min_split_width); // 50 < 80 dropped
    try std.testing.expectEqual(@as(f64, 0.35), tui.velocity_smoothing_alpha); // 2.0 > 1.0 dropped
    try std.testing.expectEqual(@as(f64, 0.70), tui.context_threshold_warn); // 0.05 < 0.1 dropped
    try std.testing.expectEqual(@as(f64, 0.85), tui.context_threshold_alert); // 1.0 > 0.99 dropped
}

test "parsePlugins normalizes inline-object settings to canonical JSON" {
    const gpa = std.testing.allocator;
    const json =
        \\{"my-plugin":{"enabled":true,"settings":{"duckdb_path":"/opt/duckdb","retries":3}}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const plugins = try parsePlugins(gpa, "<test>", parsed.value, &sink);
    defer {
        for (plugins) |*p| p.deinit(gpa);
        gpa.free(plugins);
    }
    try std.testing.expectEqual(@as(usize, 1), plugins.len);
    try std.testing.expectEqualStrings("my-plugin", plugins[0].name);
    try std.testing.expect(plugins[0].enabled);
    // Canonical compact JSON string, key order preserved from the source map.
    try std.testing.expectEqualStrings("{\"duckdb_path\":\"/opt/duckdb\",\"retries\":3}", plugins[0].settings);
}

test "parsePlugins keeps string settings and ignores non-object forms" {
    const gpa = std.testing.allocator;
    const json =
        \\{"str-form":{"settings":"{\"x\":1}"},"arr":{"settings":[1,2]},"num":{"settings":42},"none":{}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const plugins = try parsePlugins(gpa, "<test>", parsed.value, &sink);
    defer {
        for (plugins) |*p| p.deinit(gpa);
        gpa.free(plugins);
    }
    try std.testing.expectEqual(@as(usize, 4), plugins.len);
    for (plugins) |*p| {
        if (std.mem.eql(u8, p.name, "str-form")) {
            try std.testing.expectEqualStrings("{\"x\":1}", p.settings);
        } else {
            // Array/number settings are parse-ignored; absent stays empty.
            try std.testing.expectEqual(@as(usize, 0), p.settings.len);
        }
    }
}

test "parsePlugins drops oversized settings with a diagnostic" {
    const gpa = std.testing.allocator;
    const payload = "x" ** 70_000;
    const json = try std.fmt.allocPrint(gpa, "{{\"big\":{{\"settings\":\"{s}\"}}}}", .{payload});
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const plugins = try parsePlugins(gpa, "<test>", parsed.value, &sink);
    defer {
        for (plugins) |*p| p.deinit(gpa);
        gpa.free(plugins);
    }
    try std.testing.expectEqual(@as(usize, 1), plugins.len);
    // Dropped, not truncated: the plugin loads unconfigured.
    try std.testing.expectEqual(@as(usize, 0), plugins[0].settings.len);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
    try std.testing.expect(std.mem.indexOf(u8, sink.items[0].config_parse_error.reason, "settings exceed") != null);
}

test "parsePlugins keeps settings at the 64KiB boundary" {
    const gpa = std.testing.allocator;
    const payload = "x" ** 65_536;
    const json = try std.fmt.allocPrint(gpa, "{{\"edge\":{{\"settings\":\"{s}\"}}}}", .{payload});
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const plugins = try parsePlugins(gpa, "<test>", parsed.value, &sink);
    defer {
        for (plugins) |*p| p.deinit(gpa);
        gpa.free(plugins);
    }
    try std.testing.expectEqual(@as(usize, 1), plugins.len);
    try std.testing.expectEqual(@as(usize, 65_536), plugins[0].settings.len);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "config diagnostics append is OOM-safe at every allocation index" {
    const gpa = std.testing.allocator;
    const payload = "a" ** 10_001;
    const json = try std.fmt.allocPrint(gpa, "{{\"systemPrompt\":\"{s}\"}}", .{payload});
    defer gpa.free(json);
    // Sweep the single failure point across the first 64 allocations: every
    // iteration must either finish or return OutOfMemory. A leaked partial
    // diagnostic (path without reason) fails the test via the testing
    // allocator's leak check.
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const fa = failing.allocator();
        var sink: std.ArrayList(Diagnostic) = .empty;
        defer {
            for (sink.items) |*d| d.deinit(fa);
            sink.deinit(fa);
        }
        var cfg = parseFile(fa, "<test>", json, &sink) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer cfg.deinit(fa);
    }
}

test "mergeAndWriteGlobal refuses to rewrite a config that would lose fields" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const home_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_dir);

    // Hand-written on-disk config whose systemPrompt is over the limit: the
    // merge re-read drops the field, so an unchecked rewrite would erase it.
    const dirty_path = try globalConfigPath(gpa, home_dir);
    defer gpa.free(dirty_path);
    const dirname = std.fs.path.dirname(dirty_path).?;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);
    const payload = "a" ** 10_001;
    const dirty = try std.fmt.allocPrint(gpa, "{{\"systemPrompt\":\"{s}\"}}", .{payload});
    defer gpa.free(dirty);
    {
        var file = try std.Io.Dir.createFile(.cwd(), io, dirty_path, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(dirty);
        try writer.interface.flush();
    }

    var updates: Config = .{};
    defer updates.deinit(gpa);
    updates.system_prompt = try gpa.dupe(u8, "fresh");

    try std.testing.expectError(error.ConfigRoundTripLoss, mergeAndWriteGlobal(gpa, io, home_dir, updates));

    // The dirty file is untouched: the loader still reports the same
    // dropped-field diagnostic it reported before the refused merge.
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var still_dirty = try loadFile(gpa, io, dirty_path, &sink);
    defer still_dirty.deinit(gpa);
    try std.testing.expect(still_dirty.system_prompt == null);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);

    // Control: once the on-disk file is load-clean, the merge goes through.
    var clean: Config = .{};
    defer clean.deinit(gpa);
    clean.theme = try gpa.dupe(u8, "default");
    try writeGlobal(gpa, io, home_dir, clean);
    try mergeAndWriteGlobal(gpa, io, home_dir, updates);
    var merged = try readGlobal(gpa, io, home_dir);
    defer merged.deinit(gpa);
    try std.testing.expectEqualStrings("fresh", merged.system_prompt.?);
    try std.testing.expectEqualStrings("default", merged.theme.?);
}

// Test-only hook for the compare-before-write guard below: rewrites the
// config file when the mock's openFile is called for the Nth time. Tests run
// sequentially in one binary, so the static state is safe to reset per test.
const MergeRaceMock = struct {
    var open_count: usize = 0;
    var mutate_at_open: usize = 0;
    var mutate_every_open_from: usize = 0;
    var path: []const u8 = "";
    var payload: []const u8 = "";

    fn openFile(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        sub_path: []const u8,
        flags: std.Io.File.OpenFlags,
    ) std.Io.File.OpenError!std.Io.File {
        _ = userdata;
        open_count += 1;
        const should_mutate = (mutate_at_open != 0 and open_count == mutate_at_open) or
            (mutate_every_open_from != 0 and open_count >= mutate_every_open_from);
        if (should_mutate and std.mem.endsWith(u8, sub_path, path)) {
            // A concurrent writer's rename landed between the load and the
            // write: replace the file's contents via the REAL io (the mock
            // only diverts openFile) so the next stat sees new mtime+size.
            std.Io.Dir.writeFile(dir, std.testing.io, .{ .sub_path = sub_path, .data = payload }) catch {};
        }
        return std.Io.Dir.openFile(dir, std.testing.io, sub_path, flags);
    }

    fn reset(config_path: []const u8, new_payload: []const u8) void {
        open_count = 0;
        mutate_at_open = 0;
        mutate_every_open_from = 0;
        path = config_path;
        payload = new_payload;
    }
};

test "mergeAndWriteGlobal retries and merges over a concurrent rewrite" {
    // #447: the read-merge-write sequence is unlocked (no portable advisory
    // lock in std.Io). When config.json changes between the load and the
    // write, the mtime+size guard must trigger a retry that re-reads the NEW
    // file and merges onto it — keeping the concurrent writer's change
    // instead of clobbering it with a stale rewrite.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const home_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_dir);

    var initial: Config = .{};
    defer initial.deinit(gpa);
    initial.theme = try gpa.dupe(u8, "initial");
    try writeGlobal(gpa, io, home_dir, initial);
    const config_path = try globalConfigPath(gpa, home_dir);
    defer gpa.free(config_path);

    // The guard's write-side stat is the third openFile call (load, read-side
    // stat, write-side stat): land the concurrent rewrite there, exactly once.
    MergeRaceMock.reset(config_path, "{\"theme\":\"concurrent\"}");
    MergeRaceMock.mutate_at_open = 3;
    var mock_vtable = std.testing.io.vtable.*;
    mock_vtable.dirOpenFile = MergeRaceMock.openFile;
    const mock_io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &mock_vtable };

    var updates: Config = .{};
    defer updates.deinit(gpa);
    updates.system_prompt = try gpa.dupe(u8, "fresh");

    try mergeAndWriteGlobal(gpa, mock_io, home_dir, updates);

    // The result keeps BOTH the concurrent change and the update.
    var merged = try readGlobal(gpa, io, home_dir);
    defer merged.deinit(gpa);
    try std.testing.expectEqualStrings("concurrent", merged.theme.?);
    try std.testing.expectEqualStrings("fresh", merged.system_prompt.?);
}

test "mergeAndWriteGlobal refuses with ConfigChangedOnDisk when the file keeps changing" {
    // Every guard pass sees a fresh rewrite: after the bounded retry budget
    // is exhausted the merge refuses instead of racing on, and the on-disk
    // file keeps the concurrent writer's content.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const home_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_dir);

    var initial: Config = .{};
    defer initial.deinit(gpa);
    initial.theme = try gpa.dupe(u8, "initial");
    try writeGlobal(gpa, io, home_dir, initial);
    const config_path = try globalConfigPath(gpa, home_dir);
    defer gpa.free(config_path);

    MergeRaceMock.reset(config_path, "{\"theme\":\"racing\"}");
    MergeRaceMock.mutate_every_open_from = 3;
    var mock_vtable = std.testing.io.vtable.*;
    mock_vtable.dirOpenFile = MergeRaceMock.openFile;
    const mock_io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &mock_vtable };

    var updates: Config = .{};
    defer updates.deinit(gpa);
    updates.system_prompt = try gpa.dupe(u8, "fresh");

    try std.testing.expectError(error.ConfigChangedOnDisk, mergeAndWriteGlobal(gpa, mock_io, home_dir, updates));

    // The refusal leaves the racing writer's content on disk — never a
    // stale overwrite of it.
    var on_disk = try readGlobal(gpa, io, home_dir);
    defer on_disk.deinit(gpa);
    try std.testing.expectEqualStrings("racing", on_disk.theme.?);
    try std.testing.expectEqual(@as(?[]u8, null), on_disk.system_prompt);
}

test "removeProjectPlugin removes only the named override and is idempotent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const project_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(project_dir);

    var plugin_list: std.ArrayList(PluginConfig) = .empty;
    errdefer {
        for (plugin_list.items) |*plugin| plugin.deinit(gpa);
        plugin_list.deinit(gpa);
    }
    try plugin_list.ensureTotalCapacity(gpa, 2);
    plugin_list.appendAssumeCapacity(.{ .name = try gpa.dupe(u8, "remove-me"), .enabled = false });
    plugin_list.appendAssumeCapacity(.{ .name = try gpa.dupe(u8, "keep-me"), .enabled = false });
    var project_config: Config = .{ .plugins = try plugin_list.toOwnedSlice(gpa) };
    defer project_config.deinit(gpa);
    try writeProject(gpa, io, project_dir, project_config);

    // Force a save failure by occupying the destination: the atomic writer's
    // temp name is unique per write, so the rename over a directory is the
    // injectable failure point. The original bytes are kept so the config can
    // be restored and proven unchanged.
    const config_path = try projectConfigPath(gpa, project_dir);
    defer gpa.free(config_path);
    const original = try std.Io.Dir.readFileAlloc(.cwd(), io, config_path, gpa, .limited(1 << 20));
    defer gpa.free(original);
    try std.Io.Dir.deleteFile(.cwd(), io, config_path);
    try std.Io.Dir.createDirPath(.cwd(), io, config_path);
    if (removeProjectPlugin(gpa, io, project_dir, "remove-me")) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}

    // A failed write leaves no temp litter behind.
    var dir = try std.Io.Dir.openDir(.cwd(), io, project_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) return error.TestUnexpectedResult;
    }
    try std.Io.Dir.deleteDir(.cwd(), io, config_path);
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = config_path, .data = original });

    // The config survived the failed save byte-for-byte, and the save retries
    // cleanly now that the destination is a file again.
    var unchanged = try readProject(gpa, io, project_dir);
    defer unchanged.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), unchanged.plugins.len);
    try std.testing.expectEqualStrings("remove-me", unchanged.plugins[0].name);
    try std.testing.expectEqualStrings("keep-me", unchanged.plugins[1].name);

    try removeProjectPlugin(gpa, io, project_dir, "remove-me");
    var after_remove = try readProject(gpa, io, project_dir);
    defer after_remove.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), after_remove.plugins.len);
    try std.testing.expectEqualStrings("keep-me", after_remove.plugins[0].name);
    try std.testing.expect(!after_remove.plugins[0].enabled);

    try removeProjectPlugin(gpa, io, project_dir, "remove-me");
    var after_retry = try readProject(gpa, io, project_dir);
    defer after_retry.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), after_retry.plugins.len);
    try std.testing.expectEqualStrings("keep-me", after_retry.plugins[0].name);
}

test "config write ignores a stale fixed-name tmp directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const project_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(project_dir);

    // A crash under the old fixed-`<path>.tmp` writer could litter a tmp path
    // (here: as a directory, the worst case — createFile fails NotDir on it).
    // The unique-per-write temp name must not care.
    const config_path = try projectConfigPath(gpa, project_dir);
    defer gpa.free(config_path);
    const stale_tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{config_path});
    defer gpa.free(stale_tmp);
    try std.Io.Dir.createDirPath(.cwd(), io, stale_tmp);

    var config: Config = .{};
    defer config.deinit(gpa);
    config.theme = try gpa.dupe(u8, "stale-tmp");
    try writeProject(gpa, io, project_dir, config);

    var written = try readProject(gpa, io, project_dir);
    defer written.deinit(gpa);
    try std.testing.expectEqualStrings("stale-tmp", written.theme.?);
}

test "parseObject drops oversized systemPrompt with a diagnostic" {
    const gpa = std.testing.allocator;
    const payload = "a" ** 10_001;
    const json = try std.fmt.allocPrint(gpa, "{{\"systemPrompt\":\"{s}\"}}", .{payload});
    defer gpa.free(json);
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    // Dropped, not truncated.
    try std.testing.expect(cfg.system_prompt == null);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
    try std.testing.expect(std.mem.indexOf(u8, sink.items[0].config_parse_error.reason, "systemPrompt exceeds") != null);
}

test "parseObject keeps systemPrompt at the 10 000-char boundary" {
    const gpa = std.testing.allocator;
    const payload = "a" ** 10_000;
    const json = try std.fmt.allocPrint(gpa, "{{\"systemPrompt\":\"{s}\"}}", .{payload});
    defer gpa.free(json);
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 10_000), cfg.system_prompt.?.len);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "parseObject systemPrompt counts chars, not bytes" {
    const gpa = std.testing.allocator;
    // 5 000 three-byte code points: 15 000 bytes but only 5 000 chars — the
    // char-semantics cap must accept what a byte check would drop (and what
    // the schema's `maxLength: 10000` would also accept).
    const payload = "界" ** 5_000;
    const json = try std.fmt.allocPrint(gpa, "{{\"systemPrompt\":\"{s}\"}}", .{payload});
    defer gpa.free(json);
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expect(cfg.system_prompt != null);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "reasoningEffort max parses and survives reasoningOptions" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "{\"providers\":{\"openrouter\":{\"models\":{\"deepseek-r1\":{\"reasoningEffort\":\"max\",\"reasoningOptions\":[\"max\",\"low\"]}}}}}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    const model = cfg.providers[0].models[0];
    try std.testing.expectEqual(ReasoningEffort.max, model.reasoning.effort);
    try std.testing.expectEqual(@as(usize, 2), model.reasoning_options.len);
    try std.testing.expectEqual(ReasoningEffort.max, model.reasoning_options[0]);
}

test "unknown reasoningEffort stays unset — lenient but the vocabulary is pinned" {
    // #304 decision: warn + keep semantics. An unknown scalar (typo, or a
    // level written by a newer Zay) must not fail config load (forward
    // compatibility); it parses to `.unset`, which resolves to `.medium` at
    // runtime — and parse.zig logs a warn naming the accepted vocabulary.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "{\"providers\":{\"openai\":{\"models\":{\"gpt-5\":{\"reasoningEffort\":\"hight\"}}}}}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    const model = cfg.providers[0].models[0];
    try std.testing.expectEqual(ReasoningSetting.unset, model.reasoning);

    // The vocabulary the warn names must match the enum exactly — a literal
    // pin, so both an enum addition and a join-order change fail loudly.
    try std.testing.expectEqualStrings("default,minimal,low,none,medium,high,xhigh,max", ReasoningEffort.label_csv);
}

test "reasoningOptions drops unknown entries; an all-invalid list means no restriction" {
    // #304 decision: lenient-with-warning for the list. Valid entries
    // survive alongside dropped ones; when every entry is invalid the list
    // stays empty, which widens the picker to the full vocabulary — parse
    // warns for both the drops and the widening.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "<test>", "{\"providers\":{\"openai\":{\"models\":{\"m\":{\"reasoningOptions\":[\"high\",\"hight\",\"max\"]}}}}}", &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    const model = cfg.providers[0].models[0];
    try std.testing.expectEqual(@as(usize, 2), model.reasoning_options.len);
    try std.testing.expectEqual(ReasoningEffort.high, model.reasoning_options[0]);
    try std.testing.expectEqual(ReasoningEffort.max, model.reasoning_options[1]);

    // All-invalid: empty list → no restriction (widens), still a parse
    // success — same forward-compatibility contract as the scalar case.
    var sink2: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink2.items) |*d| d.deinit(gpa);
        sink2.deinit(gpa);
    }
    var cfg2 = try parseFile(gpa, "<test>", "{\"providers\":{\"openai\":{\"models\":{\"m\":{\"reasoningOptions\":[\"hight\",\"turbo\"]}}}}}", &sink2);
    defer cfg2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink2.items.len);
    const model2 = cfg2.providers[0].models[0];
    try std.testing.expect(model2.reasoning_options.len == 0);
}

test "provider headers parse with validation and round-trip raw placeholders" {
    const gpa = std.testing.allocator;
    const json =
        \\{"providers":{"opencode_zen":{"headers":{
        \\  "x-custom":"value {env:SECRET}",
        \\  "bad:name":"rejected",
        \\  "with-newline":"a\nb",
        \\  "authorization":"skip-me",
        \\  "empty":""
        \\}}}}
    ;
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*d| d.deinit(gpa);
        diagnostics.deinit(gpa);
    }
    var cfg = try parseFile(gpa, "test", json, &diagnostics);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.providers.len);
    const headers = cfg.providers[0].headers;
    // Only the one valid, non-reserved entry survives; invalid names
    // (colon), line breaks, reserved names, and empty values are skipped.
    try std.testing.expectEqual(@as(usize, 1), headers.len);
    try std.testing.expectEqualStrings("x-custom", headers[0].name);
    try std.testing.expectEqualStrings("value {env:SECRET}", headers[0].value);

    // Serialize keeps the raw placeholder — a settings save never leaks a
    // resolved secret to disk.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"x-custom\":\"value {env:SECRET}\"") != null);
}

test "provider headers overlay replaces wholesale and absent keeps lower" {
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);

    var lower: ProviderConfig = .{
        .name = try gpa.dupe(u8, "p"),
        .provider = .openai_compatible,
    };
    lower.headers = try cloneHeaders(gpa, &.{.{ .name = @constCast("x-old"), .value = @constCast("v") }});
    errdefer lower.deinit(gpa);
    target.providers = try gpa.alloc(ProviderConfig, 1);
    errdefer gpa.free(target.providers);
    target.providers[0] = lower;

    var updates: ProviderConfig = .{
        .name = try gpa.dupe(u8, "p"),
        .provider = .openai_compatible,
    };
    defer updates.deinit(gpa);
    updates.headers = try cloneHeaders(gpa, &.{.{ .name = @constCast("x-new"), .value = @constCast("v2") }});
    try applyProviderOverlay(gpa, &target, updates);

    // A higher layer carrying headers replaces the lower layer's list.
    try std.testing.expectEqual(@as(usize, 1), target.providers[0].headers.len);
    try std.testing.expectEqualStrings("x-new", target.providers[0].headers[0].name);

    // An overlay WITHOUT headers leaves the target's list untouched —
    // "absent" must not read as "clear".
    var updates_without_headers: ProviderConfig = .{
        .name = try gpa.dupe(u8, "p"),
        .provider = .openai_compatible,
    };
    defer updates_without_headers.deinit(gpa);
    try applyProviderOverlay(gpa, &target, updates_without_headers);
    try std.testing.expectEqual(@as(usize, 1), target.providers[0].headers.len);
    try std.testing.expectEqualStrings("x-new", target.providers[0].headers[0].name);
}
test "parseFile accepts a UTF-8 BOM" {
    const gpa = std.testing.allocator;
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(gpa);
        diagnostics.deinit(gpa);
    }

    var config = try parseFile(
        gpa,
        "<bom>",
        "\xEF\xBB\xBF{\"database\":{\"backend\":\"turso_http\"}}",
        &diagnostics,
    );
    defer config.deinit(gpa);
    try std.testing.expectEqual(DatabaseBackendKind.turso_http, config.database.backend.?);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "parseCompaction accepts evictHistoryImages and writeCompaction round-trips it" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);
    const json =
        \\{"context":{"compaction":{"threshold":0.75,"evictHistoryImages":false}}}
    ;
    var parsed = try parseFile(gpa, "<test>", json, &sink);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(false, parsed.context.compaction.evict_history_images);

    // Default stays enabled and is omitted from serialization.
    var defaults: std.ArrayList(Diagnostic) = .empty;
    defer defaults.deinit(gpa);
    var parsed_default = try parseFile(gpa, "<test>", "{}", &defaults);
    defer parsed_default.deinit(gpa);
    try std.testing.expectEqual(true, parsed_default.context.compaction.evict_history_images);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try writeCompaction(&buf.writer, parsed.context.compaction);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"evictHistoryImages\":false") != null);
}

test "readGlobal_whenFileReadFails_returnsDefaultConfigAndRecordsDiagnostic" {
    // Arrange
    const gpa = std.testing.allocator;
    var mock_vtable = std.testing.io.vtable.*;
    mock_vtable.dirOpenFile = struct {
        fn openFile(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            flags: std.Io.File.OpenFlags,
        ) std.Io.File.OpenError!std.Io.File {
            _ = userdata;
            _ = dir;
            _ = sub_path;
            _ = flags;
            return error.AccessDenied;
        }
    }.openFile;
    const mock_io: std.Io = .{
        .userdata = std.testing.io.userdata,
        .vtable = &mock_vtable,
    };

    // Act
    var cfg = try readGlobal(gpa, mock_io, "/home/testuser");
    defer cfg.deinit(gpa);

    // Assert
    try std.testing.expectEqual(@as(?Provider, null), cfg.providerFromName());
}

test "loadGlobalFile_whenFileReadFails_recordsTheErrorAsADiagnostic" {
    // The read failure must surface as a diagnostic, not as a silent
    // default: `readGlobal` swallows its diagnostic sink, so assert on the
    // sink directly. A missing file is NOT an error (no diagnostic); any
    // other open failure IS one, and that is the branch under test.
    const gpa = std.testing.allocator;
    var mock_vtable = std.testing.io.vtable.*;
    mock_vtable.dirOpenFile = struct {
        fn openFile(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            sub_path: []const u8,
            flags: std.Io.File.OpenFlags,
        ) std.Io.File.OpenError!std.Io.File {
            _ = userdata;
            _ = dir;
            _ = sub_path;
            _ = flags;
            return error.AccessDenied;
        }
    }.openFile;
    const mock_io: std.Io = .{
        .userdata = std.testing.io.userdata,
        .vtable = &mock_vtable,
    };

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }

    var cfg = try loadGlobalFile(gpa, mock_io, "/home/testuser", &sink);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
    try std.testing.expect(sink.items[0] == .config_parse_error);
    try std.testing.expectEqualStrings("AccessDenied", sink.items[0].config_parse_error.reason);
}

test "readProject_whenFileLoadFails_cleansUpDiagnosticsAndReturnsEmptyConfig" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const project_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(project_dir);

    // Create .zay/config.json as a directory instead of a regular file to trigger openFile failure
    const config_path = try projectConfigPath(gpa, project_dir);
    defer gpa.free(config_path);
    try std.Io.Dir.createDirPath(.cwd(), io, config_path);

    // Act
    var cfg = try readProject(gpa, io, project_dir);
    defer cfg.deinit(gpa);

    // Assert
    try std.testing.expectEqual(@as(?Provider, null), cfg.providerFromName());
    try std.testing.expectEqual(@as(?Model, null), cfg.model);
}

test "readProject_whenFileHasInvalidJson_cleansUpDiagnosticsAndReturnsEmptyConfig" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const project_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(project_dir);

    // Create .zay directory and write malformed JSON to config.json
    const config_path = try projectConfigPath(gpa, project_dir);
    defer gpa.free(config_path);
    const dirname = std.fs.path.dirname(config_path).?;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);

    const invalid_json = "not valid json {";
    {
        var file = try std.Io.Dir.createFile(.cwd(), io, config_path, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(invalid_json);
        try writer.interface.flush();
    }

    // Act
    var cfg = try readProject(gpa, io, project_dir);
    defer cfg.deinit(gpa);

    // Assert
    try std.testing.expectEqual(@as(?Provider, null), cfg.providerFromName());
    try std.testing.expectEqual(@as(?Model, null), cfg.model);
}

test "serialize then parse roundtrips top-level baseURL without provider entry" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var cfg: Config = .{
        .base_url = try gpa.dupe(u8, "http://127.0.0.1:11434"),
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);

    try std.testing.expect(parsed.base_url != null);
    try std.testing.expectEqualStrings("http://127.0.0.1:11434", parsed.base_url.?);
}

test "load preserves user systemPrompt when model_selection is null (cold start)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const fake_home = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(fake_home);
    const fake_cwd = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(fake_cwd);

    const config_dir = try globalConfigPath(gpa, fake_home);
    defer gpa.free(config_dir);
    const dirname = std.fs.path.dirname(config_dir).?;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);

    const json = "{\"systemPrompt\":\"You are custom Zay agent.\"}";
    {
        var file = try std.Io.Dir.createFile(.cwd(), io, config_dir, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(json);
        try writer.interface.flush();
    }

    const env: TestEnv = .{ .entries = &.{} };
    var res = try load(gpa, io, fake_cwd, fake_home, env);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(?ModelSelection, null), res.config.model_selection);
    try std.testing.expectEqualStrings("You are custom Zay agent.", res.config.system_prompt.?);
}

test "loadInto merges into a caller-owned arena twice without leaking (cross-project reload)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const fake_home = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(fake_home);
    const fake_cwd = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(fake_cwd);

    const config_dir = try globalConfigPath(gpa, fake_home);
    defer gpa.free(config_dir);
    try std.Io.Dir.createDirPath(.cwd(), io, std.fs.path.dirname(config_dir).?);

    const env: TestEnv = .{ .entries = &.{} };
    // One long-lived arena mirroring the TUI App's config arena: a
    // cross-project resume reloads INTO it (previously each resume went
    // through `load`, whose per-result arena was never released — a leak
    // per switch). Two reloads in one process must leave nothing for the
    // gpa to reclaim except the diagnostics.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    {
        const json = "{\"systemPrompt\":\"first reload\"}";
        var file = try std.Io.Dir.createFile(.cwd(), io, config_dir, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(json);
        try writer.interface.flush();
    }

    const first = try loadInto(gpa, io, fake_cwd, fake_home, env, arena_state.allocator());
    for (first.diagnostics) |*d| d.deinit(gpa);
    gpa.free(first.diagnostics);
    try std.testing.expectEqualStrings("first reload", first.config.system_prompt.?);

    // The first tree stays valid inside the arena while the second one is
    // merged alongside it (overwrite-in-arena, no frees).
    const first_prompt = first.config.system_prompt.?;

    {
        const json = "{\"systemPrompt\":\"second reload\"}";
        var file = try std.Io.Dir.createFile(.cwd(), io, config_dir, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(json);
        try writer.interface.flush();
    }

    const second = try loadInto(gpa, io, fake_cwd, fake_home, env, arena_state.allocator());
    for (second.diagnostics) |*d| d.deinit(gpa);
    gpa.free(second.diagnostics);
    try std.testing.expectEqualStrings("second reload", second.config.system_prompt.?);
    // The superseded tree is still readable: it was never freed early.
    try std.testing.expectEqualStrings("first reload", first_prompt);

    // `arena_state.deinit` releases both trees in one shot; the testing
    // allocator asserts nothing else leaked (the old leak path is gone).
}

test "serialize preserves config.system_prompt when model_selection systemPrompt is null" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var cfg: Config = .{
        .system_prompt = try gpa.dupe(u8, "User configured prompt"),
        .model_selection = .{
            .builtin = .{
                .provider = .anthropic,
                .provider_name = try gpa.dupe(u8, "anthropic"),
                .model = .{ .id = try gpa.dupe(u8, "claude-3-5-sonnet") },
                .system_prompt = null,
            },
        },
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);

    try std.testing.expectEqualStrings("User configured prompt", parsed.system_prompt.?);
}

test "serialize preserves custom baseUrl when model_selection is custom" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var cfg: Config = .{
        .model_selection = .{
            .custom = .{
                .provider_name = try gpa.dupe(u8, "local-proxy"),
                .base_url = try gpa.dupe(u8, "http://proxy.local:8000/v1"),
                .api_key = try gpa.dupe(u8, "dummy-key"),
                .model = .{ .id = try gpa.dupe(u8, "llama3") },
            },
        },
    };
    defer cfg.deinit(gpa);

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, cfg);

    var parsed = try parseFile(gpa, "<test>", buf.written(), &sink);
    defer parsed.deinit(gpa);

    try std.testing.expect(parsed.base_url != null);
    try std.testing.expectEqualStrings("http://proxy.local:8000/v1", parsed.base_url.?);
}

test "parseDatabase records diagnostic on unknown backend without throwing error" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const json = "{\"backend\":\"bogus_backend\",\"url\":\"http://localhost:8766\"}";
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();

    var db_cfg = try parseDatabase(gpa, "<test>", parsed.value, &sink);
    defer db_cfg.deinit(gpa);

    try std.testing.expectEqual(@as(?DatabaseBackendKind, null), db_cfg.backend);
    try std.testing.expect(sink.items.len == 1);
}

test "loadEnv records diagnostic on unknown ZAY_DATABASE_BACKEND without throwing error" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const entries = [_]TestEnv.Entry{
        .{ .key = "ZAY_DATABASE_BACKEND", .value = "bogus_backend" },
    };
    const env: TestEnv = .{ .entries = &entries };
    var env_cfg = try loadEnv(gpa, env, &sink);
    defer env_cfg.deinit(gpa);

    try std.testing.expectEqual(@as(?DatabaseBackendKind, null), env_cfg.database.backend);
    try std.testing.expect(sink.items.len == 1);
}

test "loadFile catches invalid MCP configuration fail-soft and records diagnostic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const test_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(test_dir);

    const file_path = try std.fs.path.join(gpa, &.{ test_dir, "bad_mcp.json" });
    defer gpa.free(file_path);

    const bad_mcp_json = "{\"mcpServers\":{\"bad\":{\"enabled\":true}}}";
    {
        var file = try std.Io.Dir.createFile(.cwd(), io, file_path, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(bad_mcp_json);
        try writer.interface.flush();
    }

    var diags: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diags.items) |*d| d.deinit(gpa);
        diags.deinit(gpa);
    }
    var loaded = try loadFile(gpa, io, file_path, &diags);
    defer loaded.deinit(gpa);

    try std.testing.expect(diags.items.len > 0);
}

test "loadFile accepts an exactly-at-cap file and refuses one byte over" {
    // #447: the 32 KiB cap is enforced on the READ result, not on the stat's
    // size — the file can grow between the stat and the read, and a
    // stat-sized buffer turned that race into a misleading EndOfStream
    // diagnostic. The buffer is one byte larger than the cap so an
    // exactly-at-cap file parses and an over-cap file is detectable.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const test_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(test_dir);

    // {"theme":"…"}: prefix+suffix is 12 bytes, the theme fills the rest.
    const at_cap = try std.fmt.allocPrint(gpa, "{{\"theme\":\"{s}\"}}", .{"a" ** (max_config_bytes - 12)});
    defer gpa.free(at_cap);
    try std.testing.expectEqual(max_config_bytes, at_cap.len);
    const at_cap_path = try std.fs.path.join(gpa, &.{ test_dir, "at_cap.json" });
    defer gpa.free(at_cap_path);
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = at_cap_path, .data = at_cap });

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var loaded = try loadFile(gpa, io, at_cap_path, &sink);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    try std.testing.expectEqual(@as(usize, max_config_bytes - 12), loaded.theme.?.len);

    // One byte over the cap: refused with FileTooBig, not a read error.
    const over_cap = try std.fmt.allocPrint(gpa, "{{\"theme\":\"{s}\"}}", .{"a" ** (max_config_bytes - 11)});
    defer gpa.free(over_cap);
    try std.testing.expectEqual(max_config_bytes + 1, over_cap.len);
    const over_cap_path = try std.fs.path.join(gpa, &.{ test_dir, "over_cap.json" });
    defer gpa.free(over_cap_path);
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = over_cap_path, .data = over_cap });

    var over_sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (over_sink.items) |*d| d.deinit(gpa);
        over_sink.deinit(gpa);
    }
    var refused = try loadFile(gpa, io, over_cap_path, &over_sink);
    defer refused.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), over_sink.items.len);
    try std.testing.expectEqualStrings("FileTooBig", over_sink.items[0].config_parse_error.reason);
    try std.testing.expectEqual(@as(?[]u8, null), refused.theme);
}

test "loadFile reports a non-file config path with one diagnostic" {
    // #447: stat the path and name the problem when config.json is not a
    // regular file. Whether openFile itself rejects a directory first is
    // platform-dependent; either way the caller sees exactly one diagnostic
    // and an empty config, never a parse error or a hang.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const test_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(test_dir);

    const dir_path = try std.fs.path.join(gpa, &.{ test_dir, "config.json" });
    defer gpa.free(dir_path);
    try std.Io.Dir.createDirPath(.cwd(), io, dir_path);

    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    var loaded = try loadFile(gpa, io, dir_path, &sink);
    defer loaded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), sink.items.len);
    try std.testing.expect(loaded.theme == null);
    try std.testing.expectEqual(@as(?Provider, null), loaded.providerFromName());
}

test "load executes validate and surfaces diagnostics for invalid schema version" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const fake_home = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(fake_home);
    const fake_cwd = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path, "project" });
    defer gpa.free(fake_cwd);

    const config_dir = try globalConfigPath(gpa, fake_home);
    defer gpa.free(config_dir);
    const dirname = std.fs.path.dirname(config_dir).?;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);

    const v3_json = "{\"version\":\"3.0.0\"}";
    {
        var file = try std.Io.Dir.createFile(.cwd(), io, config_dir, .{ .truncate = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(v3_json);
        try writer.interface.flush();
    }

    const env: TestEnv = .{ .entries = &.{} };
    var res = try load(gpa, io, fake_cwd, fake_home, env);
    defer res.deinit(gpa);

    try std.testing.expect(res.diagnostics.len > 0);
    var found_version_diag = false;
    for (res.diagnostics) |d| {
        switch (d) {
            .config_parse_error => |e| {
                if (std.mem.eql(u8, e.path, "version")) found_version_diag = true;
            },
            else => {},
        }
    }
    try std.testing.expect(found_version_diag);
}

test "validate captures both invalid semver and invalid base_url without early return" {
    const gpa = std.testing.allocator;
    var cfg: Config = .{
        .version = try gpa.dupe(u8, "not-a-semver"),
        .base_url = try gpa.dupe(u8, "ftp://example.com"),
    };
    defer cfg.deinit(gpa);

    const diags = try cfg.validate(gpa);
    defer {
        for (diags) |*d| d.deinit(gpa);
        gpa.free(diags);
    }

    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "applyMcpServerOverlay updates existing server transport without memory leaks" {
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);

    var initial_args = try gpa.alloc([]u8, 1);
    initial_args[0] = try gpa.dupe(u8, "run");
    var initial_server: McpServerConfig = .{
        .name = try gpa.dupe(u8, "test-mcp"),
        .enabled = true,
        .transport = .{ .stdio = .{
            .command = try gpa.dupe(u8, "python"),
            .args = initial_args,
        } },
    };
    defer initial_server.deinit(gpa);
    try applyMcpServerOverlay(gpa, &target, initial_server);

    // Now update the same server to SSE with headers
    var sse_headers = try gpa.alloc(McpHeader, 1);
    sse_headers[0] = .{
        .name = try gpa.dupe(u8, "Authorization"),
        .value = try gpa.dupe(u8, "Bearer token"),
    };
    var update_server: McpServerConfig = .{
        .name = try gpa.dupe(u8, "test-mcp"),
        .enabled = false,
        // The update explicitly disables the server — like a parsed layer
        // carrying `"enabled": false`, it must carry the presence flag
        // (#447) or the overlay would inherit the target's enabled=true.
        .enabled_is_set = true,
        .transport = .{ .sse = .{
            .url = try gpa.dupe(u8, "https://mcp.example.com"),
            .headers = sse_headers,
        } },
    };
    defer update_server.deinit(gpa);
    try applyMcpServerOverlay(gpa, &target, update_server);

    try std.testing.expectEqual(@as(usize, 1), target.mcp_servers.len);
    try std.testing.expectEqual(false, target.mcp_servers[0].enabled);
    switch (target.mcp_servers[0].transport) {
        .sse => |s| {
            try std.testing.expectEqualStrings("https://mcp.example.com", s.url);
            try std.testing.expectEqual(@as(usize, 1), s.headers.len);
            try std.testing.expectEqualStrings("Authorization", s.headers[0].name);
        },
        .stdio => unreachable,
    }
}

test "applyMcpServerOverlay: fields the update omits inherit the lower layer" {
    // #447: the overlay wholesale-replaces the server via clone, so a layer
    // that re-lists a server without `enabled` / `requestTimeoutMs` used to
    // reset them to the parse defaults (enabled=true, timeout=null → client
    // default 30s), clobbering a lower layer's explicit values.
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);

    var lower: McpServerConfig = .{
        .name = try gpa.dupe(u8, "srv"),
        .enabled = false,
        .enabled_is_set = true, // parse-shaped: the key was carried
        .request_timeout_ms = 5_000,
        .transport = .{ .stdio = .{ .command = try gpa.dupe(u8, "old") } },
    };
    defer lower.deinit(gpa);
    try applyMcpServerOverlay(gpa, &target, lower);

    // Re-listing without the keys: transport is replaced, scalars inherit.
    var re_listing: McpServerConfig = .{
        .name = try gpa.dupe(u8, "srv"),
        .enabled = true, // parse default — flag NOT set
        .transport = .{ .stdio = .{ .command = try gpa.dupe(u8, "new") } },
    };
    defer re_listing.deinit(gpa);
    try applyMcpServerOverlay(gpa, &target, re_listing);

    try std.testing.expectEqual(@as(usize, 1), target.mcp_servers.len);
    try std.testing.expectEqual(false, target.mcp_servers[0].enabled);
    try std.testing.expect(target.mcp_servers[0].enabled_is_set);
    try std.testing.expectEqual(@as(?u32, 5_000), target.mcp_servers[0].request_timeout_ms);
    try std.testing.expectEqualStrings("new", target.mcp_servers[0].transport.stdio.command);

    // An update carrying `enabled: true` explicitly (flag set) restores the
    // default over the lower layer's non-default — the whole point of the
    // presence flag.
    var enabling: McpServerConfig = .{
        .name = try gpa.dupe(u8, "srv"),
        .enabled = true,
        .enabled_is_set = true,
        .transport = .{ .stdio = .{ .command = try gpa.dupe(u8, "new") } },
    };
    defer enabling.deinit(gpa);
    try applyMcpServerOverlay(gpa, &target, enabling);
    try std.testing.expectEqual(true, target.mcp_servers[0].enabled);
    // The inherited timeout survives a second wholesale replace too.
    try std.testing.expectEqual(@as(?u32, 5_000), target.mcp_servers[0].request_timeout_ms);
}

test "applyPluginOverlay: update without enabled keeps the lower layer's value" {
    // #447: same defect class as the MCP server overlay — the unconditional
    // `plugin.enabled = updates.enabled` let a re-listing layer's parse
    // default (true) re-enable a lower layer's disabled plugin.
    const gpa = std.testing.allocator;
    var target: Config = .{};
    defer target.deinit(gpa);

    var lower: PluginConfig = .{
        .name = try gpa.dupe(u8, "plug"),
        .enabled = false,
        .enabled_is_set = true, // parse-shaped
    };
    defer lower.deinit(gpa);
    try applyPluginOverlay(gpa, &target, lower);

    var re_listing: PluginConfig = .{ .name = try gpa.dupe(u8, "plug") };
    defer re_listing.deinit(gpa);
    try applyPluginOverlay(gpa, &target, re_listing);
    try std.testing.expectEqual(false, target.plugins[0].enabled);

    var enabling: PluginConfig = .{
        .name = try gpa.dupe(u8, "plug"),
        .enabled = true,
        .enabled_is_set = true,
    };
    defer enabling.deinit(gpa);
    try applyPluginOverlay(gpa, &target, enabling);
    try std.testing.expectEqual(true, target.plugins[0].enabled);
}

test "mergeLayers: re-listing an mcp server without enabled keeps it disabled" {
    // End-to-end #447 shape: global disables a server, a higher layer
    // re-lists it (transport-only), the disabled state must survive the
    // merge AND the rewrite.
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var global = try parseFile(gpa, "<global>", "{\"mcpServers\":{\"a\":{\"command\":\"old\",\"enabled\":false}}}", &sink);
    defer global.deinit(gpa);
    var project = try parseFile(gpa, "<project>", "{\"mcpServers\":{\"a\":{\"command\":\"new\"}}}", &sink);
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), merged.mcp_servers.len);
    try std.testing.expectEqual(false, merged.mcp_servers[0].enabled);
    try std.testing.expectEqualStrings("new", merged.mcp_servers[0].transport.stdio.command);

    // Serialize keeps writing the explicit false so a later save does not
    // silently re-enable the server.
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try serialize(gpa, &buf.writer, merged);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"enabled\":false") != null);
}

test "mergeLayers: re-listing a plugin without enabled keeps it disabled" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer sink.deinit(gpa);

    var global = try parseFile(gpa, "<global>", "{\"plugins\":{\"plug\":{\"enabled\":false}}}", &sink);
    defer global.deinit(gpa);
    var project = try parseFile(gpa, "<project>", "{\"plugins\":{\"plug\":{\"settings\":\"{\\\"x\\\":1}\"}}}", &sink);
    defer project.deinit(gpa);

    var merged = try mergeLayers(gpa, &.{ global, project });
    defer merged.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), merged.plugins.len);
    try std.testing.expectEqual(false, merged.plugins[0].enabled);
    try std.testing.expectEqualStrings("{\"x\":1}", merged.plugins[0].settings);
}

test "applyProviderModelsOverlay updates reasoning options without memory leak" {
    const gpa = std.testing.allocator;
    var target: ProviderConfig = .{
        .name = try gpa.dupe(u8, "provider"),
        .provider = .openai,
    };
    defer target.deinit(gpa);

    var init_opts = try gpa.alloc(ReasoningEffort, 1);
    init_opts[0] = .low;
    var init_models = try gpa.alloc(ProviderModel, 1);
    init_models[0] = .{
        .id = try gpa.dupe(u8, "model-1"),
        .reasoning_options = init_opts,
    };
    target.models = init_models;

    const new_opts = [_]ReasoningEffort{ .high, .max };
    const update_models = [_]ProviderModel{
        .{
            .id = try gpa.dupe(u8, "model-1"),
            .reasoning_options = &new_opts,
        },
    };
    defer gpa.free(update_models[0].id);

    try applyProviderModelsOverlay(gpa, &target, &update_models);

    try std.testing.expectEqual(@as(usize, 1), target.models.len);
    try std.testing.expectEqual(@as(usize, 2), target.models[0].reasoning_options.len);
    try std.testing.expectEqual(ReasoningEffort.high, target.models[0].reasoning_options[0]);
    try std.testing.expectEqual(ReasoningEffort.max, target.models[0].reasoning_options[1]);
}

test "parseFile skips MCP SSE headers with CR/LF in name or value (#405)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const json =
        \\{
        \\  "mcpServers": {
        \\    "srv": {
        \\      "url": "https://example.com/mcp",
        \\      "headers": {
        \\        "X-Good": "ok",
        \\        "X-BadVal": "abc\r\nX-Injected: yes",
        \\        "X-Bad\r\nName": "val"
        \\      }
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    const headers = cfg.mcp_servers[0].transport.sse.headers;
    try std.testing.expectEqual(@as(usize, 1), headers.len);
    try std.testing.expectEqualStrings("X-Good", headers[0].name);
    try std.testing.expectEqualStrings("ok", headers[0].value);
    try std.testing.expectEqual(@as(usize, 2), sink.items.len);
}

test "writeConfigFile writes owner-only 0600 permissions on POSIX (#406)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dir_path);
    const cfg_path = try std.fs.path.join(gpa, &.{ dir_path, "config.json" });
    defer gpa.free(cfg_path);

    var cfg: Config = .{};
    cfg.database_auth_token = try gpa.dupe(u8, "secret-token");
    defer cfg.deinit(gpa);

    try writeConfigFile(gpa, io, cfg_path, cfg);

    var file = try std.Io.Dir.openFile(.cwd(), io, cfg_path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "parseFile preserves valid settings on bad responsePolicy, wrong-typed section, and camelCase fallback (#407)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }
    const json =
        \\{
        \\  "theme": "nord",
        \\  "baseURL": 123,
        \\  "base_url": "https://fallback.example/v1",
        \\  "mcpServers": [],
        \\  "providers": {
        \\    "openai": {
        \\      "responsePolicy": { "thinking": "invalid_kind" }
        \\    }
        \\  }
        \\}
    ;
    var cfg = try parseFile(gpa, "<test>", json, &sink);
    defer cfg.deinit(gpa);
    try std.testing.expectEqualStrings("nord", cfg.theme.?);
    try std.testing.expectEqualStrings("https://fallback.example/v1", cfg.base_url.?);
    try std.testing.expectEqual(@as(usize, 1), cfg.providers.len);
    try std.testing.expectEqual(@as(usize, 2), sink.items.len);
}

test "isValidDatabaseUrl accepts https/loopback and rejects lookalike hosts" {
    try std.testing.expect(isValidDatabaseUrl("https://db.example.com"));
    try std.testing.expect(isValidDatabaseUrl("libsql://db.turso.io"));
    try std.testing.expect(isValidDatabaseUrl("http://127.0.0.1:8080/db"));
    try std.testing.expect(isValidDatabaseUrl("http://localhost:3000"));
    try std.testing.expect(isValidDatabaseUrl("http://[::1]:8080"));
    try std.testing.expect(!isValidDatabaseUrl("http://evil.com/db"));
    try std.testing.expect(!isValidDatabaseUrl("http://localhost.evil.com/db"));
    try std.testing.expect(!isValidDatabaseUrl("http://127.0.0.1.evil.com/db"));
    try std.testing.expect(!isValidDatabaseUrl("http://localhost@evil.com/db"));
}

test "applyTuiOverlay preserves maxContentWidth across layer merges" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }

    var base = try parseFile(gpa, "<global>",
        \\{ "tui": { "maxContentWidth": 100 } }
    , &sink);
    defer base.deinit(gpa);

    var project = try parseFile(gpa, "<project>",
        \\{ "tui": { "density": "compact" } }
    , &sink);
    defer project.deinit(gpa);

    var merged: Config = .{};
    defer merged.deinit(gpa);
    try applyConfigOverlay(gpa, &merged, base);
    try applyConfigOverlay(gpa, &merged, project);

    try std.testing.expectEqual(@as(u16, 100), merged.tui.max_content_width);
    try std.testing.expect(merged.tui.max_content_width_is_set);

    // Explicit reset to 0 in a higher layer overrides the lower layer.
    var override_layer = try parseFile(gpa, "<override>",
        \\{ "tui": { "maxContentWidth": 0 } }
    , &sink);
    defer override_layer.deinit(gpa);
    try applyConfigOverlay(gpa, &merged, override_layer);
    try std.testing.expectEqual(@as(u16, 0), merged.tui.max_content_width);
    try std.testing.expect(merged.tui.max_content_width_is_set);
}

test "applyConfigOverlay does not double-free owned fields on OOM" {
    const gpa = std.testing.allocator;

    var target: Config = .{};
    defer target.deinit(gpa);
    target.provider_name = try gpa.dupe(u8, "openai");
    target.toast.position = try gpa.dupe(u8, "top-right");
    target.tui.custom_themes_dir = try gpa.dupe(u8, "/themes/old");
    target.tui.light_theme = try gpa.dupe(u8, "latte");
    target.tui.dark_theme = try gpa.dupe(u8, "mocha");

    var updates: Config = .{};
    defer updates.deinit(gpa);
    updates.toast.position = try gpa.dupe(u8, "bottom-left");
    updates.tui.custom_themes_dir = try gpa.dupe(u8, "/themes/new");
    updates.tui.light_theme = try gpa.dupe(u8, "day");
    updates.tui.dark_theme = try gpa.dupe(u8, "night");

    // Fail on the very first allocation during overlay merge; existing fields
    // must remain valid and intact so target.deinit(gpa) does not double-free.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, applyConfigOverlay(failing.allocator(), &target, updates));
    try std.testing.expectEqualStrings("top-right", target.toast.position.?);
    try std.testing.expectEqualStrings("/themes/old", target.tui.custom_themes_dir.?);
    try std.testing.expectEqualStrings("latte", target.tui.light_theme.?);
    try std.testing.expectEqualStrings("mocha", target.tui.dark_theme.?);
}

test "serializeConfig preserves tui section when only density, maxContentWidth, or showTurnTimestamps is set" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }

    // Case 1: only density
    {
        var cfg = try parseFile(gpa, "<test>",
            \\{ "tui": { "density": "compact" } }
        , &sink);
        defer cfg.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try serialize(gpa, &out.writer, cfg);
        var reparsed = try parseFile(gpa, "<reparsed>", out.written(), &sink);
        defer reparsed.deinit(gpa);
        try std.testing.expectEqual(@as(@TypeOf(reparsed.tui.density), .compact), reparsed.tui.density);
        try std.testing.expect(reparsed.tui.density_is_set);
    }

    // Case 2: only maxContentWidth
    {
        var cfg = try parseFile(gpa, "<test>",
            \\{ "tui": { "maxContentWidth": 100 } }
        , &sink);
        defer cfg.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try serialize(gpa, &out.writer, cfg);
        var reparsed = try parseFile(gpa, "<reparsed>", out.written(), &sink);
        defer reparsed.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 100), reparsed.tui.max_content_width);
        try std.testing.expect(reparsed.tui.max_content_width_is_set);
    }

    // Case 3: only showTurnTimestamps
    {
        var cfg = try parseFile(gpa, "<test>",
            \\{ "tui": { "showTurnTimestamps": true } }
        , &sink);
        defer cfg.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try serialize(gpa, &out.writer, cfg);
        var reparsed = try parseFile(gpa, "<reparsed>", out.written(), &sink);
        defer reparsed.deinit(gpa);
        try std.testing.expect(reparsed.tui.show_turn_timestamps);
        try std.testing.expect(reparsed.tui.show_turn_timestamps_is_set);
    }

    // Case 4: only maxRetainedMessages (#832)
    {
        var cfg = try parseFile(gpa, "<test>",
            \\{ "tui": { "maxRetainedMessages": 500 } }
        , &sink);
        defer cfg.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try serialize(gpa, &out.writer, cfg);
        var reparsed = try parseFile(gpa, "<reparsed>", out.written(), &sink);
        defer reparsed.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 500), reparsed.tui.max_retained_messages);
        try std.testing.expect(reparsed.tui.max_retained_messages_is_set);
    }
}

test "parseTui accepts maxRetainedMessages 0 as unbounded and round-trips it (#832)" {
    const gpa = std.testing.allocator;

    const zero_json =
        \\{"maxRetainedMessages":0}
    ;
    var zero_parsed = try std.json.parseFromSlice(std.json.Value, gpa, zero_json, .{});
    defer zero_parsed.deinit();
    const zero_tui = try parseTui(gpa, zero_parsed.value);
    try std.testing.expectEqual(@as(u32, 0), zero_tui.max_retained_messages);
    try std.testing.expect(zero_tui.max_retained_messages_is_set);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeTui(&out.writer, zero_tui);
    // The explicit 0 must survive a save, not collapse back to the default.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"maxRetainedMessages\":0") != null);
}

test "applyTuiOverlay preserves maxRetainedMessages across layer merges (#832)" {
    const gpa = std.testing.allocator;
    var sink: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (sink.items) |*d| d.deinit(gpa);
        sink.deinit(gpa);
    }

    var base = try parseFile(gpa, "<global>",
        \\{ "tui": { "maxRetainedMessages": 500 } }
    , &sink);
    defer base.deinit(gpa);

    // A higher layer that omits the key inherits the lower layer's value.
    var project = try parseFile(gpa, "<project>",
        \\{ "tui": { "density": "compact" } }
    , &sink);
    defer project.deinit(gpa);

    var merged: Config = .{};
    defer merged.deinit(gpa);
    try applyConfigOverlay(gpa, &merged, base);
    try applyConfigOverlay(gpa, &merged, project);

    try std.testing.expectEqual(@as(u32, 500), merged.tui.max_retained_messages);
    try std.testing.expect(merged.tui.max_retained_messages_is_set);

    // An explicit value in a higher layer (including the unbounded 0)
    // overrides the inherited one.
    var override = try parseFile(gpa, "<override>",
        \\{ "tui": { "maxRetainedMessages": 0 } }
    , &sink);
    defer override.deinit(gpa);
    try applyConfigOverlay(gpa, &merged, override);
    try std.testing.expectEqual(@as(u32, 0), merged.tui.max_retained_messages);
    try std.testing.expect(merged.tui.max_retained_messages_is_set);
}
