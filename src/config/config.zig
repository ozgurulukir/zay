//! Zay's resolved preferences record and its layered loader.
//! Four sources, field-merged, later overrides earlier:
//!   1. built-in defaults
//!   2. global  `<home>/.config/zay/config.json`
//!   3. project `<cwd>/.zay/config.json`
//!   4. env vars: OPENAI_BASE_URL, OPENAI_API_KEY, OPENAI_MODEL,
//!                ZAY_USE_RESPONSES_ENDPOINT, ZAY_BASH_CLASSIFIER_URL
//!
//! `model` is a `<provider>/<model-id>` selection string. Model-specific
//! fields such as `reasoningEffort` live under `providers.<provider>.models`.
//!
//! This file is the public facade: types live here, provider/model types in
//! provider.zig, MCP types in mcp.zig, and all parse/serialize/IO/merge logic
//! in parse.zig.

const std = @import("std");

const assert = std.debug.assert;

const provider_types = @import("provider.zig");
const mcp_types = @import("mcp.zig");
const plugin_types = @import("plugin.zig");
const database_backend = @import("database_backend.zig");
const parse_mod = @import("parse.zig");
const context_assembly = @import("../context/assembly.zig");

// --- Provider & model re-exports ---

pub const Provider = provider_types.Provider;
pub const AdapterKind = provider_types.AdapterKind;
pub const Model = provider_types.Model;
pub const BaseUrl = provider_types.BaseUrl;
pub const ReasoningSetting = provider_types.ReasoningSetting;
pub const ProviderModel = provider_types.ProviderModel;
pub const ProviderHeader = provider_types.ProviderHeader;
pub const max_provider_headers = provider_types.max_provider_headers;
pub const expandProviderHeaders = provider_types.expandProviderHeaders;
pub const ProviderConfig = provider_types.ProviderConfig;
pub const ModelSelectionRef = provider_types.ModelSelectionRef;
pub const ModelSelection = provider_types.ModelSelection;
pub const catalogueProviders = provider_types.catalogueProviders;
pub const allBuiltinLabels = provider_types.allBuiltinLabels;
pub const providers_by_name = provider_types.providers_by_name;

// --- MCP re-exports ---

pub const McpHeader = mcp_types.McpHeader;
pub const McpServerConfig = mcp_types.McpServerConfig;
pub const cloneHeaders = mcp_types.cloneHeaders;
pub const freeHeaders = mcp_types.freeHeaders;
pub const mcpServerFromUrl = mcp_types.mcpServerFromUrl;
pub const expandMcpServer = mcp_types.expandMcpServer;

// --- Plugin config re-exports ---

pub const PluginConfig = plugin_types.PluginConfig;

// --- Parse / serialize / IO re-exports ---

pub const load = parse_mod.load;
pub const loadInto = parse_mod.loadInto;
pub const syncModelSelectionFromLegacy = parse_mod.syncModelSelectionFromLegacy;
pub const writeGlobal = parse_mod.writeGlobal;
pub const readGlobal = parse_mod.readGlobal;
pub const mergeAndWriteGlobal = parse_mod.mergeAndWriteGlobal;
pub const readProject = parse_mod.readProject;
pub const writeProject = parse_mod.writeProject;
pub const mergeAndWriteProject = parse_mod.mergeAndWriteProject;
pub const removeProjectPlugin = parse_mod.removeProjectPlugin;
pub const projectConfigExists = parse_mod.projectConfigExists;
pub const globalConfigPath = parse_mod.globalConfigPath;
/// Shared with the settings editor's write-time check so both sides count
/// the same unit (UTF-8 code points) against the same limit.
pub const max_system_prompt_chars = parse_mod.max_system_prompt_chars;

// --- Types owned by this file ---

/// Default cap on concurrent LLM requests across all lanes when the config
/// knob is unset. Single lane (1 request at a time) is unaffected; 2 lets a
/// lane stream while bounding the burst that saturates the provider. Mirrors
/// `request_limiter.default_permits`.
pub const default_max_concurrent_requests: u32 = 2;

