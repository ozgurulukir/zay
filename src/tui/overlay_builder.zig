//! Frame-boundary builder for `OverlayWidget` (INV-WIDGET-1).
//!
//! Computes the overlay size, border label, and pure leaf widget view model
//! from `App` state so `src/tui/widgets/overlay.zig` remains 100% `*App`-free.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const ai = @import("../ai.zig");
const codex = @import("../auth/codex.zig");
const tui = @import("../tui.zig");
const model_loader = @import("model_loader.zig");
const plugin_store_job = @import("plugin_store_job.zig");
const tui_status = @import("status.zig");

const at_search = @import("widgets/at_search.zig");
const command_panel = @import("widgets/command_panel.zig");
const help_picker = @import("widgets/help_picker.zig");
const lanes_picker = @import("widgets/lanes_picker.zig");
const links_picker = @import("widgets/links_picker.zig");
const mcp_status = @import("widgets/mcp_status.zig");
const model_picker = @import("widgets/model_picker.zig");
const overlay = @import("widgets/overlay.zig");
const plugins_status = @import("widgets/plugins_status.zig");
const provider_picker = @import("widgets/provider_picker.zig");
const resume_picker = @import("widgets/resume_picker.zig");
const search_widget = @import("widgets/search.zig");
const settings_widget = @import("widgets/settings.zig");
const theme_picker = @import("widgets/theme_picker.zig");
const tree_selector = @import("widgets/tree_selector.zig");

const App = tui.App;

pub fn overlayLabel(app: *const App) []const u8 {
    return switch (app.mode) {
        .normal => "",
        .command => "Command",
        .session_picker => switch (app.nav.session_action) {
            .browsing => "Search for Sessions",
            .renaming => "Rename Session",
            .deleting => "Delete Session",
            .blocked => "Cannot Delete Active Session",
            .locating_project => "Set Local Project Root",
        },
        .provider_picker => "Connect to Provider",
        .model_picker => "Select Model",
        .tree_picker => "Session Timeline",
        .save_message => "Commit Message",
        .help => "Help & Keyboard Shortcuts",
        .settings => "Settings",
        .mcp => "Model Context Protocol (MCP)",
        .plugins => "Lua Plugins",
        .search => "Search Transcript",
        .theme_picker => "Select Theme",
        .link_picker => "Links in Message",
        .lanes => switch (app.nav.lanes_purpose) {
            .manage => "Parallel Lanes",
            .merge_dest => "Merge Into",
        },
        .diff_viewer => "",
    };
}

pub fn buildOverlayWidget(
    app: *App,
    arena: std.mem.Allocator,
    max_w: u16,
    max_h: u16,
) std.mem.Allocator.Error!overlay.OverlayWidget {
    const size = overlay.overlaySizeFor(
        app.mode,
        app.provider_state.picker.stage == .form,
        max_w,
        max_h,
    );
    const total_w: u16 = @min(size.width, max_w);
    const total_h: u16 = @min(size.height, max_h);

    const full_panel = (app.mode == .provider_picker and app.provider_state.picker.stage == .form) or
        app.mode == .settings or app.mode == .help or app.mode == .mcp or
        app.mode == .plugins or app.mode == .lanes or app.mode == .link_picker;

    return .{
        .label = overlayLabel(app),
        .width = total_w,
        .height = total_h,
        .full_panel = full_panel,
        .palette_input = if (full_panel) null else &app.inputs.palette,
        .palette = &app.palette,
        .content = try buildOverlayContent(app, arena),
    };
}

/// The hovered overlay row (issue #739), or null when the pointer is not
/// over a picker row. Overlay pickers render it as an underline highlight.
fn hoverRowIndex(app: *const App) ?u32 {
    const target = app.nav.hover_target orelse return null;
    return switch (target) {
        .overlay_row => |idx| idx,
        .link, .code_block => null,
    };
}

