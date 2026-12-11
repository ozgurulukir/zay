//! Grouped `App` state sub-structs.
//!
//! Pulled out of `tui.zig` (R3 of `_pm/Projects/tui-split`) — the central
//! `App` struct grew to 70+ fields and the per-concern state kept bleeding
//! into each other. R3 splits the state into focused sub-structs, each
//! owning one concern. R1/R2 already routed cross-module access through
//! `pub` accessors, so this refactor is internal to `tui.zig` — every
//! call site of `self.<field>` inside `tui.zig` becomes
//! `self.<sub>.<field>`.
//!
//! Behavioural identity is preserved: every field keeps its default and
//! every operation mutates the same memory, just one struct level deeper.

const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("../tui.zig");
const auth = @import("../auth/store.zig");
const modelsdev = @import("../models/registry.zig");
const job_mod = @import("job.zig");
const model_picker = @import("widgets/model_picker.zig");
const paste_stash_mod = @import("paste_stash.zig");
const tree_selector = @import("widgets/tree_selector.zig");
const model_catalogue = @import("model_catalogue.zig");
const provider_picker = @import("widgets/provider_picker.zig");
const settings_widget = @import("widgets/settings.zig");
const help_picker = @import("widgets/help_picker.zig");
const agent_worker = @import("agent_worker.zig");
const theme_picker = @import("widgets/theme_picker.zig");
const mcp_status = @import("widgets/mcp_status.zig");
const plugins_status = @import("widgets/plugins_status.zig");
const search_widget = @import("widgets/search.zig");
const links_picker = @import("widgets/links_picker.zig");
const vxfw = vaxis.vxfw;
const telemetry_mod = @import("telemetry.zig");

const MentionSearchKind = tui.MentionSearchKind;
const background_mod = @import("../background.zig");

/// State for the @-mention search popup. The logical state is a 3-arm
/// union: closed (no popup), indexing (a background scan is in flight),
/// open (a query is active with a result list). The previous flat
/// struct (active/indexing flags + always-on results/kind/query/
/// selection) allowed illegal combinations like `active = false` with
/// non-empty `results`, or `indexing = true` with no query set. The
/// new shape makes those unrepresentable.
///
/// `closed` is a tag-only variant. `indexing` carries kind + results
/// (the scan populates results as it finds matches). `open` carries
/// kind + query + results + selection. Callers switch on the variant
/// to access the payload; there's no flat-field fallback.
pub const AtSearchState = union(enum) {
    closed,
    indexing: IndexingPayload,
    open: OpenPayload,

    pub const IndexingPayload = struct {
        kind: MentionSearchKind,
        results: std.ArrayList([]const u8) = .empty,
    };

    pub const OpenPayload = struct {
        kind: MentionSearchKind,
        query: []const u8 = "",
        results: std.ArrayList([]const u8) = .empty,
        selection: u32 = 0,
        /// True when an async fuzzy search for the current `query` is still
        /// in progress. The UI may keep showing stale results until it
        /// completes.
        searching: bool = false,
        /// Optional inline error / status notice shown below the result list.
        /// Owned by the state; freed on `close`.
        notice: ?[]u8 = null,
        /// Debounce deadline for the next async search. The render loop
        /// waits until `now >= deadline` before starting/polling a search.
        debounce_deadline: ?std.Io.Timestamp = null,
        /// Hash of the query that was last submitted to `search_mod.queryAsync`.
        last_query_hash: ?u64 = null,
    };

    /// Convenience: the kind of mention being searched, regardless of
    /// which variant is active. Returns `.file` for `closed` (the
    /// default the UI uses when no popup is open).
    pub fn kind(self: AtSearchState) MentionSearchKind {
        return switch (self) {
            .closed => .file,
            .indexing => |i| i.kind,
            .open => |o| o.kind,
        };
    }

    /// Convenience: the active result list, or an empty slice when
    /// closed. Returned slice is owned by the state.
    pub fn results(self: *const AtSearchState) []const []const u8 {
        return switch (self.*) {
            .closed => &.{},
            .indexing => |*i| i.results.items,
            .open => |*o| o.results.items,
        };
    }

    /// Convenience: the mutable result list pointer, or null when
    /// closed. Used by at_search.zig to populate the list.
    pub fn resultsPtr(self: *AtSearchState) ?*std.ArrayList([]const u8) {
        return switch (self.*) {
            .closed => null,
            .indexing => |*i| &i.results,
            .open => |*o| &o.results,
        };
    }

    /// Free every owned buffer in whichever payload is active and
    /// transition to `closed`. Safe to call multiple times.
    pub fn close(self: *AtSearchState, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .closed => {},
            .indexing => |*i| {
                for (i.results.items) |path| gpa.free(path);
                i.results.deinit(gpa);
            },
            .open => |*o| {
                if (o.query.len > 0) gpa.free(o.query);
                if (o.notice) |n| gpa.free(n);
                for (o.results.items) |path| gpa.free(path);
                o.results.deinit(gpa);
            },
        }
        self.* = .closed;
    }

    /// Return true when no debounce deadline is set or it has already
    /// expired. The render loop uses this to coalesce rapid query changes.
    pub fn debounceExpired(self: *const AtSearchState, io: std.Io) bool {
        const deadline = switch (self.*) {
            .open => |o| o.debounce_deadline,
            .indexing => null,
            .closed => null,
        } orelse return true;

        const now = std.Io.Timestamp.now(io, .awake);
        return now.nanoseconds >= deadline.nanoseconds;
    }

    /// Push the debounce deadline forward by `ms` from now.
    /// No-op when the popup is not open.
    pub fn refreshDebounce(self: *AtSearchState, io: std.Io, ms: u64) void {
        if (self.* != .open) return;
        const now = std.Io.Timestamp.now(io, .awake);
        self.open.debounce_deadline = .{ .nanoseconds = now.nanoseconds + @as(i96, ms) * std.time.ns_per_ms };
    }
};