/// Default per-turn bound on LLM→tool iterations. The parse layer accepts
/// 1–1000 and drops out-of-range values; this is the value used when the
/// knob is unset.
pub const default_tool_call_limit_per_turn: u32 = 100;

/// Default retry budget for transient HTTP head errors (429 + 5xx) when
/// `context.maxRetries` is unset. Mirrors `ai.default_max_retries`.
pub const default_max_retries: u32 = 2;

/// Default exponential-backoff base delay in milliseconds when
/// `context.retryBaseDelayMs` is unset. Mirrors `ai.default_retry_base_delay_ms`.
pub const default_retry_base_delay_ms: u32 = 500;

/// Context window management and automatic compaction policy.
/// Serialized as `"context"` in JSON (camelCase keys inside).
pub const ContextSettings = struct {
    /// Explicit context window override in tokens. When set, overrides
    /// the model catalogue lookup (useful for local Ollama/LMStudio).
    override_context_window: ?u32 = null,
    /// Maximum tokens per single model generation turn.
    max_output_tokens: ?u32 = null,
    /// Upper bound on parallel tool calls accepted from the model.
    /// Providers exceeding this get a logged error. Default 16.
    max_parallel_tool_calls: ?u32 = null,
    /// Socket read timeout in seconds for streaming responses.
    /// Prevents indefinite hangs when the server stops mid-stream.
    request_timeout_seconds: ?u32 = null,
    /// Maximum retries for transient HTTP head errors (429 rate limits and
    /// 5xx server failures). Null = `default_max_retries` (2). 0 disables
    /// retries; parse accepts 0–10 and drops out-of-range values.
    max_retries: ?u32 = null,
    /// Base delay in milliseconds for exponential retry backoff. Null =
    /// `default_retry_base_delay_ms` (500 ms). Parse accepts 0–8000 (the
    /// `http.retry_max_delay_ms` ceiling) and drops out-of-range values.
    retry_base_delay_ms: ?u32 = null,
    /// Maximum number of LLM requests in flight across ALL lanes at once.
    /// Lanes each run their own worker + HTTP client, so without this cap N
    /// active lanes fire N independent requests at the provider, which
    /// degrades or rate-limits the burst (every lane slows down together).
    /// Null = `default_max_concurrent_requests`. 1 serializes requests.
    max_concurrent_requests: ?u32 = null,
    /// Disable provider prompt-caching fields entirely. When true, neither
    /// top-level `cache_control` nor native `session_id` (OpenRouter) nor
    /// `prompt_cache_key` (OpenAI) is emitted, regardless of the resolved
    /// wire dialect — in both the chat-completions client and the Responses
    /// API client. Use for providers/models that reject these fields with
    /// HTTP 400 (some OpenRouter `:free` / gateway-fronted models — kimi,
    /// inclusionai/ling).
    disable_prompt_cache: ?bool = null,
    /// Upper bound on LLM→tool iterations (one assistant batch of tool calls
    /// = one iteration) within a single turn. A runaway model loop terminates
    /// the turn instead of spinning forever. Null = default (100); parse
    /// accepts 1–1000 and drops out-of-range values.
    tool_call_limit_per_turn: ?u32 = null,
    /// When true (default), reaching `tool_call_limit_per_turn` does NOT fail
    /// the turn: the loop exits cleanly, queued user messages are delivered,
    /// a continuation hint is left in history, and a typed event lets the
    /// TUI render a resumable notice. When false, the turn ends with
    /// `error.ToolCallLimit` as in previous releases.
    soft_stop_on_tool_call_limit: ?bool = null,
    /// When true (default), a response terminated by the provider's output
    /// token cap (chat-completions `finish_reason=length`, or the Responses
    /// API's `response.incomplete` with `incomplete_details.reason =
    /// max_output_tokens`) with no tool calls is continued ONCE
    /// automatically: a continuation hint is appended and the model
    /// re-requested inside the same turn. Providers whose default completion
    /// budget severs the tool_call section after the prose (half-finished
    /// tool calls) otherwise end the turn silently as a text-only message.
    /// When false, the cut only surfaces as a transcript notice.
    auto_continue_on_length_cut: ?bool = null,
    compaction: CompactionSettings = .{},
};