fn buildOverlayContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!overlay.OverlayContent {
    return switch (app.mode) {
        .command => .{ .command = try buildCommandContent(app, arena) },
        .session_picker => .{ .session = try buildSessionContent(app, arena) },
        .provider_picker => .{ .provider = try buildProviderContent(app, arena) },
        .model_picker => .{ .model = try buildModelContent(app, arena) },
        .tree_picker => .{ .tree = .{
            .state = &app.pickers.tree,
            .list = &app.list_widgets.tree_list,
            .hover_row = hoverRowIndex(app),
            .palette = &app.palette,
        } },
        .save_message => .{ .save_message = .{ .text = "" } },
        .lanes => .{ .lanes = .{
            .list = &app.list_widgets.lanes_list,
            .entries = try app.buildLaneEntries(arena),
            .selection = app.nav.lanes_selection,
            .empty_message = switch (app.nav.lanes_purpose) {
                .manage => "  No parked lanes.",
                .merge_dest => "  No lanes to merge into.",
            },
            .palette = &app.palette,
        } },
        .help => .{ .help = .{ .state = &app.pickers.help, .palette = &app.palette } },
        .settings => blk: {
            const runtime = app.liveRuntime();
            break :blk .{ .settings = .{
                .state = &app.pickers.settings,
                .config = &app.cached_config,
                .home_dir = if (runtime) |r| r.home_dir else "",
                .cwd = if (runtime) |r| r.cwd else ".",
                .system_prompt_input = app.input_buffers.settings_text.items,
                .bash_classifier_input = app.input_buffers.settings_text.items,
                .max_content_width_input = app.input_buffers.settings_text.items,
                .palette = &app.palette,
            } };
        },
        .mcp => .{ .mcp = try buildMcpContent(app, arena) },
        .plugins => .{ .plugins = try buildPluginsContent(app, arena) },
        .search => .{ .search = .{ .state = &app.pickers.search, .hover_row = hoverRowIndex(app), .palette = &app.palette } },
        .theme_picker => .{ .theme = try buildThemeContent(app, arena) },
        .link_picker => .{ .links = .{ .state = &app.pickers.links, .hover_row = hoverRowIndex(app), .palette = &app.palette } },
        .normal, .diff_viewer => unreachable,
    };
}

fn buildThemeContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!theme_picker.Content {
    const filter = try app.peekPaletteInputArena(arena);
    const cur_theme = app.cached_config.theme orelse "";
    const is_auto = std.ascii.eqlIgnoreCase(std.mem.trim(u8, cur_theme, " \t\r\n"), "auto");
    const active_name = if (is_auto)
        theme_picker.auto_name
    else
        app.theme_registry.resolveWithScheme(
            app.cached_config.theme,
            app.terminal_color_scheme,
            app.cached_config.tui.effectiveLightTheme(),
            app.cached_config.tui.effectiveDarkTheme(),
        ).name;
    return .{
        .themes = app.theme_registry.slice(),
        .selection = app.pickers.theme.selection,
        .scroll_top = app.pickers.theme.scroll.scroll_top,
        .active_name = active_name,
        .filter = filter,
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
    };
}

fn buildMcpContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!mcp_status.Content {
    const clients = app.mcp_manager.clients.items;
    var entries: std.ArrayList(mcp_status.ServerEntry) = .empty;
    for (clients) |client| {
        try entries.append(arena, .{
            .badge = client.status().label(),
            .name = client.name,
            .transport_tag = switch (client.transport) {
                .stdio => "stdio",
                .sse => "remote",
            },
            .tool_count = client.discovery.tools.items.len,
            .latency_ms = client.latency_ms,
            .error_reason = if (client.lifecycle == .failed) client.lifecycle.failed.reason else null,
        });
    }
    return .{
        .state = &app.pickers.mcp,
        .servers = entries.items,
        .active_server_count = app.mcp_manager.activeServerCount(),
        .total_active_tools = app.mcp_manager.totalActiveTools(),
        .url_input = app.input_buffers.mcp_url.items,
        .palette = &app.palette,
    };
}