/// The three text-input widgets: the main prompt, the slash-palette
/// search, and the commit-message editor. Owns the vxfw.TextField
/// structs and their backing buffers.
pub const InputState = struct {
    input: vxfw.TextField,
    palette: vxfw.TextField,
    comment: vxfw.TextField,
    paste_stash: paste_stash_mod.PasteStash = .{},
};

/// The picker widgets other than the provider setup picker (which
/// lives on `ProviderState` so all provider-setup state has one owner):
/// file tree (overlay), model catalogue, and the settings panel.
/// Owns the per-picker state structs.
pub const PickerStates = struct {
    tree: tree_selector.TreeState,
    models: model_catalogue.ModelCatalogue = .{},
    settings: settings_widget.State = .{},
    help: help_picker.State = .{},
    mcp: mcp_status.State = .{},
    plugins: plugins_status.State = .{},
    search: search_widget.State = .{},
    theme: theme_picker.State = .{},
    links: links_picker.State = .{},
};

/// Navigation cursors and the cross-pane selection state. Owns the
/// current position in each picker/menu (command, resume, lanes,
/// transcript) plus the lane-chip hit-test rect.
pub const NavState = struct {
    pub const LanesPurpose = enum { manage, merge_dest };
    /// Sub-state of the session resume picker: browsing the list, typing a
    /// new title (rename), confirming a deletion, showing a blocked-action
    /// popup (e.g. "cannot delete active session"), or typing a local
    /// project-root path to bind a roaming session onto this host
    /// (`locating_project`). Follows the MCP `adding` pattern — a sub-state
    /// that captures all keys until submitted or cancelled.
    pub const SessionAction = enum { browsing, renaming, deleting, blocked, locating_project };
    /// How the resume picker groups sessions. `flat` shows only the current
    /// project's sessions (no grouping). `project` groups by project
    /// directory. `date` groups by date (Today, Yesterday, This Week, etc.).
    pub const ResumeGroupBy = enum { flat, project, date };

    block_nav: bool = false,
    pending_ctrl_x: bool = false,
    mouse_drag_active: bool = false,
    mouse_click_count: u8 = 0,
    mouse_last_click_ms: i64 = 0,
    mouse_last_click_row: u16 = 0,
    mouse_last_click_col: u16 = 0,
    /// Passive-motion hover target (issue #739). Null when the cursor points
    /// at nothing hoverable; the router clears it on drag start so a drag
    /// never leaves stale hover styling behind.
    hover_target: ?HoverTarget = null,
    command_selection: u32 = 0,
    command_scroll: @import("widgets/panel.zig").ListScrollState = .{},
    resume_selection: u32 = 0,
    /// How the resume picker groups sessions. Cycles through flat (current
    /// project, no grouping), project (all projects, grouped by project), and
    /// date (all projects, grouped by date).
    resume_group_by: ResumeGroupBy = .flat,
    session_action: SessionAction = .browsing,
    lanes_selection: u32 = 0,
    lanes_purpose: LanesPurpose = .manage,
    queued_selection: usize = 0,
};