/// Automatic context summarization policy when approaching the model
/// context window limit. All fields have sensible defaults matching
/// the previous hardcoded constants in compaction.zig.
pub const CompactionSettings = struct {
    /// Enable automatic context compaction before reaching limits.
    auto: bool = true,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default (#447). Parse sets
    /// these `_is_set` flags only when the JSON key was present; the merge
    /// overlay applies the field only when the flag is set, so a higher layer
    /// that omits the key no longer resets it, while an explicit default CAN
    /// restore it. Serialization treats a set flag as non-default so the
    /// explicit value survives a save.
    auto_is_set: bool = false,
    /// Fraction of context window (0.1–0.9) that triggers compaction. The swap
    /// watermark is derived as threshold + 0.20 (capped at 0.95); values above
    /// 0.90 would let the swap watermark fall below the start watermark, so
    /// parse clamps to this ceiling (C3).
    threshold: f64 = 0.75,
    /// Recent conversation tokens retained verbatim alongside the summary.
    keep_recent_tokens: u32 = 8_000,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default.
    threshold_is_set: bool = false,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default.
    keep_recent_tokens_is_set: bool = false,
    /// Number of recent tool-result turns left alone by historical pruning.
    /// New outputs are already bounded by `tool_output_cap_bytes`; older full
    /// results from existing history are pruned to that same cap. Minimum 1.
    keep_recent_tool_turns: u32 = context_assembly.default_keep_recent_tool_turns,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default.
    keep_recent_tool_turns_is_set: bool = false,
    /// Shared byte cap for model-facing tool output and historical tool-result
    /// pruning. Larger results are saved in the active session and represented
    /// by a head+tail preview with retrieval instructions. Minimum 4 KiB.
    tool_output_cap_bytes: u32 = context_assembly.default_historical_tool_cap_bytes,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default.
    tool_output_cap_bytes_is_set: bool = false,
    /// Replace image blocks in OLDER user messages with a deterministic
    /// re-mention stub when assembling each request (#122) — only the newest
    /// user message keeps its images. Saves the base64 re-upload every
    /// follow-up turn; the model can re-attach any image by @-mentioning the
    /// path named in the stub. Disable for providers that keep server-side
    /// image state or when every image must stay attached.
    evict_history_images: bool = true,
    /// Tracks whether the config layer explicitly supplied this setting so it
    /// can override an inherited value with the default.
    evict_history_images_is_set: bool = false,
};

/// Toast notification settings for the generic toast bus. All fields are
/// optional so a default config omits the section entirely.
pub const ToastSettings = struct {
    /// Master switch. When false, no toasts are shown.
    enabled: ?bool = null,
    /// Auto-dismiss delay in milliseconds. Out-of-range values are dropped
    /// (left null) at parse, not clamped — a typo can't produce a
    /// never-dismissing toast. Valid band: [500, 30000].
    duration_ms: ?u32 = null,
    /// Max toasts stacked at once. Out-of-range values are dropped (left
    /// null) at parse, not clamped. Valid band: [1, 5].
    max_visible: ?u8 = null,
    /// Corner position. Only "top-right" is supported today.
    position: ?[]u8 = null,
};

/// How fuzzy-matched runes are styled in the search pickers.
pub const FuzzyHighlightStyle = enum { accent, bold, underline };

/// Multi-lane layout arrangement when more than one lane is open.
pub const SplitMode = enum {
    /// 1:1 full-height split: left = driver (lane 0), right = focused worker.
    dual,
    /// 2x2 tiled grid showing all open lanes simultaneously (legacy split).
    grid,
    /// Single active-lane pane (legacy fullscreen).
    tab,
};

pub const AnimationsMode = enum {
    full,
    reduced,
    off,
};

pub const TranscriptDensity = enum {
    comfortable,
    compact,
};

pub const max_content_width_min: u16 = 40;
pub const max_content_width_max: u16 = 500;

/// TUI appearance, live theme preview, and picker settings.
///
/// Every scalar field carries a paired `<field>_is_set` flag (#447): parse
/// sets the flag only when the JSON key was present, the merge overlay
/// applies the field only when the flag is set, and serialization treats a
/// set flag as non-default. A layer that omits a key no longer resets it to
/// the built-in default, while a layer that writes the default value
/// explicitly can restore it over a lower layer's non-default value — and
/// an explicit default survives a save. `custom_themes_dir` needs no flag:
/// its optionality already encodes presence.
pub const TuiSettings = struct {
    /// Recolor the UI live while browsing themes in the /theme picker.
    theme_live_preview: bool = true,
    theme_live_preview_is_set: bool = false,
    /// Optional directory containing user theme JSON files. When set, it
    /// REPLACES the default scan of `~/.config/zay/themes/` and
    /// `.zay/themes/`. Owned when parsed from disk.
    custom_themes_dir: ?[]u8 = null,
    /// Light theme to use when terminal background is light and theme is "auto". Owned.
    light_theme: ?[]u8 = null,
    /// Dark theme to use when terminal background is dark and theme is "auto". Owned.
    dark_theme: ?[]u8 = null,
    /// Disable color styling, rendering in monochrome mode with text attributes only.
    no_color: bool = false,
    no_color_is_set: bool = false,
    /// Highlight matching characters in search pickers.
    fuzzy_highlight: bool = true,
    fuzzy_highlight_is_set: bool = false,
    /// Style of matched runes: 'accent', 'bold', or 'underline'.
    fuzzy_highlight_style: FuzzyHighlightStyle = .accent,
    fuzzy_highlight_style_is_set: bool = false,
    /// Multi-lane layout arrangement when multiple lanes are open.
    split_mode: SplitMode = .dual,
    split_mode_is_set: bool = false,
    /// Minimum terminal column width required to trigger split layout.
    min_split_width: u16 = 140,
    min_split_width_is_set: bool = false,
    /// Readable-measure cap for transcript content (issue #489): 0 fills the
    /// terminal width; a positive value caps prose/markdown at that many
    /// columns. Applied once at startup (`metrics.readable_measure_max`).
    max_content_width: u16 = 0,
    max_content_width_is_set: bool = false,
    /// Render a high-contrast accent border around the focused split column.
    highlight_focused_border: bool = true,
    highlight_focused_border_is_set: bool = false,
    /// Show real-time streaming token velocity (⚡ tok/s) in the status bar.
    show_token_velocity: bool = true,
    show_token_velocity_is_set: bool = false,
    /// Display the visual context window capacity progress bar in the status bar.
    show_context_meter: bool = true,
    show_context_meter_is_set: bool = false,
    /// Show the durable skill inventory in the status bar. Disabled by default
    /// because the inventory is also available through `/skills`.
    show_skill_inventory: bool = false,
    show_skill_inventory_is_set: bool = false,
    /// EMA smoothing coefficient for token velocity.
    velocity_smoothing_alpha: f64 = 0.35,
    velocity_smoothing_alpha_is_set: bool = false,
    /// Context usage fraction that transitions the meter to amber warning.
    context_threshold_warn: f64 = 0.70,
    context_threshold_warn_is_set: bool = false,
    /// Context usage fraction that transitions the meter to red alert.
    context_threshold_alert: f64 = 0.85,
    context_threshold_alert_is_set: bool = false,
    /// Animation detail level: 'full', 'reduced' (static logo, slow spinner, lower tick rate), or 'off' (stops animation ticks entirely).
    animations: AnimationsMode = .full,
    animations_is_set: bool = false,
    /// Transcript vertical spacing density: 'comfortable' (default) or 'compact'.
    density: TranscriptDensity = .comfortable,
    density_is_set: bool = false,
    /// Render a dim turn separator/timestamp above user messages.
    show_turn_timestamps: bool = false,
    show_turn_timestamps_is_set: bool = false,
    /// Retained-message cap for the in-memory transcript mirror (#823,
    /// knobbed in #832): past this many rows the oldest display rows are
    /// evicted (agent history, compaction, and session persistence keep
    /// the full record). `0` disables eviction (unbounded mirror).
    /// Applied at lane construction and preserved across transcript
    /// rebuilds; takes effect on the next append/rebuild after a change.
    max_retained_messages: u32 = 2000,
    max_retained_messages_is_set: bool = false,

    pub fn effectiveLightTheme(self: *const TuiSettings) []const u8 {
        return self.light_theme orelse "catppuccin_latte";
    }

    pub fn effectiveDarkTheme(self: *const TuiSettings) []const u8 {
        return self.dark_theme orelse "default";
    }
};

/// Database backend selection for session persistence and roaming sync.
/// The vocabulary lives in the leaf module so config, the session store, and
/// the schema cannot drift; see database_backend.zig.
pub const DatabaseBackendKind = database_backend.DatabaseBackendKind;

/// Default per-request HTTP timeout in seconds for remote database backends
/// (`zay_service`, `turso_http`, `d1_http`). Mirrors `db.http_transport.timeout_seconds_default`.
pub const default_database_timeout_seconds: u32 = 30;

/// Database backend configuration.
pub const DatabaseConfig = struct {
    backend: ?DatabaseBackendKind = null,
    url: ?[]u8 = null,
    auth_token: ?[]u8 = null,
    path: ?[]u8 = null,
    /// Per-request HTTP timeout in seconds for remote database backends.
    /// Null = `default_database_timeout_seconds` (30s). Parse accepts 1–300
    /// and drops out-of-range values.
    timeout_seconds: ?u32 = null,

    pub fn deinit(self: *DatabaseConfig, gpa: std.mem.Allocator) void {
        if (self.url) |u| gpa.free(u);
        if (self.auth_token) |t| gpa.free(t);
        if (self.path) |p| gpa.free(p);
        self.* = undefined;
    }

    pub fn clone(self: DatabaseConfig, gpa: std.mem.Allocator) !DatabaseConfig {
        var copy: DatabaseConfig = .{
            .backend = self.backend,
            .timeout_seconds = self.timeout_seconds,
        };
        errdefer copy.deinit(gpa);
        if (self.url) |u| copy.url = try gpa.dupe(u8, u);
        if (self.auth_token) |t| copy.auth_token = try gpa.dupe(u8, t);
        if (self.path) |p| copy.path = try gpa.dupe(u8, p);
        return copy;
    }
};

pub const Config = struct {
    /// Semantic version of the configuration schema instance.
    /// Null means the default ("2.0.0"). Stored as an owned slice
    /// when parsed from disk; the default points to static memory.
    version: ?[]u8 = null,
    /// The provider name as written in config (defaultModel prefix or
    /// providers map key). For builtins equals `provider.label()`; for
    /// custom providers it's the user-chosen name. Used for display,
    /// auth.json lookup, and providers-map matching.
    provider_name: ?[]u8 = null,
    base_url: ?[]u8 = null,
    api_key: ?[]u8 = null,
    bash_classifier_url: ?[]u8 = null,
    database_server_url: ?[]u8 = null,
    database_auth_token: ?[]u8 = null,
    database: DatabaseConfig = .{},
    model: ?Model = null,
    providers: []ProviderConfig = &.{},
    mcp_servers: []McpServerConfig = &.{},
    /// Plugin configuration. Each entry maps a plugin name to its
    /// enabled state and settings. Merged across config layers:
    /// project plugins override global plugins with the same name.
    plugins: []PluginConfig = &.{},
    use_responses_endpoint: ?bool = null,
    system_prompt: ?[]u8 = null,
    /// Name of the builtin color theme; unknown names fall back to the default
    /// theme at resolve time in `tui/style.zig`.
    theme: ?[]u8 = null,
    /// Whether to send OpenAI strict structured-outputs mode in tool
    /// definitions. Default `false` — strict mode is OpenAI-only and
    /// silently breaks function-calling on gateways (OpenRouter/Ollama/
    /// vLLM), causing the model to emit tool calls as plain text. Enable
    /// only when talking directly to the OpenAI API.
    strict_outputs: ?bool = null,
    /// Context window management and compaction policy.
    context: ContextSettings = .{},
    /// Toast notification settings (the generic toast bus).
    toast: ToastSettings = .{},
    /// TUI appearance, live preview, and picker settings.
    tui: TuiSettings = .{},
    /// Typed view of the model selection. `null` when the required
    /// fields (provider, base_url, api_key, model) aren't all set —
    /// presence is encoded in the type, not enforced at runtime.
    model_selection: ?ModelSelection = null,

    /// Runtime-only: the human-readable provider name from models.dev
    /// (e.g. "StepFun", "DeepSeek"). Set when a dynamic provider is
    /// selected; cleared when switching to a builtin. Never serialized.
    /// Falls back to `provider.label()` when null.
    dynamic_provider_name: ?[]u8 = null,

    /// Runtime-only: the provider ID used as the auth.json key
    /// (e.g. "stepfun-ai"). For dynamic providers this is `provider.id`;
    /// for config providers it equals `provider.name`. Used to resolve
    /// the stored API key on session resume.
    dynamic_provider_id: ?[]u8 = null,

    /// The default schema version written by `serialize` when
    /// `version` is null.
    pub const default_version = "2.0.0";

    /// Resolve the provider enum from the loose `provider_name` field, the same
    /// way `parseModelSelection` does. Returns null when no name is set.
    pub fn providerFromName(self: *const Config) ?Provider {
        const name = self.provider_name orelse return null;
        return providers_by_name.get(name) orelse .openai_compatible;
    }

    /// Raw (unexpanded, `{env:VAR}`-preserving) user headers configured under
    /// `providers.<name>.headers`. Empty when the provider has none. Borrowed
    /// from the config tree — expansion happens at AI-client attach time.
    pub fn providerHeadersByName(self: *const Config, name: []const u8) []const ProviderHeader {
        for (self.providers) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.headers;
        }
        return &.{};
    }

    pub fn responsePolicyForModel(self: *const Config, name: []const u8, model_id: []const u8, base_url: []const u8) @import("../ai/response_policy.zig").Policy {
        var policy = @import("../ai/response_policy.zig").Policy.resolve(name, base_url);
        for (self.providers) |entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            policy = entry.response_policy.apply(policy);
            for (entry.models) |model| {
                if (std.mem.eql(u8, model.id, model_id)) return model.response_policy.apply(policy);
            }
            return policy;
        }
        return policy;
    }

    pub fn deinit(self: *Config, gpa: std.mem.Allocator) void {
        if (self.version) |s| gpa.free(s);
        if (self.provider_name) |s| gpa.free(s);
        if (self.base_url) |s| gpa.free(s);
        if (self.api_key) |s| gpa.free(s);
        if (self.bash_classifier_url) |s| gpa.free(s);
        if (self.database_server_url) |s| gpa.free(s);
        if (self.database_auth_token) |s| gpa.free(s);
        self.database.deinit(gpa);
        if (self.model) |*m| m.deinit(gpa);
        for (self.providers) |*provider| provider.deinit(gpa);
        if (self.providers.len > 0) gpa.free(self.providers);
        for (self.mcp_servers) |*server| server.deinit(gpa);
        if (self.mcp_servers.len > 0) gpa.free(self.mcp_servers);
        for (self.plugins) |*plugin| plugin.deinit(gpa);
        if (self.plugins.len > 0) gpa.free(self.plugins);
        if (self.system_prompt) |s| gpa.free(s);
        if (self.theme) |s| gpa.free(s);
        if (self.dynamic_provider_name) |s| gpa.free(s);
        if (self.dynamic_provider_id) |s| gpa.free(s);
        if (self.toast.position) |s| gpa.free(s);
        if (self.tui.custom_themes_dir) |s| gpa.free(s);
        if (self.tui.light_theme) |s| gpa.free(s);
        if (self.tui.dark_theme) |s| gpa.free(s);
        if (self.model_selection) |*ms| ms.deinit(gpa);
        self.* = undefined;
    }

    /// Resolve the active database backend kind.
    pub fn effectiveDatabaseBackend(self: *const Config) DatabaseBackendKind {
        if (self.database.backend) |b| return b;
        if (self.database.url != null and self.database.url.?.len > 0) return .zay_service;
        if (self.database.path != null and self.database.path.?.len > 0) return .local;
        if (self.database_server_url != null and self.database_server_url.?.len > 0) return .zay_service;
        return .local;
    }

    /// Resolve the active database service URL or endpoint.
    pub fn effectiveDatabaseUrl(self: *const Config) ?[]const u8 {
        if (self.database.url) |u| {
            if (u.len > 0) return u;
        }
        if (self.database_server_url) |u| {
            if (u.len > 0) return u;
        }
        return null;
    }

    /// Resolve the active database authentication token.
    pub fn effectiveDatabaseAuthToken(self: *const Config) ?[]const u8 {
        if (self.database.auth_token) |t| {
            if (t.len > 0) return t;
        }
        if (self.database_auth_token) |t| {
            if (t.len > 0) return t;
        }
        return null;
    }

    /// Resolve custom SQLite path if configured.
    pub fn effectiveDatabasePath(self: *const Config) ?[]const u8 {
        if (self.database.path) |p| {
            if (p.len > 0) return p;
        }
        return null;
    }

    /// Resolve the configured remote database HTTP timeout in seconds, or null
    /// to use `default_database_timeout_seconds` (30s).
    pub fn effectiveDatabaseTimeoutSeconds(self: *const Config) ?u32 {
        return self.database.timeout_seconds;
    }

    pub fn validate(self: *const Config, gpa: std.mem.Allocator) ![]Diagnostic {
        var list: std.ArrayList(Diagnostic) = .empty;
        errdefer {
            for (list.items) |*d| d.deinit(gpa);
            list.deinit(gpa);
        }
        if (self.version) |v| {
            if (parse_mod.parseSemverMajor(v)) |major| {
                if (major > 2) {
                    try appendConfigError(gpa, &list, "version", "unsupported schema version {s}", .{v});
                }
            } else {
                try appendConfigError(gpa, &list, "version", "invalid semver '{s}'", .{v});
            }
        }
        if (self.base_url) |url| {
            if (url.len > 0 and !std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
                try appendConfigError(gpa, &list, "base_url", "invalid URL scheme in '{s}'", .{url});
            }
        }
        return try list.toOwnedSlice(gpa);
    }

    pub fn activeModelSelection(self: *const Config) ?ModelSelectionRef {
        if (self.model_selection) |*ms| {
            // Pointer captures (`|*|`), NOT value captures: `&b.model` must
            // point into `self.model_selection`'s own storage, which lives as
            // long as the Config does. A value capture would hand back a
            // pointer into this function's (popped) stack frame — a dangling
            // ref that reads garbage once the caller makes any further calls
            // (e.g. applyFromConfig reading `reasoning` after attaching a
            // client). Regression: switch-on-corrupt-value in ReasoningSetting.resolve.
            return switch (ms.*) {
                .builtin => |*b| ModelSelectionRef{ .builtin = .{ .provider = b.provider, .provider_name = b.provider_name, .model = &b.model } },
                .custom => |*c| ModelSelectionRef{ .custom = .{ .provider_name = c.provider_name, .base_url = c.base_url, .api_key = c.api_key, .model = &c.model } },
            };
        }
        const provider = self.providerFromName() orelse return null;
        const model_ptr = if (self.model) |*m| m else return null;
        // providerFromName() non-null ⇒ provider_name non-null (see providerFromName).
        const name = self.provider_name.?;
        if (provider == .openai_compatible) {
            return ModelSelectionRef{ .custom = .{ .provider_name = name, .base_url = self.base_url orelse "", .api_key = self.api_key orelse "", .model = model_ptr } };
        }
        return ModelSelectionRef{ .builtin = .{ .provider = provider, .provider_name = name, .model = model_ptr } };
    }
};