/// Builds the floating `@`-results panel's per-frame view model from app
/// state (INV-WIDGET-1): every fact the widget renders, computed here so
/// the widget is a pure function of its props.
pub fn buildAtSearchContent(app: *const App) at_search.Content {
    const kind = app.at_search.kind();
    const indexing = app.at_search == .indexing;
    return .{
        .results = app.at_search.results(),
        .selection = app.getAtSelection(),
        .query = switch (app.at_search) {
            .open => |o| o.query,
            else => "",
        },
        .indexing = indexing,
        .sigil = if (kind == .file) '@' else '$',
        .title = if (kind == .file) "Files" else "Skills",
        .notice = switch (app.at_search) {
            .open => |o| o.notice orelse "",
            else => "",
        },
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
    };
}

fn buildPluginsContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!plugins_status.Content {
    const installed_plugins = app.plugin_store.installed_cache;
    var entries: std.ArrayList(plugins_status.PluginEntry) = .empty;
    for (installed_plugins) |plugin| try entries.append(arena, .{
        .name = plugin.name,
        .active = plugin.active,
        .enabled = plugin.enabled,
        .missing = plugin.path.len == 0,
        .failed = plugin.diagnostic != null and plugin.path.len > 0,
        .shadowed = plugin.shadowed,
    });

    var available: std.ArrayList(plugins_status.StoreEntry) = .empty;
    if (app.plugin_store.catalogs) |*catalogs| {
        var i: usize = 0;
        while (i < catalogs.entryCount()) : (i += 1) {
            const entry = catalogs.entryAt(i) orelse continue;
            try available.append(arena, .{
                .name = entry.plugin.name,
                .version = entry.plugin.version,
                .store = entry.store_name,
                .installed = plugin_store_job.isInstalled(app, entry.catalog_source, entry.plugin.id),
                .stale = catalogs.catalogs[entry.catalog_index].stale,
            });
        }
    }

    var sources: std.ArrayList(plugins_status.StoreSourceEntry) = .empty;
    if (app.plugin_store.catalogs) |*catalogs| {
        for (catalogs.stores) |source| try sources.append(arena, .{
            .url = source.url,
            .enabled = source.enabled,
            .catalog_name = source.catalog_name,
            .stale = source.stale,
            .failure = source.failure,
        });
    }

    const selected = app.pickers.plugins.selection;
    const details = if (app.pickers.plugins.view == .installed and selected < installed_plugins.len) blk: {
        const row = installed_plugins[selected];
        var requested: std.ArrayList([]const u8) = .empty;
        if (row.permissions.file_access) try requested.append(arena, "file");
        if (row.permissions.network_access) try requested.append(arena, "network");
        if (row.permissions.allow_os_execute) try requested.append(arena, "os.execute");
        if (row.permissions.allow_os_remove) try requested.append(arena, "os.remove/rename");
        if (row.permissions.allow_env) try requested.append(arena, "env");
        if (row.permissions.full_access) try requested.append(arena, "full Lua access");
        const permission_summary = if (requested.items.len == 0) "no extra permissions requested" else try std.mem.join(arena, ", ", requested.items);
        break :blk try std.fmt.allocPrint(arena, "v{s} · {s} · {s} · manifest requests: {s} · {s}", .{ row.version, row.origin, if (row.managed) "Store-managed" else "manual", permission_summary, row.diagnostic orelse row.path });
    } else if (app.pickers.plugins.view == .store and app.plugin_store.catalogs != null) blk: {
        const entry = app.plugin_store.catalogs.?.entryAt(selected) orelse break :blk "";
        break :blk try std.fmt.allocPrint(arena, "{s} · {s} · {s}", .{ entry.plugin.description, entry.catalog_source, if (plugin_store_job.verified(entry.plugin)) "verified files" else "unverified files" });
    } else if (app.pickers.plugins.view == .sources and selected < sources.items.len) blk: {
        const source = sources.items[selected];
        break :blk source.failure orelse source.catalog_name orelse source.url;
    } else "";

    return .{
        .state = &app.pickers.plugins,
        .plugins = entries.items,
        .available = available.items,
        .sources = sources.items,
        .store_url_input = app.input_buffers.plugin_store_url.items,
        .notice = app.plugin_store.notice,
        .installing = app.plugin_store.operation == .installing,
        .uninstalling = app.plugin_store.operation == .uninstalling,
        .refreshing = app.plugin_store.operation == .refreshing or app.plugin_store.operation == .scanning,
        .details = details,
        .palette = &app.palette,
    };
}