/// State for the Ctrl+O background-jobs modal: the open flag, the
/// selected row, the cancel-button focus hint, and the pending-delivery
/// queue of background results to surface. The `owner_generation` is the stable
/// lane generation that owns the job (so the delivery site resolves the
/// lane via `laneByGeneration` without holding raw pointers or risking use-after-free).
pub const BackgroundModalState = struct {
    pub const BackgroundDelivery = struct {
        owner_generation: u64,
        notice: []u8,
        message: ?[]u8,
    };

    modal: bool = false,
    selection: usize = 0,
    cancel_focus: bool = false,
    /// Space-toggled live log-tail panel for the selected job (#37).
    log_expanded: bool = false,
    pending: std.ArrayList(BackgroundDelivery) = .empty,

    /// Cached modal display data (AD-2 of the draw-purity plan): the draw
    /// path renders this verbatim and never snapshots the manager or reads
    /// log files. `refreshBackgroundModalCache` (background_delivery.zig) is
    /// the ONLY writer; it runs from tick and key processing. Owned; freed
    /// by the refresher on close/invalidate and by `deinitSharedServices`.
    cache: ?Cache = null,
    /// Earliest time the cache may refresh again while the modal idles open.
    /// Key-driven changes (open/selection/expand/cancel) refresh immediately
    /// and re-arm this gate.
    next_refresh: ?std.Io.Timestamp = null,

    /// Owned snapshot of the background manager's job views plus the
    /// selected job's bounded log tail for the expanded panel.
    pub const Cache = struct {
        views: []const background_mod.BackgroundManager.JobView = &.{},
        /// Selected job's log tail; empty while the panel is collapsed.
        log_text: []const u8 = "",
        /// Log panel header: the selected job's log path.
        log_note: []const u8 = "",

        pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
            if (self.views.len > 0) background_mod.BackgroundManager.freeViews(gpa, self.views);
            self.deinitTail(gpa);
        }

        /// Free the owned log tail/note (keeps the cached job views). Must
        /// use the allocator that produced them (`app.gpa`).
        pub fn deinitTail(self: *Cache, gpa: std.mem.Allocator) void {
            if (self.log_text.len > 0) {
                gpa.free(self.log_text);
                self.log_text = "";
            }
            if (self.log_note.len > 0) {
                gpa.free(self.log_note);
                self.log_note = "";
            }
        }
    };

    /// True when the idle-refresh gate has expired (or was never armed).
    pub fn refreshDue(self: *const BackgroundModalState, io: std.Io) bool {
        const deadline = self.next_refresh orelse return true;
        const now = std.Io.Timestamp.now(io, .awake);
        return now.nanoseconds >= deadline.nanoseconds;
    }

    /// Arm the idle-refresh gate `ms` from now.
    pub fn armRefresh(self: *BackgroundModalState, io: std.Io, ms: u64) void {
        const now = std.Io.Timestamp.now(io, .awake);
        self.next_refresh = .{ .nanoseconds = now.nanoseconds + @as(i96, ms) * std.time.ns_per_ms };
    }
};