pub const Diagnostic = union(enum) {
    config_parse_error: ParseError,
    bad_env_model: []u8,

    pub const ParseError = struct {
        path: []u8,
        reason: []u8,

        fn deinit(self: *ParseError, gpa: std.mem.Allocator) void {
            gpa.free(self.path);
            gpa.free(self.reason);
            self.* = undefined;
        }
    };

    pub fn deinit(self: *Diagnostic, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .config_parse_error => |*e| e.deinit(gpa),
            .bad_env_model => |s| gpa.free(s),
        }
        self.* = undefined;
    }
};

/// Append a `config_parse_error` diagnostic, taking ownership of both
/// strings only on success. Each allocation carries its own `errdefer`, so
/// an OOM partway through the pair frees what was already allocated — the
/// inline two-`try` struct literal this replaces leaked `path` whenever the
/// `reason` allocation failed. Shared by `parse.zig` and `Config.validate`.
pub fn appendConfigError(
    gpa: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    path: []const u8,
    comptime reason_fmt: []const u8,
    reason_args: anytype,
) !void {
    const path_copy = try gpa.dupe(u8, path);
    errdefer gpa.free(path_copy);
    const reason = try std.fmt.allocPrint(gpa, reason_fmt, reason_args);
    errdefer gpa.free(reason);
    try diagnostics.append(gpa, .{ .config_parse_error = .{
        .path = path_copy,
        .reason = reason,
    } });
}