fn buildCommandContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!command_panel.Content {
    const filter = try app.peekPaletteInputArena(arena);
    var buf: [tui.commands.len]command_panel.Entry = undefined;
    var n: usize = 0;
    for (tui.commands) |entry| {
        if (!tui.commandVisible(app, entry)) continue;
        buf[n] = .{ .name = entry.name, .description = entry.description };
        n += 1;
    }
    return .{
        .entries = try arena.dupe(command_panel.Entry, buf[0..n]),
        .filter = filter,
        .selection = app.nav.command_selection,
        .scroll_top = app.nav.command_scroll.scroll_top,
        .hover_row = hoverRowIndex(app),
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
    };
}

fn buildSessionContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!resume_picker.Content {
    const filter = try app.peekPaletteInputArena(arena);
    return .{
        .io = app.io,
        .list = &app.list_widgets.resume_list,
        .summaries = app.resume_summaries.items,
        .selection = app.nav.resume_selection,
        .hover_row = hoverRowIndex(app),
        .folded_projects = app.resume_folded_projects.items,
        .filter = filter,
        .group_by = app.nav.resume_group_by,
        .action = app.nav.session_action,
        .rename_text = app.input_buffers.session_rename_text.items,
        .project_root_text = app.input_buffers.project_root_text.items,
        .project_root_error = app.project_root_error,
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
        .now_ms = app.wall_now_ms,
    };
}

fn buildProviderContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!provider_picker.Content {
    const filter = try app.peekPaletteInputArena(arena);
    return .{
        .state = app.provider_state.picker,
        .scroll_top = app.provider_state.picker.scroll.scroll_top,
        .hover_row = hoverRowIndex(app),
        .codex_signed_in = app.isCodexSignedIn(),
        .statuses = &app.provider_state.conn_status,
        .key_input = app.provider_state.key_input.items,
        .api_keys = &app.provider_state.api_keys,
        .filter = filter,
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
    };
}

fn buildModelContent(app: *App, arena: std.mem.Allocator) std.mem.Allocator.Error!model_picker.Content {
    const filter = try app.peekPaletteInputArena(arena);
    const status = tui_status.modelStatus(app.liveRuntime(), app.cached_config);
    const entries = app.pickers.models.entries.items;
    const picker_models = try arena.alloc(codex.Model, entries.len);
    const picker_sources = try arena.alloc(model_loader.ModelSource, entries.len);
    const picker_reasoning = try arena.alloc(u32, entries.len);
    for (entries, 0..) |entry, i| {
        picker_models[i] = entry.model;
        picker_sources[i] = entry.source;
        picker_reasoning[i] = entry.reasoning_index;
    }
    return .{
        .models = picker_models,
        .sources = picker_sources,
        .list = &app.list_widgets.model_list,
        .selection = app.pickers.models.model_selection,
        .hover_row = hoverRowIndex(app),
        .column = app.pickers.models.model_column,
        .active_model = if (status) |value| value.model else null,
        .reasoning_options = tui.activeReasoningOptions(app),
        .reasoning_indexes = picker_reasoning,
        .footer = try buildModelPickerFooter(app, arena, status),
        .filter = filter,
        .loading = app.pickers.models.load == .loading,
        .error_message = if (app.pickers.models.load == .failed) app.pickers.models.load.failed.message else null,
        .highlight_enabled = app.cached_config.tui.fuzzy_highlight,
        .highlight_style = app.cached_config.tui.fuzzy_highlight_style,
        .palette = &app.palette,
    };
}