/// The four scrollable list views used by overlays: session resume,
/// file tree, model picker, and lanes management. Grouped to keep the
/// `App` struct lean.
pub const ListWidgets = struct {
    resume_list: vxfw.ListView = .{
        .children = .{ .slice = &.{} },
        .draw_cursor = false,
        .wheel_scroll = 3,
    },
    tree_list: vxfw.ListView = .{
        .children = .{ .slice = &.{} },
        .draw_cursor = false,
        .wheel_scroll = 3,
    },
    model_list: vxfw.ListView = .{
        .children = .{ .slice = &.{} },
        .draw_cursor = false,
        .wheel_scroll = 3,
    },
    lanes_list: vxfw.ListView = .{
        .children = .{ .slice = &.{} },
        .draw_cursor = false,
        .wheel_scroll = 3,
    },
};

/// Provider connectivity, model catalogue, and API key state. Grouped
/// to keep the `App` struct lean.
pub const ProviderState = struct {
    /// API keys per provider, loaded from `auth.json`. Owned; freed in `deinit`.
    api_keys: auth.ApiKeyMap = .empty,
    /// Models.dev dynamic provider registry, loaded on `/connect` open.
    /// Owned; freed in `deinit`.
    modelsdev_registry: ?modelsdev.Registry = null,
    /// Background models.dev refresh (see registry_job.zig). The open path
    /// installs the disk cache synchronously; this job keeps it fresh without
    /// a blocking network fetch on the UI thread.
    registry_refresh: RegistryRefreshState = .idle,
    /// The provider setup picker (list + API-key form). Single owner of
    /// all provider-setup state; `picker.entries` holds the merged
    /// provider list (owned slice, freed in `deinit`).
    picker: provider_picker.State = .{},
    /// Inline edit buffer for the provider setup form's API-key field.
    /// Owned; freed in `deinit`.
    key_input: std.ArrayList(u8) = .empty,
    /// Per-model reasoning options from config, cached for the model picker.
    /// Rebuilt when the picker opens or the active model changes. Empty
    /// means "fall back to the global hardcoded list".
    reasoning_opts_cache: [8]model_picker.ReasoningOption = undefined,
    reasoning_opts_len: u32 = 0,
    /// Live connectivity per catalogue provider, indexed by `catalogueProviders()`
    /// order. Derived from the model load's per-provider outcome.
    conn_status: [tui.catalogue_provider_count]provider_picker.Status = @splat(.unknown),
    /// True while the in-flight model load is a full connected-provider sweep,
    /// so the picker knows to reset `conn_status` when outcomes arrive.
    conn_recompute: bool = false,

    /// Background refresh state machine for the models.dev registry. Mirrors
    /// `ModelCatalogue.LoadState`'s "illegal combinations unrepresentable"
    /// rule: an armed `.loading` always carries a spawned job.
    pub const RegistryRefreshState = union(enum) {
        idle,
        loading: struct {
            job: job_mod.Job(modelsdev.Registry),
        },
    };
};

/// Inline edit buffers for text fields across overlays. Grouped to keep
/// the `App` struct lean.
pub const InputBuffers = struct {
    /// Inline edit buffer for the settings panel text fields (system_prompt,
    /// bash_classifier_url). Shared across all edit targets because only one
    /// can be active at a time. Owned; freed in `deinit`.
    settings_text: std.ArrayList(u8) = .empty,
    /// Inline edit buffer for the MCP overlay's "add server by URL" form.
    /// Owned; freed in `deinit`.
    mcp_url: std.ArrayList(u8) = .empty,
    /// Inline edit buffer for the plugin-store "add catalog URL" form.
    /// Owned; freed in `deinit`.
    plugin_store_url: std.ArrayList(u8) = .empty,
    /// Inline edit buffer for the resume picker's rename-session form.
    /// Owned; freed in `deinit`.
    session_rename_text: std.ArrayList(u8) = .empty,
    /// Inline edit buffer for the project-root bind form (roaming resume).
    /// Owned; freed in `deinit`.
    project_root_text: std.ArrayList(u8) = .empty,
};