/// A loaded config whose tree lives in a caller-supplied arena (see
/// `loadInto`). The caller keeps owning the arena, so there is no deinit
/// for the config itself — only the gpa-owned diagnostics need releasing.
pub const LoadedConfig = struct {
    config: Config,
    diagnostics: []Diagnostic,
};

pub const LoadResult = struct {
    config: Config,
    diagnostics: []Diagnostic,
    /// Owns `config`'s memory when this result came from `load`: the merge
    /// phase allocates from this arena, so `deinit` releases the whole
    /// merged tree in one shot instead of walking `Config.deinit`. Never
    /// call `Config.deinit` on such a config — its slices are arena-owned.
    arena_state: *std.heap.ArenaAllocator,

    pub fn deinit(self: *LoadResult, gpa: std.mem.Allocator) void {
        self.arena_state.deinit();
        gpa.destroy(self.arena_state);
        for (self.diagnostics) |*d| d.deinit(gpa);
        gpa.free(self.diagnostics);
        self.* = undefined;
    }

    /// Detach the diagnostics slice so it outlives this LoadResult.
    /// Caller owns the returned slice; `deinit` after this no-ops on it.
    pub fn takeDiagnostics(self: *LoadResult) []Diagnostic {
        const out = self.diagnostics;
        self.diagnostics = &.{};
        return out;
    }
};