fn buildModelPickerFooter(app: *App, arena: std.mem.Allocator, status: ?tui_status.ModelStatus) std.mem.Allocator.Error![]const u8 {
    const scope_text = switch (app.pickers.models.model_scope) {
        .global => "Global",
        .project => "Project",
        .session => "Session",
    };
    const opts = tui.activeReasoningOptions(app);
    const r_index: u32 = if (app.pickers.models.model_selection < app.pickers.models.entries.items.len)
        app.pickers.models.entries.items[app.pickers.models.model_selection].reasoning_index
    else
        0;
    const effort_label = if (r_index < opts.len) opts[r_index].label else "medium";
    const dialect = if (app.liveRuntime()) |rt| rt.wire_dialect else ai.WireDialect.minimal;
    const wire_param: []const u8 = if (dialect.usesEnableThinking()) "enable_thinking" else "reasoning_effort";
    const provider = if (status) |s| s.provider else "unknown provider";
    const refresh = if (app.pickers.models.load == .loading) "  ⟳ refreshing…" else "";
    return std.fmt.allocPrint(arena, "  Scope: {s}  │  Ctrl+S to change      →  {s}:\"{s}\" ({s}){s}", .{ scope_text, wire_param, effort_label, provider, refresh });
}

test "the at-search popup draws the notice row and omits it when unset" {
    // #791: the popup's notice is painted by the widget, not by the App-level
    // setter. This drives the real path end to end — notice set through
    // `setSearchNotice`, content built by `buildAtSearchContent` from App
    // state, widget drawn — so a change that drops the notice at any seam
    // (App → view model → rows) fails here.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const agent_mod = @import("../agent.zig");
    const at_search_app = @import("at_search.zig");

    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.at_search = .{ .open = .{ .kind = .file } };
    try app.at_search.open.results.appendSlice(gpa, &.{
        try gpa.dupe(u8, "src/agent.zig"),
        try gpa.dupe(u8, "src/ai.zig"),
    });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // With a notice: the drawn rows hold both results, then the `!` notice row
    // on the row the panel reserves for it. The panel is sized to fit every
    // result here, so this pins the App → rows → widget seam; the overflow case
    // (more results than fit, where the reserved row must not be displaced) is
    // covered at the widget level in `at_search.zig`.
    at_search_app.setSearchNotice(&app, "Search error: timeout");
    try expectAtRows(&app, arena.allocator(), &.{ "src/agent.zig", "src/ai.zig", "! Search error: timeout" });

    // Without a notice: the same popup collapses by one row and no `!` marker
    // is emitted at all.
    at_search_app.setSearchNotice(&app, "");
    try expectAtRows(&app, arena.allocator(), &.{ "src/agent.zig", "src/ai.zig" });
}

/// Draw the live at-search popup for `app` and assert the body's non-empty rows
/// are exactly `expected` (top to bottom, trailing padding trimmed). The panel
/// is sized through `panelHeight`, mirroring `root_layout`'s frame build.
fn expectAtRows(app: *const App, arena: std.mem.Allocator, expected: []const []const u8) !void {
    const at_search_widget = @import("widgets/at_search.zig");
    const panel = @import("widgets/panel.zig");

    const content = buildAtSearchContent(app);
    var view: at_search_widget.AtSearchWidget = .{ .content = content };
    const height = at_search_widget.panelHeight(content.results.len, content.notice.len > 0);
    const ctx: vxfw.DrawContext = .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 40, .height = height },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const outer = try view.widget().draw(ctx);
    try std.testing.expect(outer.children.len > 0);
    const inner = outer.children[0].surface;
    try std.testing.expectEqual(height - 2, inner.size.height); // minus the border

    var row: u16 = 0;
    var seen: usize = 0;
    var buf: [64]u8 = undefined;
    while (row < inner.size.height) : (row += 1) {
        const text = std.mem.trimEnd(u8, panel.readRow(&inner, row, &buf), " ");
        // Empty padding rows are the panel's fill, not drawn content.
        if (text.len == 0) continue;
        try std.testing.expect(seen < expected.len);
        // Result rows carry the two-space gutter `drawFuzzyListRow` writes.
        const trimmed = std.mem.trimStart(u8, text, " ");
        try std.testing.expectEqualStrings(expected[seen], trimmed);
        seen += 1;
    }
    try std.testing.expectEqual(expected.len, seen);
}