/// Visual feedback state: the loading spinner frame, the black-hole
/// intro animation frame, the cached git label, and the diff-cache
/// state machine. The rendering code reads from here; the loader
/// thread writes here.
pub const MetricsState = struct {
    loading_frame: u8 = 0,
    loading_tick_active: bool = false,
    blackhole_frame: u16 = 0,
    git_label: []const u8 = "",
    driver_workspace_path: ?[]const u8 = null,
    context_tokens_used: u32 = 0,
    context_tokens_max: u32 = 128000,
    /// Accumulator for the active lane's `response_delta` and `thinking_delta` text bytes, fed as
    /// `streamed_bytes / 4` (the chars/4 token estimate) into `telemetry` on
    /// the UI tick. UI-thread-only; reset when the lane's turn leaves
    /// `.writing_response` / `.thinking`. The `TelemetryTracker` itself is a pure value type
    /// with no byte counter — the accumulation lives here.
    streamed_bytes: usize = 0,
    /// EMA token-velocity tracker + context-meter formatter. Updated on the UI
    /// tick (`lifecycle.handleTick`); read by the status bar (`input.zig`).
    telemetry: telemetry_mod.TelemetryTracker = .{},
    diff_counts: tui.DiffCounts = .{},
    /// Diff-cache state machine. The previous 5 flat fields
    /// (diff_refresh_future/done/again, diff_cache, diff_loading)
    /// allowed illegal combinations like future=null with cache set,
    /// or diff_loading=true with future=null. The union makes those
    /// unrepresentable.
    diff: DiffState = .idle,

    pub const DiffState = union(enum) {
        idle,
        loading: struct {
            job: job_mod.Job(tui.DiffRefreshOutcome),
        },
        /// A successful fetch has populated `cache`; subsequent renders
        /// read from it. A refresh transitions to `refreshing`, which
        /// keeps the old cache visible while the new one loads.
        ready: struct {
            cache: []u8,
        },
        refreshing: struct {
            job: job_mod.Job(tui.DiffRefreshOutcome),
            cache: []u8,
        },
    };

    /// True while a diff load or refresh is in flight.
    pub fn diff_loading(self: *const MetricsState) bool {
        return switch (self.diff) {
            .loading, .refreshing => true,
            else => false,
        };
    }
    /// Backward-compat: diff_refresh_again (superseded by `refreshing`
    /// but kept for callers that read it). Always false now — the
    /// union's `refreshing` arm encodes the same intent.
    pub fn diff_refresh_again(self: *const MetricsState) bool {
        _ = self;
        return false;
    }
    /// Backward-compat: diff_cache (the cached body, null when idle).
    pub fn diff_cache(self: *const MetricsState) ?[]u8 {
        return switch (self.diff) {
            .ready => |r| r.cache,
            .refreshing => |r| r.cache,
            else => null,
        };
    }
};

/// Hit-test rectangle for the lanes chip in the input area, written by the
/// frame build and consumed by the mouse router. Lives here so leaf widgets
/// can name it without importing the App.
pub const ChipRect = struct {
    row: u16,
    col: u16,
    width: u16,
    height: u16 = 1,

    pub fn contains(self: ChipRect, row: i16, col: i16) bool {
        if (row < 0 or col < 0) return false;
        const r: u16 = @intCast(row);
        const c: u16 = @intCast(col);
        return r >= self.row and r < self.row + self.height and c >= self.col and c < self.col + self.width;
    }
};

/// What passive mouse motion currently points at (issue #739). Widgets read
/// this through props to draw hover affordances; the router only redraws when
/// the target changes, so it must be a value type with cheap equality.
pub const HoverTarget = union(enum) {
    /// An overlay picker row: the index into the mode's filtered list (the
    /// same index space as the mode's selection state).
    overlay_row: u32,
    /// A transcript OSC 8 link, identified by its per-URI wyhash (the same
    /// hash `writeTextWithLink` puts in the cell's `id=` param).
    link: u64,
    /// A rendered code-fence header row (`╭─ lang ─…`) in an agent message:
    /// the per-message 0-based block index whose copy chip shows (issue #737).
    /// `message_index` is ABSOLUTE (#823): hover state is stored across
    /// frames while streaming appends may evict front rows.
    code_block: struct { message_index: u64, block_index: u32 },
};