test "provider identity derives from provider_name" {
    const gpa = std.testing.allocator;
    // A builtin name resolves to its enum.
    var builtin: Config = .{ .provider_name = try gpa.dupe(u8, "ollama") };
    defer builtin.deinit(gpa);
    try std.testing.expectEqual(Provider.ollama, builtin.providerFromName().?);

    // A custom name (not in the builtin map) resolves to openai_compatible.
    var custom: Config = .{ .provider_name = try gpa.dupe(u8, "qwen-cloud") };
    defer custom.deinit(gpa);
    try std.testing.expectEqual(Provider.openai_compatible, custom.providerFromName().?);

    // No name set yields null.
    var empty: Config = .{};
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(?Provider, null), empty.providerFromName());
}

test "SplitMode stringToEnum round-trips" {
    try std.testing.expectEqual(SplitMode.dual, std.meta.stringToEnum(SplitMode, "dual").?);
    try std.testing.expectEqual(SplitMode.grid, std.meta.stringToEnum(SplitMode, "grid").?);
    try std.testing.expectEqual(SplitMode.tab, std.meta.stringToEnum(SplitMode, "tab").?);
    // Unknown names resolve to null (the parser falls back to `.dual`).
    try std.testing.expectEqual(@as(?SplitMode, null), std.meta.stringToEnum(SplitMode, "bogus"));
}