pub const PermissionButton = struct {
    choice: agent_worker.ApprovalChoice,
    row: u16,
    col: u16,
    width: u16,

    pub fn contains(self: PermissionButton, row: i16, col: i16) bool {
        if (row < 0 or col < 0) return false;
        const r: u16 = @intCast(row);
        const c: u16 = @intCast(col);
        return r == self.row and c >= self.col and c < self.col + self.width;
    }
};

/// UI interaction mode. Lives beside NavState so leaf widgets can switch on
/// it without referencing the App.
pub const Mode = enum { normal, command, session_picker, provider_picker, model_picker, tree_picker, diff_viewer, save_message, lanes, help, settings, mcp, plugins, search, theme_picker, link_picker };

/// Per-line diff +/- counts shown at the input's right edge.
pub const DiffCounts = struct {
    additions: u32 = 0,
    deletions: u32 = 0,
};

test "ChipRect.contains hit-tests the exact chip extent" {
    const chip = ChipRect{ .row = 3, .col = 10, .width = 4 };
    // Inside: first and last column of the chip row.
    try std.testing.expect(chip.contains(3, 10));
    try std.testing.expect(chip.contains(3, 13));
    // Outside: one past, one before, wrong row.
    try std.testing.expect(!chip.contains(3, 14));
    try std.testing.expect(!chip.contains(3, 9));
    try std.testing.expect(!chip.contains(2, 10));
    // Negative coordinates come from mouse events outside the widget and
    // must never hit (the u16 cast below would otherwise trap).
    try std.testing.expect(!chip.contains(-1, 10));
    try std.testing.expect(!chip.contains(3, -1));
}

test "AtSearchState defaults to file kind and empty results when closed" {
    const gpa = std.testing.allocator;
    var state: AtSearchState = .closed;
    try std.testing.expectEqual(MentionSearchKind.file, state.kind());
    try std.testing.expectEqual(@as(usize, 0), state.results().len);
    try std.testing.expect(state.resultsPtr() == null);
    // close on a closed state is a no-op, safe to call repeatedly.
    state.close(gpa);
    state.close(gpa);
    try std.testing.expect(state == .closed);
}

test "AtSearchState.close frees every owned buffer in the payload" {
    const gpa = std.testing.allocator;
    var state: AtSearchState = .{ .open = .{ .kind = .file, .query = try gpa.dupe(u8, "@src/") } };
    state.open.notice = try gpa.dupe(u8, "scanning");
    try state.open.results.append(gpa, try gpa.dupe(u8, "src/main.zig"));
    try state.open.results.append(gpa, try gpa.dupe(u8, "src/root.zig"));
    try state.open.results.append(gpa, try gpa.dupe(u8, "src/root.zig.bak"));
    state.open.selection = 2;

    state.close(gpa);
    try std.testing.expect(state == .closed);
    // The transition also resets the accessor surface.
    try std.testing.expectEqual(@as(usize, 0), state.results().len);
    try std.testing.expect(state.resultsPtr() == null);
    // The testing allocator proves the free on deinit of the suite run.
}

test "AtSearchState indexing payload exposes results and their pointer" {
    const gpa = std.testing.allocator;
    var state: AtSearchState = .{ .indexing = .{ .kind = .skill } };
    try std.testing.expectEqual(MentionSearchKind.skill, state.kind());
    const list = state.resultsPtr().?;
    try list.append(gpa, try gpa.dupe(u8, "todo"));
    // close frees the payload strings too — no manual free here.
    defer state.close(gpa);
    try std.testing.expectEqual(@as(usize, 1), state.results().len);
    try std.testing.expectEqualStrings("todo", state.results()[0]);
}

test "AtSearchState debounce gates the refresh cycle" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // No deadline anywhere (closed) means expired — nothing to wait for.
    var state: AtSearchState = .closed;
    try std.testing.expect(state.debounceExpired(io));
    // refreshDebounce is a no-op while closed.
    state.refreshDebounce(io, 5_000);
    try std.testing.expect(state == .closed);

    state = .{ .open = .{ .kind = .file } };
    defer state.close(gpa);
    try std.testing.expect(state.debounceExpired(io));
    state.refreshDebounce(io, 5_000);
    try std.testing.expect(!state.debounceExpired(io));
}
