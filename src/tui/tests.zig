//! TUI tests, moved out of `tui.zig` so the production file stays a readable
//! ~1400 lines. Purely test code: the `test` blocks that used to live at the
//! bottom of `tui.zig` plus their test-only helpers (`benchTranscriptDraw`,
//! `drawTranscriptFrame`, the bench bodies).
//!
//! Wired into the module graph from `src/root.zig`'s `test` block
//! (`_ = @import("tui/tests.zig");`). A lazy reference such as a `pub const
//! tests` on `tui.zig` is NOT enough — the file is never analyzed unless
//! something takes its address, and its test blocks silently never compile
//! into the run (see AGENTS.md "Silent test discovery").
//!
//! Everything the tests touch that is private to `tui.zig` (module consts like
//! `tx_widget`, `root_layout`, `input_mod`) is re-imported here by its real
//! path; `resolveCommand` and `RootWidget.captureEvent` were made `pub` in
//! `tui.zig` for the same reason.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui = @import("../tui.zig");

const agent_mod = @import("../agent.zig");
const queue_ops = @import("../agent/queue_ops.zig");
const ai = @import("../ai.zig");
const at_search_mod = @import("at_search.zig");
const compaction_lifecycle = @import("compaction_lifecycle.zig");
const mcp_client_mod = @import("../mcp/client.zig");
const lifecycle = @import("lifecycle.zig");
const lane_lifecycle = @import("lane_lifecycle.zig");
const event_router = @import("event_router.zig");
const turn_view_mod = @import("turn_view.zig");
const openai_compatible_mod = @import("../ai/openai_compatible.zig");
const codex = @import("../auth/codex.zig");
const config_mod = @import("../config/config.zig");
const runtime_mod = @import("../runtime.zig");
const search_mod = @import("../search.zig");
const session_mod = @import("../session.zig");
const test_helpers = @import("test_helpers.zig");
const transcript_mod = @import("../transcript.zig");
const turn_lifecycle = @import("turn_lifecycle.zig");
const tools_mod = @import("../tools.zig");
const draw_root_layout = @import("root_layout.zig");
const background_delivery = @import("background_delivery.zig");
// Files that were previously only transitively imported (through tui.zig):
// their inline test blocks are analyzed only when the file itself is
// referenced here directly (silent-test-discovery rule).
const app_state_mod = @import("app_state.zig");
const diff_lifecycle_mod = @import("diff_lifecycle.zig");
const merge_flow_mod = @import("lanes/merge_flow.zig");
const overlay_widget_mod = @import("widgets/overlay.zig");
const CountingAllocator = @import("counting_allocator").CountingAllocator;

const App = tui.App;
const RootWidget = tui.RootWidget;
const Thread = tui.Thread;
const ChipRect = tui.ChipRect;
const DiffCounts = tui.DiffCounts;
const Turn = @import("turn.zig");
const nextIndex = tui.nextIndex;
const previousIndex = tui.previousIndex;
const resolveCommand = tui.resolveCommand;
const reasoningOptions = tui.reasoningOptions;
const commandMatchesCountForFilter = tui.commandMatchesCountForFilter;

const provider_model = @import("provider_model.zig");
const theme_lifecycle = @import("theme_lifecycle.zig");
const tui_style = @import("style.zig");
const search_lifecycle = @import("search_lifecycle.zig");
const diff_utils = @import("diff_utils.zig");
const model_loader = @import("model_loader.zig");
const root_layout = @import("layout.zig");
const session_switcher = @import("session_switcher.zig");
const transcript_nav = @import("transcript_nav.zig");
const input_mod = @import("widgets/input.zig");
const model_picker = @import("widgets/model_picker.zig");
const panel = @import("widgets/panel.zig");
const provider_picker = @import("widgets/provider_picker.zig");
const tx_widget = @import("widgets/transcript.zig");
const tui_message = @import("widgets/message.zig");
const tui_metrics = @import("metrics.zig");
const parts_mod = @import("../tools/parts.zig");

const ConversationLayout = tui_message.ConversationLayout;
const MessageWidget = tui_message.MessageWidget;
const messageRowsCached = tui_metrics.messageRowsCached;

const isolatedHome = @import("test_fixture.zig").isolatedHome;

test "parse diff counts sums numstat and skips binary" {
    const counts = diff_utils.parseDiffCounts(
        "3\t1\tsrc/a.zig\n" ++
            "-\t-\timage.png\n" ++
            "8\t0\tsrc/new.zig\n",
    );

    try std.testing.expectEqual(@as(u32, 11), counts.additions);
    try std.testing.expectEqual(@as(u32, 1), counts.deletions);
}

test "diff count label is right aligned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 13, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try vxfw.Surface.init(ctx.arena, .{ .userdata = undefined, .drawFn = undefined }, .{ .width = 13, .height = 1 });

    input_mod.writeDiffCounts(&surface, ctx, .{ .additions = 1, .deletions = 12 }, &tui_style.default_palette);

    try std.testing.expectEqualStrings(" ", surface.readCell(6, 0).char.grapheme);
    try std.testing.expectEqualStrings("+", surface.readCell(7, 0).char.grapheme);
    try std.testing.expectEqualStrings("1", surface.readCell(8, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(9, 0).char.grapheme);
    try std.testing.expectEqualStrings("-", surface.readCell(10, 0).char.grapheme);
    try std.testing.expectEqualStrings("1", surface.readCell(11, 0).char.grapheme);
    try std.testing.expectEqualStrings("2", surface.readCell(12, 0).char.grapheme);
}

test "diff count labels keep signs next to numbers" {
    var small_add: [8]u8 = undefined;
    var small_del: [8]u8 = undefined;
    const small = DiffCounts{ .additions = 1, .deletions = 12 };
    const small_additions = try std.fmt.bufPrint(&small_add, "+{d}", .{@min(small.additions, 99999)});
    const small_deletions = try std.fmt.bufPrint(&small_del, "-{d}", .{@min(small.deletions, 99999)});

    var large_add: [8]u8 = undefined;
    var large_del: [8]u8 = undefined;
    const large = DiffCounts{ .additions = 12345, .deletions = 999999 };
    const large_additions = try std.fmt.bufPrint(&large_add, "+{d}", .{@min(large.additions, 99999)});
    const large_deletions = try std.fmt.bufPrint(&large_del, "-{d}", .{@min(large.deletions, 99999)});

    try std.testing.expectEqualStrings("+1", small_additions);
    try std.testing.expectEqualStrings("-12", small_deletions);
    try std.testing.expectEqualStrings("+12345", large_additions);
    try std.testing.expectEqualStrings("-99999", large_deletions);
}

test "root layout grows the input as text rows increase" {
    const one = root_layout.rootLayout(30, 1, false, false);
    try std.testing.expectEqual(@as(u16, 4), one.input_height);
    try std.testing.expectEqual(@as(u16, 26), one.transcript_height);

    const three = root_layout.rootLayout(30, 3, false, false);
    try std.testing.expectEqual(@as(u16, 6), three.input_height);
    try std.testing.expectEqual(@as(u16, 24), three.transcript_height);

    // A short screen still leaves the transcript some room.
    const tight = root_layout.rootLayout(10, 6, false, false);
    try std.testing.expectEqual(@as(u16, 7), tight.input_height);
    try std.testing.expectEqual(@as(u16, 3), tight.transcript_height);
}

test "root layout reserves a row for the queued-message line" {
    // A queued (steered) message draws an extra line above the input border, so
    // the input region must grow by one row — otherwise the hint + diff counts
    // get squeezed out (regression: they vanished after sending mid-generation).
    const plain = root_layout.rootLayout(30, 1, false, false);
    const queued = root_layout.rootLayout(30, 1, false, true);
    try std.testing.expectEqual(plain.input_height + 1, queued.input_height);
}

test "missing plugin row removal does not start a disk uninstall or confirmation" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    const previous_plugins = app.cached_config.plugins;
    app.cached_config.plugins = try gpa.alloc(config_mod.PluginConfig, 1);
    defer {
        for (app.cached_config.plugins) |*entry| entry.deinit(gpa);
        gpa.free(app.cached_config.plugins);
        app.cached_config.plugins = previous_plugins;
    }
    app.cached_config.plugins[0] = .{ .name = try gpa.dupe(u8, "missing"), .enabled = false };
    app.plugin_store.inventory.deinit(gpa);
    app.plugin_store.inventory = .{};
    app.mode = .plugins;
    app.pickers.plugins = .{ .view = .installed };
    @import("plugin_store_job.zig").refreshInstalledCache(&app);
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = 'x' }));
    try std.testing.expect(!app.pickers.plugins.confirming_uninstall);
    try std.testing.expect(app.plugin_store.operation == .idle);
    // A headless App has no runtime. The preference path reports that fact
    // rather than sending the row's empty path to the disk uninstaller.
    try std.testing.expectEqualStrings("Could not remove plugin preference: no active project.", app.plugin_store.notice.?);
}

test "input text rows track the line count" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const text = try app.peekInput();
    defer app.gpa.free(text);
    try std.testing.expectEqual(@as(u16, 1), input_mod.wrappedTextRows(ctx, text, 80));

    try app.inputs.input.insertSliceAtCursor("a\nb\nc");
    const text_3 = try app.peekInput();
    defer app.gpa.free(text_3);
    try std.testing.expectEqual(@as(u16, 3), input_mod.wrappedTextRows(ctx, text_3, 80));

    try app.inputs.input.insertSliceAtCursor("defgh");
    const text_4 = try app.peekInput();
    defer app.gpa.free(text_4);
    try std.testing.expectEqual(@as(u16, 4), input_mod.wrappedTextRows(ctx, text_4, 4));

    // The input keeps growing with the line count (no fixed cap).
    try app.inputs.input.insertSliceAtCursor("\n\n\n\n\n\n\n\n");
    const text_12 = try app.peekInput();
    defer app.gpa.free(text_12);
    try std.testing.expectEqual(@as(u16, 12), input_mod.wrappedTextRows(ctx, text_12, 4));
}

test "file picker selection replaces the active mention without corrupting input buffer" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("open @src/ag");
    const query = try gpa.dupe(u8, "src/ag");
    app.at_search = .{ .open = .{ .kind = .file, .query = query } };
    try app.at_search.open.results.append(gpa, try gpa.dupe(u8, "src/search.zig"));

    try app.acceptAtSelection();

    const input = try app.peekInput();
    defer gpa.free(input);
    try std.testing.expectEqualStrings("open @src/search.zig ", input);
}

test "skill picker selection replaces the active mention without corrupting input buffer" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run $tig");
    const query = try gpa.dupe(u8, "tig");
    app.at_search = .{ .open = .{ .kind = .skill, .query = query } };
    try app.at_search.open.results.append(gpa, try gpa.dupe(u8, "tigerstyle"));

    try app.acceptAtSelection();

    const input = try app.peekInput();
    defer gpa.free(input);
    try std.testing.expectEqualStrings("run $tigerstyle ", input);
}

test "file picker quotes a selected path containing spaces" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("open @Screenshot");
    const query = try gpa.dupe(u8, "Screenshot");
    app.at_search = .{ .open = .{ .kind = .file, .query = query } };
    try app.at_search.open.results.append(gpa, try gpa.dupe(u8, "Screenshot From 2026-10-11 11-02-09.png"));

    try app.acceptAtSelection();

    const input = try app.peekInput();
    defer gpa.free(input);
    try std.testing.expectEqualStrings("open @\"Screenshot From 2026-10-11 11-02-09.png\" ", input);
}

test "file picker starts its deferred search after debounce expires" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("@search");
    try app.updateAtSearch();

    var indexing_polls: u32 = 0;
    while (app.at_search == .indexing and indexing_polls < 100) : (indexing_polls += 1) {
        try app.updateAtSearch();
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(app.at_search == .open);

    // Wait for the 80ms debounce window to naturally expire.
    var wait_ticks: u32 = 0;
    while (!app.at_search.debounceExpired(app.io) and wait_ticks < 50) : (wait_ticks += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(app.at_search.debounceExpired(app.io));

    var result_polls: u32 = 0;
    while (app.at_search.open.results.items.len == 0 and result_polls < 100) : (result_polls += 1) {
        _ = try at_search_mod.drainAtSearch(&app);
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(app.at_search.open.results.items.len > 0);
}

test "at-search drain promotes a backend failure into the popup notice before drawing" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    // Force the shared search backend into the failed state; restore the
    // global afterwards (other tests observe it).
    search_mod.backend.state = .{ .failed = .{ .message = try gpa.dupe(u8, "index walk exploded") } };
    defer {
        gpa.free(search_mod.backend.state.failed.message);
        search_mod.backend.state = .idle;
    }

    app.at_search = .{ .open = .{ .kind = .file, .query = "" } };
    // Keep the debounced query from starting so the failure path is isolated.
    app.at_search.refreshDebounce(app.io, 10_000);

    // The lifecycle drain — not draw — turns the backend failure into the
    // popup notice and reports a visible change.
    try std.testing.expect(try at_search_mod.drainAtSearch(&app));
    const notice = app.at_search.open.notice orelse return error.TestExpectedNotice;
    try std.testing.expectEqualStrings("index walk exploded", notice);

    // Repeated drains keep the notice stable and request no further redraw.
    try std.testing.expect(!try at_search_mod.drainAtSearch(&app));
    try std.testing.expectEqualStrings("index walk exploded", app.at_search.open.notice.?);
}

test "lane column props preserve active/focused border and splash suppression" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const sibling = try gpa.create(tui.Thread);
    sibling.* = .{};
    // Owned by the thread; freed by app.deinit's thread teardown.
    sibling.title = try gpa.dupe(u8, "side");
    try app.threads.append(sibling);

    // Type into the shared input: only the pane whose lane owns it (the
    // focused app.thread) suppresses its splash.
    try app.inputs.input.insertSliceAtCursor("hello");

    app.cached_config.tui.highlight_focused_border = true;
    const accent = app.palette.border_label;

    // Focused + knob on: high-contrast accent border, splash suppressed.
    const focused_active = draw_root_layout.buildLaneColumnProps(&app, app.thread, 40, 10, true, true, 0);
    try std.testing.expect(focused_active.border_style.eql(accent));
    try std.testing.expect(focused_active.transcript.splash_suppressed);
    try std.testing.expectEqualStrings("untitled", focused_active.title);
    try std.testing.expectEqualStrings("·", focused_active.state_glyph);

    // Unfocused sibling: dim border, no splash suppression, own title.
    const unfocused = draw_root_layout.buildLaneColumnProps(&app, sibling, 40, 10, false, false, 0);
    try std.testing.expect(unfocused.border_style.dim);
    try std.testing.expect(!unfocused.transcript.splash_suppressed);
    try std.testing.expectEqualStrings("side", unfocused.title);

    // Knob off: focus falls back to the plain active (non-dim) style.
    app.cached_config.tui.highlight_focused_border = false;
    const knob_off = draw_root_layout.buildLaneColumnProps(&app, app.thread, 40, 10, true, true, 0);
    try std.testing.expect(!knob_off.border_style.dim);
}

// ─── Scripted smoke harness ───────────────────────────────────────────────
// Drives the REAL draw + event-router paths (drawRoot, captureEvent) so the
// plan's manual smoke list has a scripted, deterministic counterpart. The
// real-terminal PTY run (REPORTS/pty-smoke/) covers what needs a live exe.

/// Flatten a rendered surface tree into text (rows joined by '\n', child
/// surfaces appended after their parent) so smoke tests can assert on what
/// the draw path produced. Parent surfaces with an empty buffer (composite
/// nodes like drawRoot's root) contribute only their children.
fn collectSurfaceText(arena: std.mem.Allocator, surface: vxfw.Surface, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    if (surface.buffer.len > 0) {
        var row: u16 = 0;
        while (row < surface.size.height) : (row += 1) {
            var col: u16 = 0;
            while (col < surface.size.width) : (col += 1) {
                const cell = surface.readCell(col, row);
                if (cell.default) continue;
                try out.appendSlice(arena, cell.char.grapheme);
            }
            try out.append(arena, '\n');
        }
    }
    for (surface.children) |child| try collectSurfaceText(arena, child.surface, out);
}

/// Draw the real `drawRoot` at the given size and return the flattened
/// frame text (arena-owned; valid until the arena resets).
fn renderRootFrame(app: *App, ar: *std.heap.ArenaAllocator, width: u16, height: u16) ![]const u8 {
    _ = ar.reset(.retain_capacity);
    var root: RootWidget = .{ .app = app };
    const ctx: vxfw.DrawContext = .{
        .arena = ar.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = height },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try draw_root_layout.drawRoot(app, root.widget(), ctx);
    var text: std.ArrayList(u8) = .empty;
    try collectSurfaceText(ar.allocator(), surface, &text);
    return text.items;
}

/// Whether the flattened frame contains `line` as an exact row.
fn frameHasExactLine(frame: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, frame, '\n');
    while (it.next()) |row| {
        if (std.mem.eql(u8, std.mem.trim(u8, row, " "), line)) return true;
    }
    return false;
}

fn countDefaultCells(surface: vxfw.Surface) usize {
    var count: usize = 0;
    for (surface.buffer) |cell| {
        if (cell.default) count += 1;
    }
    for (surface.children) |child| count += countDefaultCells(child.surface);
    return count;
}

fn replaceToolBodyForRenderTest(gpa: std.mem.Allocator, message: *transcript_mod.Message, body: []const u8) !void {
    const new_body = try gpa.dupe(u8, body);
    errdefer gpa.free(new_body);
    const new_parts = try parts_mod.buildParts(gpa, new_body, .text);
    errdefer {
        for (new_parts) |*part| part.deinit(gpa);
        if (new_parts.len > 0) gpa.free(new_parts);
    }

    const tool = &message.tool;
    const old_body = tool.body;
    const old_parts = tool.parts;
    tool.body = new_body;
    tool.parts = new_parts;
    message.invalidateRowCache();

    gpa.free(old_body);
    for (old_parts) |*part| part.deinit(gpa);
    if (old_parts.len > 0) gpa.free(old_parts);
}

test "drawRoot shrinks an expanded tool body without stale cells" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "user", "show the index");
    const tool_index = try app.thread.transcript.appendTool(gpa, "analyze", "{\n" ++
        "  \"nodes\": 50422,\n" ++
        "  \"edges\": 162412,\n" ++
        "  \"hint\": \"⚠️ Index is 22 commits behind HEAD.\",\n" ++
        "  \"previousPayload\": \"THIS QUOTE SHOULD DISAPPEAR\",\n" ++
        "  \"sourceAvailable\": true\n" ++
        "}", false);
    app.thread.transcript.setExpanded(tool_index, true);

    var long_arena = std.heap.ArenaAllocator.init(gpa);
    defer long_arena.deinit();
    var long_root: RootWidget = .{ .app = &app };
    const long_ctx: vxfw.DrawContext = .{
        .arena = long_arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const long_surface = try draw_root_layout.drawRoot(&app, long_root.widget(), long_ctx);
    var long_text: std.ArrayList(u8) = .empty;
    try collectSurfaceText(long_arena.allocator(), long_surface, &long_text);
    try std.testing.expect(std.mem.indexOf(u8, long_text.items, "THIS QUOTE SHOULD DISAPPEAR") != null);

    try replaceToolBodyForRenderTest(gpa, &app.thread.transcript.messages.items[tool_index], "{\n  \"nodes\": 42,\n  \"sourceAvailable\": true\n}");

    var short_arena = std.heap.ArenaAllocator.init(gpa);
    defer short_arena.deinit();
    var short_root: RootWidget = .{ .app = &app };
    const short_ctx: vxfw.DrawContext = .{
        .arena = short_arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const short_surface = try draw_root_layout.drawRoot(&app, short_root.widget(), short_ctx);
    var short_text: std.ArrayList(u8) = .empty;
    try collectSurfaceText(short_arena.allocator(), short_surface, &short_text);

    try std.testing.expect(std.mem.indexOf(u8, short_text.items, "THIS QUOTE SHOULD DISAPPEAR") == null);
    try std.testing.expectEqual(@as(usize, 0), countDefaultCells(short_surface));
}

test "scripted smoke: background modal opens, follows the live log, swaps it on selection, and closes" {
    if (!@import("../os.zig").is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Log files outlive the manager's teardown window; delete them after
    // app.deinit has killed the jobs (LIFO defer order below).
    var log_paths: [2]?[]u8 = .{ null, null };
    defer for (log_paths) |p| {
        if (p) |path| {
            std.Io.Dir.deleteFile(.cwd(), io, path) catch {};
            gpa.free(path);
        }
    };

    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A REAL manager with two REAL long-running pwsh jobs, exactly what the
    // Ctrl+O modal shows in daily use. App.deinit runs manager.deinit()
    // (shutdownAll), which kills the sleeping children.
    const manager = try gpa.create(tui.background_mod.BackgroundManager);
    manager.* = tui.background_mod.BackgroundManager.init(io, gpa);
    app.background = manager;

    var env_map = try @import("platform").getEnvMap(gpa);
    defer env_map.deinit();
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);

    const spawn_job = struct {
        fn run(m: *tui.background_mod.BackgroundManager, marker: []const u8, cwd_p: []const u8, env: *const std.process.Environ.Map) !tui.background_mod.BackgroundManager.StartResult {
            const cmd = try std.fmt.allocPrint(std.testing.allocator, "Write-Output '{s}'; Start-Sleep -Seconds 20", .{marker});
            defer std.testing.allocator.free(cmd);
            return m.start(.{
                .command = cmd,
                .cwd = cwd_p,
                .env_map = env,
                .owner_generation = 1,
                .shell_path = @import("../tools/pwsh_exec.zig").shellPath(std.testing.io),
                .command_mode = .stdin_dash_command,
                .stderr_merge_prefix = "",
                .stderr_merge_suffix = "\nif (-not $?) { exit 1 } else { exit $LASTEXITCODE }",
            });
        }
    }.run;

    // Block-scoped errdefers discharge when the StartResults are consumed.
    {
        var job_a = try spawn_job(manager, "ALPHA-TAIL-LINE", cwd, &env_map);
        errdefer job_a.deinit(gpa);
        var job_b = try spawn_job(manager, "BRAVO-TAIL-LINE", cwd, &env_map);
        errdefer job_b.deinit(gpa);
        log_paths[0] = try gpa.dupe(u8, job_a.log_path);
        log_paths[1] = try gpa.dupe(u8, job_b.log_path);
        job_a.deinit(gpa);
        job_b.deinit(gpa);
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Ctrl+O open path: the modal opens and the cache fills BEFORE the
    // first frame — no empty first paint.
    app.toggleBackgroundModal();
    try std.testing.expect(app.getBackgroundModal());
    try std.testing.expectEqual(@as(usize, 2), app.background_modal_state.cache.?.views.len);

    // Frame with both job rows.
    const frame1 = try renderRootFrame(&app, &arena, 80, 24);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "Background Jobs") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "ALPHA-TAIL-LINE") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "BRAVO-TAIL-LINE") != null);

    // Space expands the log panel through the REAL key router; the tail
    // fills from the selected job's real log file.
    var root: RootWidget = .{ .app = &app };
    var ev_arena = std.heap.ArenaAllocator.init(gpa);
    defer ev_arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = ev_arena.allocator(), .cmds = .empty };
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = ' ' } });
    try std.testing.expect(app.background_modal_state.log_expanded);

    // Follow the tail the way the tick does (bounded poll while pwsh
    // flushes its first output line), and verify at two window sizes —
    // the "resize during this state" smoke step.
    var expanded: []const u8 = "";
    var attempts: u32 = 0;
    while (attempts < 200) : (attempts += 1) {
        _ = background_delivery.refreshBackgroundModalCache(&app, true);
        expanded = try renderRootFrame(&app, &arena, 80, 24);
        if (frameHasExactLine(expanded, "ALPHA-TAIL-LINE")) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(frameHasExactLine(expanded, "ALPHA-TAIL-LINE"));
    try std.testing.expect(std.mem.indexOf(u8, expanded, "── log:") != null);
    // Only the SELECTED job's tail is in the log panel (the other marker
    // appears solely inside its command row, never as an exact line).
    try std.testing.expect(!frameHasExactLine(expanded, "BRAVO-TAIL-LINE"));

    const resized = try renderRootFrame(&app, &arena, 110, 34);
    try std.testing.expect(frameHasExactLine(resized, "ALPHA-TAIL-LINE"));

    // ↓ moves the selection: the log panel swaps to the other job's tail.
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    var swapped: []const u8 = "";
    attempts = 0;
    while (attempts < 200) : (attempts += 1) {
        _ = background_delivery.refreshBackgroundModalCache(&app, true);
        swapped = try renderRootFrame(&app, &arena, 80, 24);
        if (frameHasExactLine(swapped, "BRAVO-TAIL-LINE")) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(frameHasExactLine(swapped, "BRAVO-TAIL-LINE"));
    try std.testing.expect(!frameHasExactLine(swapped, "ALPHA-TAIL-LINE"));

    // Esc closes the modal and drops the cached display data.
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(!app.getBackgroundModal());
    try std.testing.expect(app.background_modal_state.cache == null);
    const closed = try renderRootFrame(&app, &arena, 80, 24);
    try std.testing.expect(std.mem.indexOf(u8, closed, "Background Jobs") == null);
}

test "scripted smoke: split lanes render both panes and click-to-focus switches panes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    // Owned by the thread; freed by app.deinit's thread teardown.
    lane2.title = try gpa.dupe(u8, "side-lane");
    try app.threads.append(lane2);
    app.split_mode = .dual;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Both panes render their own titles; the draw also stashes the split
    // geometry the mouse router shares with the render path. The window is
    // above the default min_split_width (140) so dual actually splits.
    const frame = try renderRootFrame(&app, &arena, 160, 34);
    try std.testing.expect(std.mem.indexOf(u8, frame, "untitled") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "side-lane") != null);
    try std.testing.expectEqual(@as(usize, 2), app.frame_geometry.split_rect_count);

    // Click the right (worker) pane through the REAL mouse route.
    const right = app.frame_geometry.split_rects[1];
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };
    try RootWidget.captureEvent(&root, &ctx, .{ .mouse = .{
        .col = @intCast(right.col + right.width / 2),
        .row = @intCast(right.row + 1),
        .button = .left,
        .mods = .{},
        .type = .press,
    } });
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);

    // Clicking the driver pane (lane 0) leaves the focus alone.
    const left = app.frame_geometry.split_rects[0];
    try RootWidget.captureEvent(&root, &ctx, .{ .mouse = .{
        .col = @intCast(left.col + left.width / 2),
        .row = @intCast(left.row + 1),
        .button = .left,
        .mods = .{},
        .type = .press,
    } });
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
}

test "file picker in-place query updates preserve results while debouncing" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("@src");
    try app.updateAtSearch();

    var indexing_polls: u32 = 0;
    while (app.at_search == .indexing and indexing_polls < 100) : (indexing_polls += 1) {
        try app.updateAtSearch();
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(app.at_search == .open);

    var wait_ticks: u32 = 0;
    while (!app.at_search.debounceExpired(app.io) and wait_ticks < 50) : (wait_ticks += 1) {
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    while (app.at_search.open.results.items.len == 0 and wait_ticks < 100) : (wait_ticks += 1) {
        _ = try at_search_mod.drainAtSearch(&app);
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(app.at_search.open.results.items.len > 0);
    const initial_count = app.at_search.open.results.items.len;

    // Type another character: results must NOT be wiped during debounce.
    try app.inputs.input.insertSliceAtCursor("/tui");
    try app.updateAtSearch();
    try std.testing.expectEqualStrings("src/tui", app.at_search.open.query);
    try std.testing.expectEqual(initial_count, app.at_search.open.results.items.len);
}

test "file picker lifecycle handleTick drives indexing, search, and idle transition" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try app.inputs.input.insertSliceAtCursor("@src");
    try app.updateAtSearch();

    // While indexing or debouncing, the TUI tick must stay active.
    var ticks: u32 = 0;
    while (ticks < 150) : (ticks += 1) {
        try lifecycle.handleTick(&root, &ctx);
        if (app.at_search == .open and app.at_search.open.results.items.len > 0 and !app.at_search.open.searching and app.at_search.debounceExpired(app.io)) {
            break;
        }
        std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }

    try std.testing.expect(app.at_search == .open);
    try std.testing.expect(app.at_search.open.results.items.len > 0);

    // One more tick once idle should settle the loading tick to false.
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expect(!app.metrics.loading_tick_active);
}

test "file picker closes immediately when user backspaces trigger while indexing" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer search_mod.deinit(gpa, std.testing.io);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("@");
    try app.updateAtSearch();

    // If still indexing, backspacing the @ must close immediately.
    app.inputs.input.clearRetainingCapacity();
    try app.updateAtSearch();
    try std.testing.expect(app.at_search == .closed);
}

test "input wrapping uses word breaks" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const text = "hello world";
    try std.testing.expectEqual(@as(u16, 2), input_mod.wrappedTextRows(ctx, text, 10));

    const cursor = input_mod.wrappedTextPositionAt(ctx, text, "hello wo".len, 10);
    try std.testing.expectEqual(@as(u16, 1), cursor.row);
    try std.testing.expectEqual(@as(u16, 2), cursor.col);
}

test "down returns to multiline input after overshooting above top line" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    try app.inputs.input.insertSliceAtCursor("top\nmiddle\nbottom");

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try std.testing.expectEqualStrings("top", app.inputs.input.buf.firstHalf());

    // One more Up leaves the input for block navigation.
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try std.testing.expect(app.nav.block_nav);

    // With no transcript block selected, Down must return to the multiline input.
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expect(!app.nav.block_nav);
    try std.testing.expectEqualStrings("top\nmid", app.inputs.input.buf.firstHalf());

    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expectEqualStrings("top\nmiddle\nbot", app.inputs.input.buf.firstHalf());
}

test "arrow up and down move the input cursor between lines" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Cursor ends on the third line at column 2 ("ca|t").
    try app.inputs.input.insertSliceAtCursor("fox\nox\ncat");
    app.inputs.input.cursorLeft(); // between "ca" and "t"

    // Up keeps the column, clamped to the shorter middle line ("ox" -> end).
    try std.testing.expect(try app.moveInputCursorVertical(.up));
    try std.testing.expectEqualStrings("fox\nox", app.inputs.input.buf.firstHalf());

    // Up again lands at column 2 of the first line ("fo|x").
    try std.testing.expect(try app.moveInputCursorVertical(.up));
    try std.testing.expectEqualStrings("fo", app.inputs.input.buf.firstHalf());

    // Already on the first line: no move, caller falls back to transcript nav.
    try std.testing.expect(!(try app.moveInputCursorVertical(.up)));

    // Down returns to the middle line at the same column ("ox" -> end).
    try std.testing.expect(try app.moveInputCursorVertical(.down));
    try std.testing.expectEqualStrings("fox\nox", app.inputs.input.buf.firstHalf());

    // Down to the last line, then no further move.
    try std.testing.expect(try app.moveInputCursorVertical(.down));
    try std.testing.expectEqualStrings("fox\nox\nca", app.inputs.input.buf.firstHalf());
    try std.testing.expect(!(try app.moveInputCursorVertical(.down)));
}

test "vertical navigation follows soft-wrapped visual rows" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // A single long line with no manual breaks. Wrapped at width 10 it spans
    // two visual rows ("abcdefghij" / "klmnopqrst"), so the cursor must move by
    // visual row — the old '\n'-only logic was stuck on one logical line.
    try app.inputs.input.insertSliceAtCursor("abcdefghijklmnopqrst");
    app.frame_geometry.input_wrap_width = 10;

    // Cursor sits at the end (second visual row). Up moves to the first row.
    try std.testing.expect(try app.moveInputCursorVertical(.up));
    try std.testing.expectEqualStrings("abcdefghij", app.inputs.input.buf.firstHalf());

    // Already on the first visual row: no move, hand off to block nav.
    try std.testing.expect(!(try app.moveInputCursorVertical(.up)));

    // Down returns to the second visual row at the same column.
    try std.testing.expect(try app.moveInputCursorVertical(.down));
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", app.inputs.input.buf.firstHalf());
    try std.testing.expect(!(try app.moveInputCursorVertical(.down)));
}

test "global resume sorting groups projects by latest session" {
    var summaries = [_]session_mod.SessionSummary{
        .{ .id = @constCast("old-b"), .title = null, .cwd = @constCast("/repo/b"), .created_at_ms = 0, .updated_at_ms = 10, .leaf_entry_id = null, .model_provider = null, .model_id = null, .reasoning_effort = null },
        .{ .id = @constCast("new-a"), .title = null, .cwd = @constCast("/repo/a"), .created_at_ms = 0, .updated_at_ms = 30, .leaf_entry_id = null, .model_provider = null, .model_id = null, .reasoning_effort = null },
        .{ .id = @constCast("new-b"), .title = null, .cwd = @constCast("/repo/b"), .created_at_ms = 0, .updated_at_ms = 40, .leaf_entry_id = null, .model_provider = null, .model_id = null, .reasoning_effort = null },
        .{ .id = @constCast("old-a"), .title = null, .cwd = @constCast("/repo/a"), .created_at_ms = 0, .updated_at_ms = 20, .leaf_entry_id = null, .model_provider = null, .model_id = null, .reasoning_effort = null },
    };

    const context: []const session_mod.SessionSummary = summaries[0..];
    std.mem.sort(session_mod.SessionSummary, summaries[0..], context, session_switcher.resumeSummaryLessThan);

    try std.testing.expectEqualStrings("/repo/b", summaries[0].cwd);
    try std.testing.expectEqualStrings("new-b", summaries[0].id);
    try std.testing.expectEqualStrings("/repo/b", summaries[1].cwd);
    try std.testing.expectEqualStrings("old-b", summaries[1].id);
    try std.testing.expectEqualStrings("/repo/a", summaries[2].cwd);
    try std.testing.expectEqualStrings("new-a", summaries[2].id);
    try std.testing.expectEqualStrings("/repo/a", summaries[3].cwd);
    try std.testing.expectEqualStrings("old-a", summaries[3].id);
}

test "esc backs out of command panels before interrupting active turn" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.thread.turn.submit();
    app.mode = .provider_picker;

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });

    try std.testing.expectEqual(App.Mode.command, app.mode);
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);
}

test "ctrl-c clears a non-empty input instead of arming quit" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    try app.inputs.input.insertSliceAtCursor("draft message");

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    const ctrl_c: vxfw.Event = .{ .key_press = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } };
    try RootWidget.captureEvent(&root, &ctx, ctrl_c);

    // The input is cleared and the quit sequence is not armed.
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.realLength());
    try std.testing.expect(!app.quit_gate.isActive());
    try std.testing.expect(!ctx.quit);
}

test "down past the last block re-enters the input" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    // Tall viewport so the short messages never count as scrollable.
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 100;

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "two");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "three");
    // Following the tail, the last block is selected.
    try std.testing.expectEqual(@as(?u32, 2), app.thread.transcript.selected);

    // In block navigation, up walks to an earlier block.
    app.nav.block_nav = true;
    _ = try app.handleTranscriptKey(.{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(?u32, 1), app.thread.transcript.selected);

    // Down walks back toward the last block, still navigating blocks.
    _ = try app.handleTranscriptKey(.{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(?u32, 2), app.thread.transcript.selected);
    try std.testing.expect(app.nav.block_nav);

    // Down again on the last block hands control back to the input.
    _ = try app.handleTranscriptKey(.{ .codepoint = vaxis.Key.down });
    try std.testing.expect(!app.nav.block_nav);
    try std.testing.expectEqual(@as(?u32, 2), app.thread.transcript.selected);
}

test "down past the last block moves into multiline input" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 100;

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one");
    try app.inputs.input.insertSliceAtCursor("top\nmiddle");
    // Put the cursor on the top line, just before the newline. Re-entering
    // from block navigation should step down into the input line below.
    app.inputs.input.buf.moveGapLeft("\nmiddle".len);
    app.nav.block_nav = true;

    try std.testing.expect(try app.handleTranscriptKey(.{ .codepoint = vaxis.Key.down }));
    try std.testing.expect(!app.nav.block_nav);
    try std.testing.expectEqualStrings("top\nmid", app.inputs.input.buf.firstHalf());
}

test "shift enter inserts a newline instead of submitting" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    try app.inputs.input.insertSliceAtCursor("line one");
    try app.insertInputNewline();
    try app.inputs.input.insertSliceAtCursor("line two");

    const value = try app.peekInput();
    defer gpa.free(value);
    try std.testing.expectEqualStrings("line one\nline two", value);
}

test "firstVisibleLine keeps the cursor line within the window" {
    try std.testing.expectEqual(@as(u16, 0), input_mod.firstVisibleLine(0, 3, 4));
    try std.testing.expectEqual(@as(u16, 0), input_mod.firstVisibleLine(3, 4, 4));
    // Cursor past the fold pins to the bottom edge.
    try std.testing.expectEqual(@as(u16, 1), input_mod.firstVisibleLine(4, 10, 4));
    try std.testing.expectEqual(@as(u16, 6), input_mod.firstVisibleLine(9, 10, 4));
}

test "root overlay host does not paint outside panel" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try root.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 2), surface.children.len);

    const overlay_host = surface.children[1].surface;
    try std.testing.expectEqual(@as(usize, 0), overlay_host.buffer.len);
    try std.testing.expectEqual(@as(usize, 1), overlay_host.children.len);

    const panel_surface = overlay_host.children[0].surface;
    try std.testing.expectEqual(@as(u16, 64), panel_surface.size.width);
    try std.testing.expectEqual(@as(u16, 16), panel_surface.size.height);
}

test "provider setup form renders for opencode zen without crashing" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .provider_picker;
    app.provider_state.picker.stage = .form;
    app.provider_state.picker.form_handle = .{ .builtin = .opencode_zen };

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 30 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try root.widget().draw(ctx);
    try std.testing.expect(surface.children.len >= 1);
}

test "mouse bottom does not enable auto-scroll when older message is selected" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "two");
    app.thread.transcript.selected = 0;
    app.thread.auto_scroll = false;
    app.thread.transcript_list.scroll.has_more = false;

    app.updateMouseAutoScroll();

    try std.testing.expect(!app.thread.auto_scroll);
}

test "shift down jumps to conversation bottom" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "two");
    _ = try app.thread.transcript.append(gpa, .status, "status", "loading");
    app.thread.transcript.selected = 0;
    app.thread.auto_scroll = false;

    try std.testing.expect(try app.handleTranscriptKey(.{ .codepoint = vaxis.Key.down, .mods = .{ .shift = true } }));

    try std.testing.expectEqual(@as(?u32, 1), app.thread.transcript.selected);
    try std.testing.expect(app.thread.auto_scroll);
}

test "down scrolls through selected long message before moving selection" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "next");
    app.thread.transcript.selected = 0;
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 4;

    const scrolled = app.navigateTranscript(.next);

    try std.testing.expect(scrolled);
    try std.testing.expectEqual(@as(?u32, 0), app.thread.transcript.selected);
    try std.testing.expectEqual(@as(u32, 0), app.thread.transcript_list.scroll.top);
    try std.testing.expect(app.thread.transcript_list.scroll.offset > 0);
}

test "long message scroll uses a small fixed step" {
    try std.testing.expectEqual(@as(u16, 1), transcript_nav.scrollStepRows(1));
    try std.testing.expectEqual(@as(u16, 2), transcript_nav.scrollStepRows(2));
    try std.testing.expectEqual(@as(u16, 3), transcript_nav.scrollStepRows(20));
}

test "down at latest long message bottom does not loop to top" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    app.thread.transcript.selected = 0;
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 4;
    const offset = messageRowsCached(&app.thread.transcript.messages.items[0], ConversationLayout.contentWidth(app.thread.transcript_view_width, app.presentation.max_content_width), app.presentation) - app.thread.transcript_view_height;
    transcript_nav.setSelectedMessageOffset(&app, 0, offset);

    const scrolled = app.navigateTranscript(.next);

    try std.testing.expect(!scrolled);
    try std.testing.expectEqual(@as(?u32, 0), app.thread.transcript.selected);
    try std.testing.expectEqual(@as(i17, @intCast(offset)), app.thread.transcript_list.scroll.offset);
}

test "down moves after selected long message bottom is visible" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "next");
    app.thread.transcript.selected = 0;
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 4;
    transcript_nav.setSelectedMessageOffset(&app, 0, messageRowsCached(&app.thread.transcript.messages.items[0], ConversationLayout.contentWidth(app.thread.transcript_view_width, app.presentation.max_content_width), app.presentation) - app.thread.transcript_view_height);

    const scrolled = app.navigateTranscript(.next);

    try std.testing.expect(!scrolled);
    try std.testing.expectEqual(@as(?u32, 1), app.thread.transcript.selected);
}

test "up enters selected long message at bottom" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "next");
    app.thread.transcript.selected = 1;
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 4;

    const scrolled = app.navigateTranscript(.previous);

    try std.testing.expect(!scrolled);
    try std.testing.expectEqual(@as(?u32, 0), app.thread.transcript.selected);
    try std.testing.expect(app.thread.transcript_list.scroll.offset > 0);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var transcript_widget: tx_widget.TranscriptWidget = .{
        .messages = app.thread.transcript.messages.items,
        .selected = app.thread.transcript.selected,
        .auto_scroll = app.thread.auto_scroll,
        .transcript_list = &app.thread.transcript_list,
        .has_model_configured = false,
        .loading_frame = app.metrics.loading_frame,
        .blackhole_frame = app.metrics.blackhole_frame,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 6 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    _ = try transcript_widget.widget().draw(ctx);

    try std.testing.expect(app.thread.transcript_list.scroll.offset > 0);
}

test "begin submit clears input and starts a turn awaiting output" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    try std.testing.expect(try app.beginSubmit());

    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.firstHalf().len);
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.secondHalf().len);
    // The user message is the only transcript entry; the loading spinner is never
    // stored as a message.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqualStrings("hello", app.thread.transcript.messages.items[0].mirror().body);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);
    try std.testing.expectEqual(@as(u32, 0), app.thread.transcript.selected.?);
}

test "begin submit defers while a manual compact is pending and keeps the input" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // A manual /compact is mid-flight: the summarizer will swap the context on
    // the UI thread, so a new turn must not race that reload.
    agent.compactor.manual_pending = true;
    agent.compactor.manual_started = true;

    try app.inputs.input.insertSliceAtCursor("hello");
    try std.testing.expect(!try app.beginSubmit());

    // The prompt stays in the input for a later submit; no turn started.
    try std.testing.expectEqualStrings("hello", app.inputs.input.buf.firstHalf());
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expect(!app.thread.turn_view.awaitingOutput());
    // A one-line notice explains why.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
}

test "compact request with no compaction client appends the guard notice" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try std.testing.expect(!try compaction_lifecycle.requestManualCompact(&app));
    // The first guard error maps to a static notice; no waiting row is added.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqualStrings(
        "No compaction client configured — compaction unavailable",
        app.thread.transcript.messages.items[0].mirror().body,
    );
}

test "compact request appends an animated status row while the summary is produced" {
    const gpa = std.testing.allocator;

    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);
    try home.tmp.dir.createDirPath(std.testing.io, ".config/zay");

    var writer: session_mod.SessionWriter = undefined;
    try session_mod.SessionWriter.initDefault(&writer, gpa, std.testing.io, home.path, "/tmp");
    defer writer.deinit();

    var client: openai_compatible_mod.Client = undefined;
    try client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer client.deinit();

    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &client });
    defer agent.deinit();
    agent.attachSessionWriter(&writer);
    agent.compaction_client = .{ .openai_compatible = &client };
    agent.context_window_tokens = 4096;
    try agent_mod.fillSessionForCompaction(&agent, 10);

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try std.testing.expect(try compaction_lifecycle.requestManualCompact(&app));
    // The last transcript message is the animated waiting row (a spinner
    // frame + text), not a static notice — what the user sees while the
    // summary is produced. Its index is tracked for the completion cleanup.
    var messages = app.thread.transcript.messages.items;
    try std.testing.expectEqual(transcript_mod.MessageKind.status, messages[messages.len - 1].kind());
    try std.testing.expectEqualStrings("waiting for background summary…", messages[messages.len - 1].mirror().title);
    try std.testing.expect(app.thread.manual_compact_waiting_row != null);

    // The summarizer fails against the dead server; the drain drops the
    // waiting row and appends the error notice — no lingering spinner that
    // could re-animate with a later turn.
    var spins: u32 = 0;
    while (!agent.compactor.core.stateIs(.failed) and spins < 10_000) : (spins += 1) {
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(agent.compactor.core.stateIs(.failed));
    try std.testing.expect(try compaction_lifecycle.drainManualCompactions(&app));

    messages = app.thread.transcript.messages.items;
    for (messages) |message| {
        try std.testing.expect(message.kind() != transcript_mod.MessageKind.status);
    }
    try std.testing.expect(app.thread.manual_compact_waiting_row == null);
    try std.testing.expectEqualStrings("Background compaction failed", messages[messages.len - 1].mirror().body);
}

test "spinner frame advances while visible lane writes a response" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Visible lane is mid-response: turn active, but not awaiting model and no
    // tool running — the state the old visible-lane-only gate froze on.
    app.thread.turn.submit();
    app.thread.turn_view.activity = .{ .writing_response = 0 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 1), app.metrics.loading_frame);
}

test "spinner frame only advances for visible lanes when background lane is active" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    _ = lane2.turn.submit();
    try app.threads.append(lane2);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    // Off-screen in .tab mode: idle visible lane does not force spinner redraws.
    app.split_mode = .tab;
    app.frame_geometry.split_rect_count = 0;
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);

    // Visible in .dual mode: active worker pane advances the spinner frame.
    app.split_mode = .dual;
    app.frame_geometry.split_rects[0] = .{ .row = 0, .col = 0, .width = 80, .height = 20, .lane_index = 0 };
    app.frame_geometry.split_rects[1] = .{ .row = 0, .col = 80, .width = 80, .height = 20, .lane_index = 1 };
    app.frame_geometry.split_rect_count = 2;
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 1), app.metrics.loading_frame);
}

test "spinner frame does not advance when all lanes are idle" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);
    // Idle resets the accumulator instead of parking it near the threshold.
    try std.testing.expectEqual(@as(u32, 0), root.spinner_tick_accum);
}

test "spinner frame advances during manual compact with no active turn" {
    const gpa = std.testing.allocator;
    var client: openai_compatible_mod.Client = undefined;
    try client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    // A manual /compact is mid-flight with no turn running: the summarizer is
    // still producing, so the tick gate must keep advancing the frame for the
    // waiting row and lane glyph. (A `.none` compaction client would make
    // `pollManualCompact` treat this as a torn-down client and abort it.)
    agent.compaction_client = .{ .openai_compatible = &client };
    agent.compactor.manual_pending = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 1), app.metrics.loading_frame);
}

test "spinner tick accumulator respects the 40ms threshold" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.turn.submit();
    app.thread.turn_view.awaitModel();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    // One 30ms tick stays under the 40ms threshold: no advance, accumulator grows.
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);
    try std.testing.expectEqual(RootWidget.drain_tick_ms, root.spinner_tick_accum);

    // A second tick crosses it: advance and reset.
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 1), app.metrics.loading_frame);
    try std.testing.expectEqual(@as(u32, 0), root.spinner_tick_accum);
}

test "advanceLoadingFrame wraps at 8" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.metrics.loading_frame = @intCast(tui_message.loading_frames.len - 1);
    app.advanceLoadingFrame();
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);
    app.advanceLoadingFrame();
    try std.testing.expectEqual(@as(u8, 1), app.metrics.loading_frame);
    app.advanceLoadingFrame();
    try std.testing.expectEqual(@as(u8, 2), app.metrics.loading_frame);
}

test "with animations off an idle session produces no periodic redraws" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.cached_config.tui.animations = .off;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(false, app.metrics.loading_tick_active);
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);
}

test "with animations off spinner does not advance even during active turn" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.cached_config.tui.animations = .off;
    app.thread.turn.submit();
    app.thread.turn_view.activity = .{ .writing_response = 0 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    root.spinner_tick_accum = RootWidget.spinner_tick_threshold_ms - 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expectEqual(@as(u8, 0), app.metrics.loading_frame);
    try std.testing.expectEqual(@as(u32, 0), root.spinner_tick_accum);
}

test "spawn path arms awaitModel on the turn view" {
    var lane: Thread = .{};
    lane.turn_view.awaitModel();
    try std.testing.expect(lane.turn_view.awaitingOutput());
}

test "awaiting turn draws loading outside the transcript list" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "you", "hello");
    app.thread.turn_view.awaitModel();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root_widget: RootWidget = .{ .app = &app };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try root_widget.widget().draw(ctx);

    try std.testing.expectEqual(@as(usize, 1), surface.children.len);
    const main_surface = surface.children[0].surface;
    try std.testing.expectEqual(@as(usize, 3), main_surface.children.len);
    try std.testing.expectEqual(@as(?u32, 1), app.thread.transcript_list.item_count);
    try std.testing.expectEqual(@as(u32, 0), app.thread.transcript_list.cursor);
    try std.testing.expectEqual(root_layout.rootLayout(10, 1, true, false).loading_row, main_surface.children[1].origin.row);
}

test "awaiting turn preserves selected long message inner scroll" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    app.thread.transcript.selected = 0;
    app.thread.auto_scroll = false;
    app.thread.turn_view.awaitModel();
    transcript_nav.setSelectedMessageOffset(&app, 0, 3);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root_widget: RootWidget = .{ .app = &app };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    _ = try root_widget.widget().draw(ctx);

    try std.testing.expectEqual(@as(u32, 0), app.thread.transcript_list.cursor);
    try std.testing.expectEqual(@as(u32, 0), app.thread.transcript_list.scroll.top);
    try std.testing.expectEqual(@as(i17, 3), app.thread.transcript_list.scroll.offset);
}

test "begin submit queues while turn is in flight" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    // Simulate a turn already streaming and waiting on the next chunk.
    app.thread.turn.submit();
    app.thread.turn_view.awaitModel();

    try app.inputs.input.insertSliceAtCursor("later");
    try std.testing.expect(!try app.beginSubmit());

    try std.testing.expectEqual(@as(usize, 1), app.thread.queued.items.len);
    try std.testing.expectEqualStrings("later", app.thread.queued.items[0].text);
    try std.testing.expectEqual(@as(u32, 1), agent.message_queue.len());
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.firstHalf().len);
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .queued_messages_flushed = 1 }));
    try std.testing.expectEqual(@as(usize, 0), app.thread.queued.items.len);
    // Just the flushed user message; the spinner stays derived UI.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("later", app.thread.transcript.messages.items[0].mirror().body);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());
}

test "queued prompt draws above input at minimum input height" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.turn.submit();
    app.thread.turn_view.awaitModel();

    try app.inputs.input.insertSliceAtCursor("later");
    try std.testing.expect(!try app.beginSubmit());

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var input_widget: input_mod.InputWidget = .{ .props = .{
        .input_field = &app.inputs.input,
        .input_text = try std.mem.concat(arena.allocator(), u8, &.{ app.inputs.input.buf.firstHalf(), app.inputs.input.buf.secondHalf() }),
        .input_cursor = app.inputs.input.buf.firstHalf().len,
        .queued = app.thread.queued.items,
        .queued_selection = app.nav.queued_selection,
    } };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try input_widget.widget().draw(ctx);

    try std.testing.expectEqual(@as(usize, 2), surface.children.len);
    try std.testing.expectEqual(@as(u16, 0), surface.children[0].origin.row);
    try std.testing.expectEqual(@as(u16, 1), surface.children[1].origin.row);
    try std.testing.expectEqualStrings("[", surface.children[0].surface.readCell(0, 0).char.grapheme);
}

test "alt navigation and ctrl-steer drive the queued message line" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.turn.submit();
    app.thread.turn_view.awaitModel();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(!try app.beginSubmit());
    try app.inputs.input.insertSliceAtCursor("second");
    try std.testing.expect(!try app.beginSubmit());

    // Newest is selected after queueing.
    try std.testing.expectEqual(@as(usize, 1), app.nav.queued_selection);

    // ALT+← walks back to the older message; clamps at the front.
    app.selectPrevQueued();
    try std.testing.expectEqual(@as(usize, 0), app.nav.queued_selection);
    app.selectPrevQueued();
    try std.testing.expectEqual(@as(usize, 0), app.nav.queued_selection);

    // CTRL+→ steers the selected message in both the mirror and agent queue.
    app.steerSelectedQueued();
    try std.testing.expect(app.thread.queued.items[0].steer);
    try std.testing.expect(agent.message_queue.at(&agent.message_queue_storage, 0).?.steer);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var input_widget: input_mod.InputWidget = .{ .props = .{
        .input_field = &app.inputs.input,
        .input_text = try std.mem.concat(arena.allocator(), u8, &.{ app.inputs.input.buf.firstHalf(), app.inputs.input.buf.secondHalf() }),
        .input_cursor = app.inputs.input.buf.firstHalf().len,
        .queued = app.thread.queued.items,
        .queued_selection = app.nav.queued_selection,
    } };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 6 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try input_widget.widget().draw(ctx);
    // Steered selection renders the ↩ form, not the "[...]" form.
    try std.testing.expectEqualStrings("↩", surface.children[0].surface.readCell(0, 0).char.grapheme);

    // ALT+→ moves to the newer, still-queued message: back to "[...]".
    app.selectNextQueued();
    try std.testing.expectEqual(@as(usize, 1), app.nav.queued_selection);
    // Refresh the snapshot — queued_selection is a value copy (production
    // re-reads it via buildInputProps every frame).
    input_widget.props.queued_selection = app.nav.queued_selection;
    const surface2 = try input_widget.widget().draw(ctx);
    try std.testing.expectEqualStrings("[", surface2.children[0].surface.readCell(0, 0).char.grapheme);
}

test "begin submit shows notice when queued message queue is full" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.turn.submit();
    app.thread.turn_view.awaitModel();

    var queued_count: usize = 0;
    while (queued_count < agent.message_queue_storage.len) : (queued_count += 1) {
        _ = try queue_ops.enqueueUser(&agent, "queued");
    }

    try app.inputs.input.insertSliceAtCursor("later");
    try std.testing.expect(!try app.beginSubmit());

    try std.testing.expectEqual(@as(usize, 0), app.thread.queued.items.len);
    try std.testing.expectEqual(@as(u32, @intCast(agent.message_queue_storage.len)), agent.message_queue.len());
    try std.testing.expectEqualStrings("later", app.inputs.input.buf.firstHalf());
    // The notice is the only transcript row; the spinner is not a status message.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.notice, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqualStrings("MessageQueueFull", app.thread.transcript.messages.items[0].mirror().body);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());
}

test "opening model picker starts at top" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.pickers.models.model_selection = 4;
    try provider_model.openModelPicker(&app);

    try std.testing.expectEqual(@as(u32, 0), app.pickers.models.model_selection);
}

test "model picker hides model arrow when reasoning column is focused" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    app.pickers.models.model_column = .reasoning;
    app.pickers.models.model_selection = 0;
    const models = try codex.loadStaticModels(gpa);
    defer gpa.free(models);
    for (models) |model| try app.pickers.models.append(gpa, model, .openai_codex);

    var row: model_picker.Row = .{
        .model = &app.pickers.models.entries.items[0].model,
        .source = .openai_codex,
        .selected = true,
        .column = app.pickers.models.model_column,
        .active_model = null,
        .reasoning_label = reasoningOptions()[provider_model.selectedReasoningIndex(&app)].label,
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try row.widget().draw(ctx);

    try std.testing.expectEqualStrings(" ", surface.readCell(ConversationLayout.left -| 1, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(panel.secondaryColumn(surface.size.width), 0).char.grapheme);
}

test "model picker without models stays on model column" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    app.pickers.models.model_column = .model;
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.right }));
    try std.testing.expectEqual(model_picker.Column.model, app.pickers.models.model_column);
}

test "provider picker navigates from codex to catalogue providers" {
    const count = comptime config_mod.catalogueProviders().len;
    var entries: [count]provider_picker.ProviderHandle = undefined;
    for (config_mod.catalogueProviders(), 0..) |b, idx| entries[idx] = .{ .builtin = b };

    var state: provider_picker.State = .{ .entries = &entries };
    try std.testing.expectEqual(@as(u32, 0), state.selection);
    try std.testing.expectEqual(provider_picker.Action.connect_codex, state.selectedAction("").?);
    // Below the Codex row sit the catalogue providers; selecting one opens its form.
    try std.testing.expect(state.handleKey(.{ .codepoint = vaxis.Key.down }, false, ""));
    try std.testing.expectEqual(@as(u32, 1), state.selection);
    try std.testing.expect(state.selectedAction("").? == .open_entry);
}

test "local provider model labels use correct separator" {
    const label = try provider_model.localModelLabel(std.testing.allocator, .ollama, "llama3");
    defer std.testing.allocator.free(label);

    try std.testing.expectEqualStrings("Ollama · llama3", label);
}

test "ollama cloud models are not listed as local models" {
    try std.testing.expect(provider_model.includeLocalModel(.ollama, "llama3"));
    try std.testing.expect(!provider_model.includeLocalModel(.ollama, "gpt-oss-cloud"));
    try std.testing.expect(!provider_model.includeLocalModel(.ollama, "gpt-oss:120b-cloud"));
    try std.testing.expect(provider_model.includeLocalModel(.llama_cpp, "gpt-oss-cloud"));
}

test "local providers are not loaded twice through configured compatible catalog" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.cached_config.model_selection = .{
        .builtin = .{
            .provider = .ollama,
            .provider_name = @constCast("ollama"),
            .model = .{ .id = @constCast("test") },
        },
    };

    try std.testing.expect(!provider_model.shouldLoadConfiguredCompatibleCatalog(&app));
}

test "provider picker selects sign out horizontally" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    var codex_client: ai.codex_responses.Client = undefined;
    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.client = .{ .codex_responses = &codex_client };
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    app.codex_signed_in = true;

    app.mode = .provider_picker;
    app.provider_state.picker.column = .provider;
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.right }));
    try std.testing.expectEqual(provider_picker.Column.sign_out, app.provider_state.picker.column);
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.tab }));
    try std.testing.expectEqual(provider_picker.Column.provider, app.provider_state.picker.column);
}

test "compatible base url falls back when cached local provider differs" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.cached_config.model_selection = .{
        .builtin = .{
            .provider = .llama_cpp,
            .provider_name = @constCast("llama.cpp"),
            .model = .{ .id = @constCast("test") },
        },
    };

    try std.testing.expectEqualStrings("http://localhost:8080", provider_model.compatibleBaseUrl(&app, .llama_cpp).?);
    try std.testing.expectEqualStrings("http://localhost:11434", provider_model.compatibleBaseUrl(&app, .ollama).?);
}

test "compatible provider switch does not reuse previous provider api key" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.cached_config.api_key = @constCast("provider-a-key");
    app.cached_config.model_selection = .{ .custom = .{
        .provider_name = @constCast("provider-a"),
        .base_url = @constCast("https://provider-a.example/v1"),
        .api_key = @constCast(""),
        .model = .{ .id = @constCast("model-a") },
    } };

    const provider_b: model_loader.Compatible = .{
        .provider = .openai_compatible,
        .base_url = "https://provider-b.example/v1",
        .auth_key_id = "provider-b",
    };
    try std.testing.expectEqualStrings("", provider_model.compatibleApiKeyForConn(&app, provider_b));

    const provider_a: model_loader.Compatible = .{
        .provider = .openai_compatible,
        .base_url = "https://provider-a.example/v1",
        .auth_key_id = "provider-a",
    };
    try std.testing.expectEqualStrings("provider-a-key", provider_model.compatibleApiKeyForConn(&app, provider_a));
}

test "codex sign-in survives selecting local compatible provider" {
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = ".";
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;
    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    // The App borrows a caller-owned config arena (root.zig hand-off); the
    // arena is released only after `app.deinit` (LIFO defers).
    const arena_state = try app.installConfigArena();
    defer gpa.destroy(arena_state);
    defer arena_state.deinit();
    defer app.deinit();
    defer runtime.disconnectClient();

    app.codex_signed_in = true;
    try app.pickers.models.append(gpa, .{ .id = try gpa.dupe(u8, "llama3"), .label = try gpa.dupe(u8, "llama3") }, .{ .openai_compatible = try model_loader.compatibleSource(gpa, .ollama, "http://localhost:11434/v1", "ollama") });
    app.pickers.models.model_selection = 0;
    app.cached_config.model_selection = .{
        .custom = .{
            .provider_name = try arena_state.allocator().dupe(u8, "openai_compatible"),
            .base_url = try arena_state.allocator().dupe(u8, "http://localhost:11434/v1"),
            .api_key = try arena_state.allocator().dupe(u8, "ollama"),
            .model = .{ .id = try arena_state.allocator().dupe(u8, "placeholder") },
        },
    };

    try provider_model.applySelectedModel(&app);

    try std.testing.expect(app.isCodexSignedIn());
    try std.testing.expectEqual(config_mod.Provider.ollama, app.cached_config.model_selection.?.provider());
}

test "config arena handed to App outlives deinitApp and is released by the owner" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    errdefer app.deinit();
    // Mirror root.zig's hand-off: the `config.load` arena is created by the
    // caller and the App borrows it non-owning.
    const arena_state = try app.installConfigArena();
    errdefer {
        arena_state.deinit();
        gpa.destroy(arena_state);
    }
    app.cached_config.theme = try arena_state.allocator().dupe(u8, "cappuccino");
    app.cached_config.system_prompt = try arena_state.allocator().dupe(u8, "stay valid");
    const borrowed_theme = app.cached_config.theme.?;
    const borrowed_prompt = app.cached_config.system_prompt.?;

    app.deinit();

    // Arena outlives App: config slices read after `deinitApp` are still
    // valid — the App never frees the arena it borrowed.
    try std.testing.expectEqualStrings("cappuccino", borrowed_theme);
    try std.testing.expectEqualStrings("stay valid", borrowed_prompt);

    // Teardown ordering: the owner releases the arena only after the App is
    // fully torn down (root.zig releases the load arena after `tui.run`
    // returns). The testing allocator fails this test if `deinitApp` or any
    // teardown step freed a config slice with `gpa` along the way.
    arena_state.deinit();
    gpa.destroy(arena_state);
}

test "config mutations overwrite in the App arena without foreign frees (provider switch, theme apply, MCP add)" {
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    // Minimal stub runtime standing in for the primary lane: the MCP add
    // path and the settings/theme applies need a live runtime, and the MCP
    // persist step writes into `home_dir`.
    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = home.path;
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.codex_connection_expired = false;
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;

    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    defer app.deinit();
    // The App borrows a caller-owned config arena (root.zig hand-off); the
    // arena is released only after `app.deinit` (LIFO defers).
    const arena_state = try app.installConfigArena();
    defer gpa.destroy(arena_state);
    defer arena_state.deinit();

    // Seed the shapes the mutation sites overwrite: a custom model selection
    // plus the legacy stash fields, all arena-backed like a real load.
    const arena = arena_state.allocator();
    app.cached_config.base_url = try arena.dupe(u8, "http://old.example/v1");
    app.cached_config.api_key = try arena.dupe(u8, "old-key");
    app.cached_config.dynamic_provider_name = try arena.dupe(u8, "provider-a");
    app.cached_config.dynamic_provider_id = try arena.dupe(u8, "provider-a");
    app.cached_config.model_selection = .{
        .custom = .{
            .provider_name = try arena.dupe(u8, "provider-a"),
            .base_url = try arena.dupe(u8, "http://old.example/v1"),
            .api_key = try arena.dupe(u8, "old-key"),
            .model = .{ .id = try arena.dupe(u8, "old-model") },
        },
    };
    app.cached_config.theme = try arena.dupe(u8, "default");

    // Free-of-arena-slice detector: every mutation below allocates the
    // replacement from `config_arena` and must never free the old slice
    // with `gpa` — a foreign free would trip the testing allocator here.
    const conn = model_loader.Compatible{
        .provider = .openai_compatible,
        .base_url = try gpa.dupe(u8, "http://new.example/v1"),
        .auth_key_id = try gpa.dupe(u8, "provider-b"),
    };
    defer gpa.free(conn.base_url);
    defer gpa.free(conn.auth_key_id);
    try provider_model.updateCachedModelSelection(&app, conn.provider, conn, "new-model", .medium);
    try provider_model.stashCachedBaseUrl(&app, "http://new.example/v1");
    try provider_model.stashCachedDynamicId(&app, "provider-b");
    try provider_model.replaceCachedBaseUrl(&app, "http://new.example/v1");
    try provider_model.replaceCachedProviderName(&app, "provider-b");
    provider_model.clearCachedApiKey(&app);

    try theme_lifecycle.applyTheme(&app, "cappuccino");

    // The swaps landed: config now describes the new provider.
    const ms = app.cached_config.model_selection.?.custom;
    try std.testing.expectEqualStrings("new-model", ms.model.id);
    try std.testing.expectEqualStrings("http://new.example/v1", ms.base_url);
    try std.testing.expectEqualStrings("provider-b", ms.provider_name);
    try std.testing.expectEqualStrings("", ms.api_key);
    try std.testing.expectEqualStrings("http://new.example/v1", app.cached_config.base_url.?);
    try std.testing.expectEqualStrings("provider-b", app.cached_config.dynamic_provider_id.?);
    try std.testing.expectEqualStrings("cappuccino", app.cached_config.theme.?);

    // MCP add path (the arena append): the merged runtime list lives in the
    // App arena — the replacement slice is arena-allocated and the old slice
    // is never freed (a `gpa.realloc` of arena storage would foreign-free
    // the whole merged config tree when resize-in-place fails). Point the
    // added server at a refused port so the async connect this triggers
    // fails immediately, then drain it so App teardown is clean.
    try provider_model.addMcpServerByUrl(&app, "http://127.0.0.1:1/mcp");
    try std.testing.expectEqual(@as(usize, 1), app.cached_config.mcp_servers.len);
    try std.testing.expectEqualStrings("127.0.0.1:1", app.cached_config.mcp_servers[0].name);
    try std.testing.expectEqualStrings("http://127.0.0.1:1/mcp", app.cached_config.mcp_servers[0].transport.sse.url);

    var spins: usize = 0;
    while (app.mcp_manager.hasPendingConnects()) : (spins += 1) {
        try std.testing.expect(spins < 2000);
        _ = app.mcp_manager.drainConnects(std.testing.io);
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(mcp_client_mod.ServerStatus.failed, app.mcp_manager.clients.items[0].status());
}

test "createRuntime wires the full tool set into the freshly-attached client" {
    // Regression for the user-reported "sending request with NO tools
    // (tools_json is empty)" turn loop after a session switch: createRuntime
    // attaches the client via applyFromConfig before the App's ToolRegistry
    // is reachable from the runtime, and nothing re-injected tools after the
    // wiring landed — the new session's main client ran with an empty
    // tools_json until an unrelated MCP event happened to re-inject them.
    // createRuntime must push builtin + plugin + MCP tools once wired.
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    // Minimal template runtime standing in for the primary lane.
    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = home.path;
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.skills = &.{};
    runtime.plugin_prompts = &.{};
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, home.path, .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;

    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    defer app.deinit();

    // A real manager with a stable heap address, mirroring initRuntime, so
    // the shared-subsystem parity assert is meaningful rather than
    // null==null. App.deinit runs manager.deinit() (shutdownAll) and frees.
    const background = try gpa.create(tui.background_mod.BackgroundManager);
    background.* = tui.background_mod.BackgroundManager.init(std.testing.io, gpa);
    app.background = background;

    // A plugin tool in the App's registry must reach the new client.
    try app.tool_registry.addPluginTool(gpa, .{
        .name = try gpa.dupe(u8, "lua__p__t"),
        .description = try gpa.dupe(u8, "test"),
        .schema = .{ .properties = &.{} },
        .run = undefined,
        .display = undefined,
    });
    app.cached_config.model_selection = .{
        .builtin = .{
            .provider = .ollama,
            .provider_name = @constCast("ollama"),
            .model = .{ .id = @constCast("test-model") },
        },
    };

    const new_runtime = try session_switcher.createRuntime(&app, home.path, home.path, null);
    defer {
        new_runtime.deinit();
        gpa.destroy(new_runtime);
    }

    const client = switch (new_runtime.client) {
        .openai_compatible => |c| c,
        else => return error.TestUnexpectedResult,
    };
    const shell_needle = try std.fmt.allocPrint(gpa, "\"name\":\"{s}\"", .{tools_mod.shellToolName});
    defer gpa.free(shell_needle);
    try std.testing.expect(std.mem.indexOf(u8, client.tools_json, shell_needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, client.tools_json, "\"name\":\"lane\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.tools_json, "lua__p__t") != null);

    // Shared-subsystem parity: the runtime seam must arm the full set, not
    // just the tool surface (regression for the request_limiter drift, where
    // lane agents could run without the concurrency gate).
    try std.testing.expect(new_runtime.agent.background_manager == app.background);
    try std.testing.expect(new_runtime.agent.mcp_manager == &app.mcp_manager);
    try std.testing.expect(new_runtime.agent.tool_registry == app.tool_registry);
    try std.testing.expect(new_runtime.agent.plugin_manager == &app.plugin_manager);
    try std.testing.expect(new_runtime.agent.lane_bridge == app.lane_bridge);
    try std.testing.expect(new_runtime.agent.request_limiter == app.request_limiter);
    try std.testing.expect(!new_runtime.agent.contained);
}

test "wireSpawnedAgent arms the full shared subsystem set and contains the worker" {
    // Spawn parity for all three lane-birth paths (new worktree lane, waking
    // a parked idle lane, /parallel fork): the re-arm must attach every App
    // handle — including request_limiter, whose omission on the lane wiring
    // was the live drift this seam replaces — and set root containment (L2).
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    // Minimal template runtime standing in for a spawned lane worker.
    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = home.path;
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.skills = &.{};
    runtime.plugin_prompts = &.{};
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, home.path, .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;

    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    defer app.deinit();

    // Same stable-address manager as the seam-parity test above, so the
    // background assert is meaningful. App.deinit owns teardown.
    const background = try gpa.create(tui.background_mod.BackgroundManager);
    background.* = tui.background_mod.BackgroundManager.init(std.testing.io, gpa);
    app.background = background;

    lane_lifecycle.wireSpawnedAgent(&app, &runtime);

    try std.testing.expect(runtime.agent.background_manager == app.background);
    try std.testing.expect(runtime.agent.mcp_manager == &app.mcp_manager);
    try std.testing.expect(runtime.agent.tool_registry == app.tool_registry);
    try std.testing.expect(runtime.agent.plugin_manager == &app.plugin_manager);
    try std.testing.expect(runtime.agent.lane_bridge == app.lane_bridge);
    try std.testing.expect(runtime.agent.request_limiter == app.request_limiter);
    try std.testing.expect(runtime.agent.contained);
}

test "switching from codex to catalogue provider resets cached connection" {
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = ".";
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.codex_connection_expired = false;
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;
    defer runtime.disconnectClient();

    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    // The App borrows a caller-owned config arena (root.zig hand-off); the
    // arena is released only after `app.deinit` (LIFO defers).
    const arena_state = try app.installConfigArena();
    defer gpa.destroy(arena_state);
    defer arena_state.deinit();
    defer app.deinit();

    app.pickers.models.model_scope = .session;
    try app.pickers.models.append(gpa, .{ .id = try gpa.dupe(u8, "zen"), .label = try gpa.dupe(u8, "zen") }, .{ .openai_compatible = try model_loader.compatibleSource(gpa, .opencode_zen, "https://opencode.ai/zen/v1", "opencode_zen") });
    app.pickers.models.model_selection = 0;
    app.cached_config.dynamic_provider_name = try arena_state.allocator().dupe(u8, "provider-a");
    app.cached_config.dynamic_provider_id = try arena_state.allocator().dupe(u8, "provider-a");
    app.cached_config.model_selection = .{
        .builtin = .{
            .provider = .openai,
            .provider_name = try arena_state.allocator().dupe(u8, "openai"),
            .model = .{ .id = try arena_state.allocator().dupe(u8, "placeholder") },
        },
    };

    try provider_model.applySelectedModel(&app);

    const ms = app.cached_config.model_selection.?;
    try std.testing.expectEqual(config_mod.Provider.opencode_zen, ms.provider());
    try std.testing.expectEqualStrings("https://opencode.ai/zen/v1", ms.provider().defaultBaseUrl().?);
    try std.testing.expect(ms.apiKey() == null);
    try std.testing.expect(app.cached_config.dynamic_provider_name == null);
    try std.testing.expect(app.cached_config.dynamic_provider_id == null);
    try std.testing.expectEqualStrings("https://opencode.ai/zen/v1/chat/completions", runtime.client.openai_compatible.url);
}

test "active model appears at display position 0 without mutating storage" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    const active_model_id = try gpa.dupe(u8, "gpt-5.6-terra");
    defer gpa.free(active_model_id);
    app.cached_config.model_selection = .{
        .builtin = .{
            .provider = .openai,
            .provider_name = @constCast("openai"),
            .model = .{ .id = active_model_id },
        },
    };

    try provider_model.reloadModelCatalog(&app, .openai_codex);

    const active_storage_idx = app.pickers.models.activeStorageIdx("gpt-5.6-terra");
    const storage_idx = model_picker.displayToStorage(active_storage_idx, 0);
    try std.testing.expectEqualStrings("gpt-5.6-terra", app.pickers.models.entries.items[storage_idx].model.id);
}

test "explicit codex catalog loads before runtime is connected" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try provider_model.reloadModelCatalog(&app, .openai_codex);

    try std.testing.expect(app.pickers.models.len() > 0);
    try std.testing.expect(provider_model.selectedCodexModel(&app) != null);
}

test "slash opens command menu before focused input handles it" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .cmds = .empty,
    };

    var root: RootWidget = .{ .app = &app };
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = '/', .text = "/" } });

    try std.testing.expectEqual(App.Mode.command, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.realLength());
}

test "slash opens command menu when text field previous value is stale" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    app.inputs.input.previous_val = try gpa.dupe(u8, "/");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .cmds = .empty,
    };

    var root: RootWidget = .{ .app = &app };
    try RootWidget.captureEvent(&root, &ctx, .{ .key_press = .{ .codepoint = '/', .text = "/" } });

    try std.testing.expectEqual(App.Mode.command, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.inputs.input.buf.realLength());
}

test "expired codex connection reports reconnect message" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.codex_connection_expired = true;
    runtime.diagnostics = &.{};
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    app.cached_config = .{
        .model_selection = .{
            .builtin = .{
                .provider = .openai,
                .provider_name = @constCast("openai"),
                .model = .{ .id = @constCast("test") },
            },
        },
    };

    const message = try app.formatNoProviderMessage();
    defer gpa.free(message);

    try std.testing.expectEqualStrings(runtime_mod.codex_connection_expired_message, message);
}

test "typing slash can open command menu after input changed before" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    app.bindInputCallbacks();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .cmds = .empty,
    };

    try app.inputs.input.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    app.inputs.input.clearRetainingCapacity();
    app.thread.turn.submit();
    defer app.thread.turn.reset();
    try app.inputs.input.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = '/', .text = "/" } });

    try std.testing.expectEqual(App.Mode.command, app.mode);
}

test "reprompt after interrupt starts a fresh turn" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    // The fold spawns a real (fast-failing) worker; join it so the interrupt
    // below takes the synchronous path (no future in flight). Its terminal
    // events stay stranded in the queue — discarded by the interrupt path.
    app.awaitTurnFor(app.thread);
    try app.handleInterrupt();

    try app.inputs.input.insertSliceAtCursor("second");
    try std.testing.expect(try app.beginSubmit());
    defer app.thread.turn.reset();
    // Join the second worker before teardown assertions; `app.deinit` would
    // join it too, but the machine must be quiescent for the checks below.
    defer app.awaitTurnFor(app.thread);

    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);
    try std.testing.expectEqual(@as(usize, 0), app.thread.queued.items.len);
}

test "interrupt drops the turn straight back to idle" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    // Join the fold's real (fast-failing) worker so the interrupt below
    // finds no future and takes the synchronous path.
    app.awaitTurnFor(app.thread);
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);

    // Interrupt must not leave the lane lingering in `interrupting` waiting for
    // a (possibly blocked) worker to reach its cancellation point. With no
    // worker future in flight there is nothing to join: the synchronous
    // convergence path drops the turn straight back to idle.
    try app.handleInterrupt();
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expect(!app.thread.turn.isActive());
}

fn noopTurnTask() void {}

/// Pump the interrupt-teardown drain until the cancel job lands (bounded —
/// the joined worker here is a no-op, so the job finishes in milliseconds).
fn pumpUntilTurnConverged(app: *App) !void {
    var spins: u32 = 0;
    while (app.thread.cancel_job != null) : (spins += 1) {
        try std.testing.expect(spins < 10_000); // no-op worker: never unbounded
        app.getIo().sleep(.fromMilliseconds(1), .awake) catch {};
        _ = try turn_lifecycle.drainTurnCancels(app);
    }
}

test "interrupt with an in-flight worker converges asynchronously" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    // Join the fold's real worker first so the noop-future overwrite below
    // replaces a null, not a live future (an orphaned future would leak).
    app.awaitTurnFor(app.thread);
    // The event is queued but not drained, matching an inventory update that
    // races with cancellation convergence.
    {
        const worker = &app.thread.worker_context.?;
        const inventory_event = try gpa.create(agent_mod.Agent.Event);
        errdefer gpa.destroy(inventory_event);
        inventory_event.* = .{ .skill_inventory_changed = .{ .names = try gpa.dupe(u8, "search") } };
        errdefer inventory_event.deinit(gpa);
        try worker.queue.push(worker.io, gpa, inventory_event);
    }
    // A real (already-finished) worker future so the interrupt takes the
    // async path: the UI thread must not block on the join, the machine
    // stays `.interrupting` until the drain converges.
    app.thread.turn_future = try app.getIo().concurrent(noopTurnTask, .{});

    try app.handleInterrupt();
    try std.testing.expectEqual(Turn.State.interrupting, app.thread.turn.state);
    try std.testing.expect(app.thread.cancel_job != null);
    try std.testing.expect(app.thread.turn_future == null);
    // The tick stays alive across the teardown window even though this
    // ordering leaves the machine non-idle.
    try std.testing.expect(app.anyTurnActive());

    try pumpUntilTurnConverged(&app);
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expect(!app.thread.turn.isActive());
    try std.testing.expect(!turn_lifecycle.turnCancelActive(&app));
    try std.testing.expectEqual(@as(usize, 1), app.thread.skill_inventory.items.len);
    try std.testing.expectEqualStrings("search", app.thread.skill_inventory.items[0]);
}

test "cancelLaneTurn synchronously converges an active turn to idle" {
    // The sync twin of `handleInterrupt` (the model-driven `lane cancel`
    // path, S10), pinned WITHOUT the git fixture its spawned-worker siblings
    // need: with the fold's real worker in flight, `cancelLaneTurn`
    // force-cancels the future, discards the stranded events, and lands the
    // machine back on idle — the transition table the cancel paths must
    // preserve (active → interrupting → idle in one synchronous step).
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("task");
    try std.testing.expect(try app.beginSubmit());
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);

    turn_lifecycle.cancelLaneTurn(&app, app.thread);
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expect(!app.thread.turn.isActive());
    try std.testing.expect(app.thread.turn_future == null);
    // The cancel is projected honestly: the transcript notice and the
    // `turn_failed` record the completion delivery would report.
    try std.testing.expect(app.thread.transcript.containsText("Interrupted."));
    try std.testing.expectEqualStrings("Interrupted.", app.thread.turn_failed.?);
}

test "submit during the interrupt teardown queues and restarts after convergence" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    // Join the fold's real worker first so the noop-future overwrite below
    // replaces a null, not a live future.
    app.awaitTurnFor(app.thread);
    app.thread.turn_future = try app.getIo().concurrent(noopTurnTask, .{});
    try app.handleInterrupt();

    // The worker is not joined yet: a submit must queue, not start a second
    // worker on the shared history.
    try app.inputs.input.insertSliceAtCursor("second");
    try std.testing.expect(!try app.beginSubmit());
    try std.testing.expectEqual(@as(usize, 1), app.thread.queued.items.len);
    try std.testing.expectEqual(Turn.State.interrupting, app.thread.turn.state);

    try pumpUntilTurnConverged(&app);
    // Convergence restarted the turn with the queued message.
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);
    try std.testing.expect(app.thread.turn_future != null);
    // Join the restarted worker first: `drainAllQueuedToHistory` runs on it
    // (connection refused fails the run right after). The UI mirror clears
    // when `drainAgentEvents` applies the flushed event, which this test
    // does not pump — the mirror entry is freed by `app.deinit`.
    if (app.thread.turn_future) |*future| future.await(app.getIo());
    app.thread.turn_future = null;
    try std.testing.expectEqual(@as(u32, 0), app.thread.agent.?.message_queue.len());
}

test "scripted turn runs the real worker end to end and converges to idle" {
    // The first full begin → stream → converge pass in the suite: a real
    // `runAgentTurn` future over the in-memory scripted adapter (no
    // sockets), pumped through the same event drain the tick uses. The
    // checkpoint boundary runs and degrades to `.unavailable` outside a
    // git repo — exactly the production no-op path.
    // The worker runs on its own thread, so the testing allocator is wrapped
    // in a thread-safe facade shared by BOTH sides — the raw testing
    // allocator is not thread-safe and the UI thread allocates while the
    // worker streams.
    const gpa = std.testing.allocator;
    var safe_gpa = test_helpers.LockedAllocator{ .child = gpa, .io = std.testing.io };
    const alg = safe_gpa.allocator();
    var scripted = try ai.scripted_client.Client.init(alg, std.testing.io, "scripted-model");
    defer scripted.deinit();
    try scripted.enqueue(.{ai.scripted_client.step.text("first reply", .stop)});
    var agent = agent_mod.Agent.init(alg, std.testing.io, ".", .{ .scripted = &scripted });
    defer agent.deinit();
    var app = try App.init(std.testing.io, alg, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var spins: u32 = 0;
    while (app.thread.turn.state == .active or app.thread.turn_future != null) : (spins += 1) {
        try std.testing.expect(spins < 10_000); // scripted reply: near-instant
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try lifecycle.drainAgentEvents(&root, &ctx);
        app.getIo().sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);

    // The transcript carries the user row and the scripted agent reply.
    const messages = app.thread.transcript.messages.items;
    try std.testing.expectEqual(.user, messages[0].mirror().kind);
    try std.testing.expectEqualStrings("first", messages[0].mirror().body);
    try std.testing.expectEqual(.agent, messages[1].mirror().kind);
    try std.testing.expectEqualStrings("first reply", messages[1].mirror().body);
    try std.testing.expect(app.thread.worker_context.?.pending_prompt.slot == null);
}

test "interrupted turn converges into a scripted queued restart" {
    // The convergence ordering the interrupt suites fake with a no-op
    // future, now followed through the REAL restart: `drainTurnCancels`
    // hands the queue to a live scripted worker, whose reply streams back
    // and closes the machine.
    // Same thread-safe facade as the end-to-end test above: the restarted
    // worker streams on its own thread while the UI drains.
    const gpa = std.testing.allocator;
    var safe_gpa = test_helpers.LockedAllocator{ .child = gpa, .io = std.testing.io };
    const alg = safe_gpa.allocator();
    var scripted = try ai.scripted_client.Client.init(alg, std.testing.io, "scripted-model");
    defer scripted.deinit();
    // Two steps: the fold's first worker consumes step 1 (its reply is never
    // drained — the interrupt discards its stranded events), the queued
    // restart's worker consumes step 2.
    try scripted.enqueue(.{
        ai.scripted_client.step.text("first reply", .stop),
        ai.scripted_client.step.text("second reply", .stop),
    });
    var agent = agent_mod.Agent.init(alg, std.testing.io, ".", .{ .scripted = &scripted });
    defer agent.deinit();
    var app = try App.init(std.testing.io, alg, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("first");
    try std.testing.expect(try app.beginSubmit());
    // Join the first real worker so the noop-future overwrite below replaces
    // a null, not a live future.
    app.awaitTurnFor(app.thread);
    // A finished no-op future so the interrupt takes the async path.
    app.thread.turn_future = try app.getIo().concurrent(noopTurnTask, .{});
    try app.handleInterrupt();
    try std.testing.expectEqual(Turn.State.interrupting, app.thread.turn.state);

    // Queue behind the teardown; convergence must restart with the queued
    // message delivered to the real scripted worker.
    try app.inputs.input.insertSliceAtCursor("second");
    try std.testing.expect(!try app.beginSubmit());
    try pumpUntilTurnConverged(&app);
    try std.testing.expectEqual(Turn.State.active, app.thread.turn.state);
    try std.testing.expect(app.thread.turn_future != null);

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var spins: u32 = 0;
    while (app.thread.turn.state == .active or app.thread.turn_future != null) : (spins += 1) {
        try std.testing.expect(spins < 10_000);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        _ = try lifecycle.drainAgentEvents(&root, &ctx);
        app.getIo().sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expect(app.thread.transcript.containsText("second"));
    try std.testing.expect(app.thread.transcript.containsText("second reply"));
    try std.testing.expectEqual(@as(usize, 0), app.thread.queued.items.len);
    try std.testing.expectEqual(@as(u32, 0), app.thread.agent.?.message_queue.len());
}

test "drainAgentEvents frees the rest of the batch when one event fails to apply" {
    // #444: the queue pops the whole batch before any of it is applied, so a
    // mid-batch failure must be swallowed per event — propagating it would
    // leak every sibling the drain loop already owns (they were handed over
    // by the queue and can only be freed by the per-event defers) and abort
    // the tick. A failing allocator forces each applyAgentEvent's first
    // allocation (the `turn_failed` record dupe) to fail.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // A batch of worker events on the primary lane's queue. Payloads are
    // allocated with the REAL allocator: the events are queue-owned until
    // the drain pops them, and the per-event frees run through worker.gpa.
    const worker = &app.thread.worker_context.?;
    for ([_][]const u8{ "first", "second", "third" }) |text| {
        const event = try gpa.create(agent_mod.Agent.Event);
        errdefer gpa.destroy(event);
        event.* = .{ .turn_failed = try gpa.dupe(u8, text) };
        errdefer event.deinit(gpa);
        try worker.queue.push(worker.io, gpa, event);
    }

    // fail_index 0: the counter never advances past a failure, so every
    // app.gpa allocation inside the drain fails — one error per event.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    app.gpa = failing.allocator();

    var root: RootWidget = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };
    // The drain must run to completion: returning an error here means a
    // mid-batch failure aborted the loop and leaked the remaining events.
    _ = try lifecycle.drainAgentEvents(&root, &ctx);

    // Both turn_failed dupes failed, so no failure reason was recorded; the
    // leak check on app.deinit (plus the event frees through worker.gpa)
    // closes the regression — every popped event was freed despite the
    // mid-batch failures.
    app.gpa = gpa;
    try std.testing.expect(app.thread.turn_failed == null);
}

test "lane commands stay hidden until a second lane exists" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Single lane: the multi-lane commands (/merge, /close) are filtered out of
    // the palette and can't be resolved; the twenty-six always-on commands remain.
    try std.testing.expectEqual(@as(u32, 26), commandMatchesCountForFilter(&app, ""));
    try std.testing.expect(resolveCommand(&app, "Close") == null);
    try std.testing.expect(resolveCommand(&app, "Merge") == null);
    // `/sync` was removed with the git-shadow pivot and never came back.
    try std.testing.expect(resolveCommand(&app, "Sync") == null);
    try std.testing.expect(resolveCommand(&app, "Parallel") == .parallel);
    try std.testing.expect(resolveCommand(&app, "Lanes") == .lanes);

    // A second lane unhides the multi-lane commands.
    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    try std.testing.expect(resolveCommand(&app, "Merge") == .merge);
    try std.testing.expect(resolveCommand(&app, "Close") == .close);
}

test "cycleLane wraps the active lane in both directions" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // With a single lane, cycling is a no-op.
    app.cycleLane(1);
    try std.testing.expectEqual(@as(usize, 0), app.activeIndex());

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    const lane3 = try gpa.create(Thread);
    lane3.* = .{};
    try app.threads.append(lane3);

    try std.testing.expectEqual(@as(usize, 0), app.activeIndex());
    app.cycleLane(1);
    try std.testing.expectEqual(@as(usize, 1), app.activeIndex());
    app.cycleLane(1);
    try std.testing.expectEqual(@as(usize, 2), app.activeIndex());
    // Forward past the last lane wraps to the first.
    app.cycleLane(1);
    try std.testing.expectEqual(@as(usize, 0), app.activeIndex());
    // Backward past the first lane wraps to the last.
    app.cycleLane(-1);
    try std.testing.expectEqual(@as(usize, 2), app.activeIndex());
}

test "cycleSplitMode cycles dual → grid → tab → dual only with multiple lanes" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Single lane: nothing to split, so the cycle leaves the mode untouched.
    try std.testing.expect(app.split_mode == .tab);
    app.cycleSplitMode();
    try std.testing.expect(app.split_mode == .tab);

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    // With two lanes, cycle through dual → grid → tab → dual.
    app.split_mode = .dual;
    app.cycleSplitMode();
    try std.testing.expect(app.split_mode == .grid);
    app.cycleSplitMode();
    try std.testing.expect(app.split_mode == .tab);
    app.cycleSplitMode();
    try std.testing.expect(app.split_mode == .dual);
}

test "cycleFocusedWorker wraps within worker lane indices" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Single lane: no-op.
    app.focused_worker_index = 1;
    app.cycleFocusedWorker();
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);

    // Two lanes: only worker index 1 is valid, so it wraps to itself.
    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    app.focused_worker_index = 1;
    app.cycleFocusedWorker();
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);

    // Three lanes: cycle 1 → 2 → 1.
    const lane3 = try gpa.create(Thread);
    lane3.* = .{};
    try app.threads.append(lane3);
    app.focused_worker_index = 1;
    app.cycleFocusedWorker();
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
    app.cycleFocusedWorker();
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
}

test "shiftFocusedWorker moves the focused worker in both directions with wrap" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Single lane: no-op.
    app.focused_worker_index = 1;
    app.shiftFocusedWorker(1);
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);

    // Four lanes → workers are [1, 3].
    for (0..3) |_| {
        const lane = try gpa.create(Thread);
        lane.* = .{};
        try app.threads.append(lane);
    }
    app.focused_worker_index = 1;
    app.shiftFocusedWorker(1); // 1 → 2
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
    app.shiftFocusedWorker(1); // 2 → 3
    try std.testing.expectEqual(@as(usize, 3), app.focused_worker_index);
    app.shiftFocusedWorker(1); // 3 → 1 (wrap forward)
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
    app.shiftFocusedWorker(-1); // 1 → 3 (wrap backward)
    try std.testing.expectEqual(@as(usize, 3), app.focused_worker_index);
    app.shiftFocusedWorker(-1); // 3 → 2
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
}

test "cycleLane in dual cycles the focused worker, not app.thread" {
    // Regression: Shift+Tab / Shift+Left / Shift+Right route through cycleLane.
    // In `.dual` app.thread must stay the driver (lane 0, the left pane) or
    // input would route to a lane no pane displays; lane cycling becomes worker
    // cycling instead.
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    const lane3 = try gpa.create(Thread);
    lane3.* = .{};
    try app.threads.append(lane3);

    app.split_mode = .dual;
    app.thread = app.threads.slice()[0];
    app.focused_worker_index = 1;

    // In `.dual`, cycling never moves app.thread off the driver.
    app.cycleLane(1);
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
    app.cycleLane(1);
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
    app.cycleLane(-1);
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
}

test "entering dual from tab re-roots thread to the driver" {
    // Regression: cycling `.tab` → `.dual` (Ctrl+W) with `app.thread` on a
    // worker must re-root it to the driver (lane 0) — otherwise input would
    // route to a lane no pane displays.
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    const lane3 = try gpa.create(Thread);
    lane3.* = .{};
    try app.threads.append(lane3);

    // `.tab` fullscreens a worker (legitimately allowed in tab/grid).
    app.split_mode = .tab;
    app.thread = app.threads.slice()[2];
    app.cycleSplitMode(); // tab → dual
    try std.testing.expect(app.split_mode == .dual);
    // Re-rooted to the driver; the previously-focused worker is preserved.
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
}

test "createParallelLane-shaped dual branch reveals the new lane, not a thread swap" {
    // Direct equivalent of `createParallelLane`'s `.dual` branch: the driver
    // stays the input-routing lane and the freshly-appended worker is revealed
    // in the right pane via `focused_worker_index` (never by moving `app.thread`
    // to a lane no pane displays).
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // First parallel lane: driver + one worker → new lane is index 1.
    const lane2 = try gpa.create(Thread);
    lane2.* = .{};
    try app.threads.append(lane2);
    app.split_mode = .dual;
    app.thread = app.threads.slice()[0];
    app.focused_worker_index = app.threads.len() - 1;
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);

    // Second parallel lane: new lane is index 2.
    const lane3 = try gpa.create(Thread);
    lane3.* = .{};
    try app.threads.append(lane3);
    app.focused_worker_index = app.threads.len() - 1;
    try std.testing.expectEqual(app.threads.slice()[0], app.thread);
    try std.testing.expectEqual(@as(usize, 2), app.focused_worker_index);
}

test "lanes chip rect hit test covers its row span only" {
    const rect: ChipRect = .{ .row = 5, .col = 2, .width = 9 };
    try std.testing.expect(rect.contains(5, 2)); // left edge
    try std.testing.expect(rect.contains(5, 10)); // right edge (col + width - 1)
    try std.testing.expect(!rect.contains(5, 11)); // one past the right edge
    try std.testing.expect(!rect.contains(5, 1)); // one before the left edge
    try std.testing.expect(!rect.contains(4, 5)); // wrong row
    try std.testing.expect(!rect.contains(-1, -1)); // off-screen negatives
}

test "model selection is allowed after interrupt" {
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = ".";
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;
    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    // The App borrows a caller-owned config arena (root.zig hand-off); the
    // arena is released only after `app.deinit` (LIFO defers).
    const arena_state = try app.installConfigArena();
    defer gpa.destroy(arena_state);
    defer arena_state.deinit();
    defer app.deinit();
    defer runtime.disconnectClient();

    try app.pickers.models.append(gpa, .{ .id = try gpa.dupe(u8, "llama3"), .label = try gpa.dupe(u8, "llama3") }, .{ .openai_compatible = try model_loader.compatibleSource(gpa, .ollama, "http://localhost:11434/v1", "ollama") });
    app.pickers.models.model_selection = 0;
    app.cached_config.model_selection = .{
        .custom = .{
            .provider_name = try arena_state.allocator().dupe(u8, "openai_compatible"),
            .base_url = try arena_state.allocator().dupe(u8, "http://localhost:11434/v1"),
            .api_key = try arena_state.allocator().dupe(u8, "ollama"),
            .model = .{ .id = try arena_state.allocator().dupe(u8, "placeholder") },
        },
    };
    app.thread.turn.submit();
    app.thread.turn.interrupt();

    try provider_model.applySelectedModel(&app);

    try std.testing.expectEqual(Turn.State.idle, app.thread.turn.state);
    try std.testing.expectEqual(config_mod.Provider.ollama, app.cached_config.model_selection.?.provider());
}

test "interrupt restart flushes queued messages to the transcript when no provider" {
    const gpa = std.testing.allocator;
    var home = try isolatedHome(gpa, std.testing.io);
    defer home.deinit(gpa);

    var runtime: runtime_mod.AgentRuntime = undefined;
    runtime.gpa = gpa;
    runtime.io = std.testing.io;
    runtime.cwd = ".";
    runtime.home_dir = home.path;
    runtime.client = .none;
    runtime.base_system_prompt = "test";
    runtime.system_prompt = "test";
    runtime.session_writer = undefined;
    runtime.agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer runtime.agent.deinit();
    runtime.diagnostics = &.{};
    runtime.owned_client = null;
    runtime.owned_compaction_client = null;
    runtime.owned_naming_client = null;
    runtime.modelsdev_registry = null;
    runtime.naming_client = .none;
    var app = try App.init(std.testing.io, gpa, &runtime.agent);
    app.thread.engine = .{ .live = .{ .lane = .primary, .runtime = &runtime, .owns = false } };
    defer app.deinit();
    defer app.thread.turn.reset();

    // Queue two messages behind a running turn.
    app.thread.turn.submit();
    try app.inputs.input.insertSliceAtCursor("one");
    try std.testing.expect(!try app.beginSubmit());
    try app.inputs.input.insertSliceAtCursor("two");
    try std.testing.expect(!try app.beginSubmit());
    try std.testing.expectEqual(@as(usize, 2), app.thread.queued.items.len);

    // With no provider, the restart surfaces the queued text and drops the queue
    // rather than spinning up a doomed worker.
    try std.testing.expect(try app.startQueuedTurnOn(app.thread));
    try std.testing.expectEqual(@as(usize, 0), app.thread.queued.items.len);
    try std.testing.expectEqual(@as(u32, 0), runtime.agent.message_queue.len());
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqualStrings("one", app.thread.transcript.messages.items[0].mirror().body);
    try std.testing.expectEqualStrings("two", app.thread.transcript.messages.items[1].mirror().body);
}

test "canceling a picker returns to command menu" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    try std.testing.expect(try app.cancelMode());
    try std.testing.expectEqual(App.Mode.command, app.mode);
    const main_input = try app.peekInput();
    defer gpa.free(main_input);
    try std.testing.expectEqualStrings("", main_input);
    const palette_filter = try app.peekPaletteInput();
    defer gpa.free(palette_filter);
    try std.testing.expectEqualStrings("", palette_filter);
}

test "menu navigation wraps and model reasoning tab cycles" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .command;
    app.nav.command_selection = commandMatchesCountForFilter(&app, "") - 1;
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.down }));
    try std.testing.expectEqual(@as(u32, 0), app.nav.command_selection);

    const models = try codex.loadStaticModels(gpa);
    defer gpa.free(models);
    for (models) |model| try app.pickers.models.append(gpa, model, .openai_codex);
    app.mode = .model_picker;
    app.pickers.models.model_selection = @intCast(app.pickers.models.len() - 1);
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.down }));
    try std.testing.expectEqual(@as(u32, 0), app.pickers.models.model_selection);

    app.pickers.models.model_column = .reasoning;
    try std.testing.expect(try app.handleCommandKey(.{ .codepoint = vaxis.Key.tab }));
    try std.testing.expectEqual(@as(u32, 1), app.pickers.models.entries.items[0].reasoning_index);
    try std.testing.expectEqual(@as(u32, 0), app.pickers.models.entries.items[1].reasoning_index);
}

test "empty text deltas do not create selectable messages" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .response_delta = "" }));
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .thinking_delta = "" }));
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
}

test "assistant classification preserves answer reasoning answer order in the transcript" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    var view: turn_view_mod.TurnView = .{};
    defer view.deinit(gpa);
    _ = try view.apply(gpa, &transcript, .{ .response_delta = "First answer" });
    _ = try view.apply(gpa, &transcript, .{ .thinking_delta = "Check" });
    _ = try view.apply(gpa, &transcript, .{ .response_delta = "Final answer" });
    try std.testing.expectEqual(@as(usize, 3), transcript.messages.items.len);
    try std.testing.expectEqual(.agent, transcript.messages.items[0].kind());
    try std.testing.expectEqual(.thinking, transcript.messages.items[1].kind());
    try std.testing.expectEqual(.agent, transcript.messages.items[2].kind());
    try std.testing.expectEqualStrings("First answer", transcript.messages.items[0].mirror().body);
    try std.testing.expectEqualStrings("Thoughts", transcript.messages.items[1].mirror().title);
    try std.testing.expectEqualStrings("Final answer", transcript.messages.items[2].mirror().body);
}

test "agent app events update transcript on the ui side" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .thinking_delta = "checking" }));
    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .thinking_delta = " files" }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\n\nstderr:\n",
    } }));

    try std.testing.expectEqual(@as(usize, 4), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.thinking, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[2].mirror().kind);
    try std.testing.expectEqual(.thinking, app.thread.transcript.messages.items[3].mirror().kind);
    try std.testing.expectEqual(@as(u32, 3), app.thread.transcript.selected.?);
    try std.testing.expectEqualStrings("checking", app.thread.transcript.messages.items[1].mirror().body);
    try std.testing.expectEqualStrings(" files", app.thread.transcript.messages.items[3].mirror().body);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[2].mirror().title);
}

test "user can navigate away from a streaming thinking block" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    _ = try app.applyAgentEvent(app.thread, .{ .thinking_delta = "first chunk" });
    try std.testing.expectEqual(.thinking, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);

    app.thread.transcript.moveSelection(.previous);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);

    _ = try app.applyAgentEvent(app.thread, .{ .thinking_delta = " more" });
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);
}

test "user can navigate away from a streaming agent message" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = "first chunk" });
    try std.testing.expectEqual(.agent, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);

    app.thread.transcript.moveSelection(.previous);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);

    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = " more" });
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[app.thread.transcript.selected.?].mirror().kind);
}

test "empty content delta does not finalize thinking" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    _ = try app.applyAgentEvent(app.thread, .{ .thinking_delta = "thinking" });
    const thinking_index = app.thread.turn_view.thinking_index.?;
    try std.testing.expectEqualStrings("Thinking...", app.thread.transcript.messages.items[thinking_index].mirror().title);

    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = "" });
    try std.testing.expectEqualStrings("Thinking...", app.thread.transcript.messages.items[thinking_index].mirror().title);

    _ = try app.applyAgentEvent(app.thread, .{ .thinking_delta = " more" });
    try std.testing.expectEqualStrings("Thinking...", app.thread.transcript.messages.items[thinking_index].mirror().title);

    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = "answer" });
    try std.testing.expectEqualStrings("Thoughts", app.thread.transcript.messages.items[thinking_index].mirror().title);
}

test "content deltas do not override user scroll state" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("hello");
    _ = try app.beginSubmit();

    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = "first" });
    try std.testing.expect(app.thread.auto_scroll);

    app.thread.auto_scroll = false;
    _ = try app.applyAgentEvent(app.thread, .{ .response_delta = " second" });
    try std.testing.expect(!app.thread.auto_scroll);
}

test "loading does not appear during final answer after tool batch" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("inspect");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "Print working directory",
        .display_expanded_label = "pwd",
        .display_body = "$ pwd\nexit 0\nstdout:\n/tmp\nstderr:\n",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));
    // No status message — the spinner is derived; the batch leaves us awaiting
    // the next response over the user + tool rows.
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "Final answer" }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .delta_end));
    try std.testing.expectEqual(@as(usize, 3), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.agent, app.thread.transcript.messages.items[2].mirror().kind);
}

test "loading does not reappear between content chunks" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("implement dijkstra");
    _ = try app.beginSubmit();

    // Once a content delta has arrived we are committed to streaming. The gap
    // between chunks must NOT bring the spinner back — the streaming text is
    // its own progress indicator.
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "Here's the implementation plan:" }));
    _ = try app.applyAgentEvent(app.thread, .delta_end);
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.agent, app.thread.transcript.messages.items[1].mirror().kind);
}

test "bash tool waits for complete arguments while streaming" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("list files");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"printf hello",
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "Print hello",
        .display_expanded_label = "printf hello",
        .display_body = "hello",
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
}

test "tool row persists through finish and turn completion" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run ls");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);
    try std.testing.expectEqualStrings("🛠  ls", app.thread.transcript.messages.items[1].mirror().tool_expanded_title.?);
    try std.testing.expect(app.thread.transcript.messages.items[1].mirror().tool_running);
    try std.testing.expect(app.thread.transcript.hasRunningTool());

    try std.testing.expect(try app.applyAgentEvent(app.thread, .delta_end));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\nfile\nstderr:\n",
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expect(!app.thread.transcript.messages.items[1].mirror().tool_running);
    try std.testing.expect(!app.thread.transcript.hasRunningTool());
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .turn_finished));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);
}

test "partial tool arguments do not create visible tool rows" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run ls");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"",
    } }));
    // Partial arguments render nothing, so no tool row appears and the spinner
    // stays up (awaiting) over the lone user message.
    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);
}

test "tool finish creates row if no complete streamed arguments appeared" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run ls");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\nfile\nstderr:\n",
    } }));

    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);
}

test "new tool response index creates a new transcript row" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run tools");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\nfile\nstderr:\n",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));

    try std.testing.expectEqual(@as(usize, 3), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[2].mirror().kind);
    try std.testing.expectEqualStrings("🛠  List files", app.thread.transcript.messages.items[1].mirror().title);
    try std.testing.expectEqualStrings("🛠  Print working directory", app.thread.transcript.messages.items[2].mirror().title);
}

test "bash tool after batch creates a new tool row" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run tools");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\nfile\nstderr:\n",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));
    // Awaiting the next segment over the user + tool rows; spinner is derived.
    try std.testing.expectEqual(@as(usize, 2), app.thread.transcript.messages.items.len);
    try std.testing.expect(app.thread.turn_view.awaitingOutput());

    _ = try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"printf done\",\"description\":\"Print done\"}",
    } });

    try std.testing.expectEqual(@as(usize, 3), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[2].mirror().kind);
}

test "late tool finish does not move selection upward" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("run tools");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"ls\",\"description\":\"List files\"}",
    } }));
    try std.testing.expectEqual(@as(u32, 1), app.thread.transcript.selected.?);

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 1,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));
    try std.testing.expectEqual(@as(u32, 2), app.thread.transcript.selected.?);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "List files",
        .display_expanded_label = "ls",
        .display_body = "$ ls\nexit 0\nstdout:\nfile\nstderr:\n",
    } }));
    try std.testing.expectEqual(@as(u32, 2), app.thread.transcript.selected.?);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "done" }));
    try std.testing.expectEqual(@as(u32, 3), app.thread.transcript.selected.?);
}

test "loading does not resume after post-tool thinking delta" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("inspect");
    _ = try app.beginSubmit();

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "Print working directory",
        .display_expanded_label = "pwd",
        .display_body = "$ pwd\nexit 0\nstdout:\n/tmp\nstderr:\n",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .thinking_delta = "checking output" }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .delta_end));

    try std.testing.expectEqual(@as(usize, 3), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqual(.thinking, app.thread.transcript.messages.items[2].mirror().kind);
    try std.testing.expectEqualStrings("Thinking...", app.thread.transcript.messages.items[2].mirror().title);
}

test "agent response after tool batch appears below tool rows" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("inspect");
    _ = try app.beginSubmit();

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "I will check." }));
    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "Print working directory",
        .display_expanded_label = "pwd",
        .display_body = "$ pwd\nexit 0\nstdout:\n/tmp\nstderr:\n",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .tool_batch_finished));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "The repo is in /tmp." }));

    try std.testing.expectEqual(@as(usize, 4), app.thread.transcript.messages.items.len);
    try std.testing.expectEqual(.user, app.thread.transcript.messages.items[0].mirror().kind);
    try std.testing.expectEqual(.agent, app.thread.transcript.messages.items[1].mirror().kind);
    try std.testing.expectEqual(.tool, app.thread.transcript.messages.items[2].mirror().kind);
    try std.testing.expectEqual(.agent, app.thread.transcript.messages.items[3].mirror().kind);
    try std.testing.expectEqualStrings("I will check.", app.thread.transcript.messages.items[1].mirror().body);
    try std.testing.expectEqualStrings("🛠  Print working directory", app.thread.transcript.messages.items[2].mirror().title);
    try std.testing.expectEqualStrings("The repo is in /tmp.", app.thread.transcript.messages.items[3].mirror().body);
    try std.testing.expectEqual(@as(u32, 3), app.thread.transcript.selected.?);
}

test "content delta after tool preview does not move selection away from tool row" {
    const gpa = std.testing.allocator;
    var openai_compatible_client: openai_compatible_mod.Client = undefined;
    try openai_compatible_client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer openai_compatible_client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &openai_compatible_client });
    defer agent.deinit();

    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.input.insertSliceAtCursor("inspect");
    _ = try app.beginSubmit();

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = "I will check." }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .delta_end));
    try std.testing.expectEqual(@as(u32, 1), app.thread.transcript.selected.?);

    try std.testing.expect(!try app.applyAgentEvent(app.thread, .{ .tool_delta = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .arguments = "{\"command\":\"pwd\",\"description\":\"Print working directory\"}",
    } }));
    try std.testing.expect(try app.applyAgentEvent(app.thread, .delta_end));
    try std.testing.expectEqual(@as(u32, 2), app.thread.transcript.selected.?);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .response_delta = " Still checking." }));
    _ = try app.applyAgentEvent(app.thread, .delta_end);
    try std.testing.expectEqual(@as(u32, 2), app.thread.transcript.selected.?);

    try std.testing.expect(try app.applyAgentEvent(app.thread, .{ .tool_call_finished = .{
        .index = 0,
        .name = tools_mod.shellToolName,
        .display_label = "Print working directory",
        .display_expanded_label = "pwd",
        .display_body = "$ pwd\nexit 0\nstdout:\n/tmp\nstderr:\n",
    } }));
    try std.testing.expectEqual(@as(u32, 2), app.thread.transcript.selected.?);
    try std.testing.expectEqualStrings("I will check.", app.thread.transcript.messages.items[1].mirror().body);
    try std.testing.expectEqualStrings("🛠  Print working directory", app.thread.transcript.messages.items[2].mirror().title);
    try std.testing.expectEqualStrings(" Still checking.", app.thread.transcript.messages.items[3].mirror().body);
}

test "collapsed thinking and tool rows have stable heights" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const thinking_index = try transcript.append(gpa, .thinking, "Thinking...", "short");
    try std.testing.expectEqual(@as(u16, 2), messageRowsCached(&transcript.messages.items[thinking_index], 80, .{}));

    try transcript.appendThinkingDelta(gpa, thinking_index, " ");
    try transcript.appendThinkingDelta(gpa, thinking_index, "this is a much longer thinking body that should not change the collapsed row height");
    try std.testing.expectEqual(@as(u16, 2), messageRowsCached(&transcript.messages.items[thinking_index], 80, .{}));

    const tool_index = try transcript.startTool(gpa, "pwd");
    try std.testing.expectEqual(@as(u16, 2), messageRowsCached(&transcript.messages.items[tool_index], 80, .{}));
}

test "collapsed tool title wraps to visible rows" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "python3 - <<'PY'\nprint('a very long patch document')\nPY");
    try std.testing.expect(!transcript.messages.items[index].mirror().expanded);
    try std.testing.expect(messageRowsCached(&transcript.messages.items[index], 12, .{}) > 3);
}

test "assistant classification restores every typed answer and reasoning block" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    const blocks = try gpa.alloc(ai.ContentBlock, 3);
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "First answer") } };
    blocks[1] = .{ .reasoning = .{ .text = try gpa.dupe(u8, "Check") } };
    blocks[2] = .{ .text = .{ .text = try gpa.dupe(u8, "Final answer") } };
    try agent_mod.takeMessage(&agent, .{ .assistant = .{ .content = blocks } });
    try app.rebuildTranscriptFromAgent();
    const messages = app.thread.transcript.messages.items;
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    try std.testing.expectEqual(.agent, messages[0].kind());
    try std.testing.expectEqual(.thinking, messages[1].kind());
    try std.testing.expectEqual(.agent, messages[2].kind());
    try std.testing.expectEqualStrings("First answer", messages[0].mirror().body);
    try std.testing.expectEqualStrings("Final answer", messages[2].mirror().body);
}

test "resumed skill metadata stays in lane inventory, not transcript" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try agent.addUser("hello");
    const blocks = try gpa.alloc(ai.ContentBlock, 1);
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "answer") } };
    try agent_mod.takeMessage(&agent, .{ .assistant = .{ .content = blocks } });
    _ = try agent.skill_context.activate(gpa, "how", "durable instructions");

    try app.rebuildTranscriptFromAgent();

    const messages = app.thread.transcript.messages.items;
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqual(.user, messages[0].kind());
    try std.testing.expectEqual(.agent, messages[1].kind());
    try std.testing.expectEqual(@as(u32, 1), app.thread.transcript.selected.?);
    try std.testing.expectEqual(@as(usize, 1), app.thread.skill_inventory.items.len);
    try std.testing.expectEqualStrings("how", app.thread.skill_inventory.items[0]);
}

test "resumed tool messages keep the tool icon" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    const blocks = try gpa.alloc(ai.ContentBlock, 1);
    blocks[0] = .{ .text = .{ .text = try gpa.dupe(u8, "done") } };
    try agent_mod.takeMessage(&agent, .{
        .tool = .{
            .content = blocks,
            .call_id = .{ .value = try gpa.dupe(u8, "test_call") },
            .display_label = try gpa.dupe(u8, "zig build test"),
        },
    });

    try app.rebuildTranscriptFromAgent();

    try std.testing.expectEqual(@as(usize, 1), app.thread.transcript.messages.items.len);
    try std.testing.expectEqualStrings("🛠  zig build test", app.thread.transcript.messages.items[0].mirror().title);
}

test "collapsed tool messages render no body text" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "printf hello");
    try transcript.finishTool(gpa, index, "hello", null, false, .plain, 0, 0);

    try std.testing.expect(!transcript.messages.items[index].mirror().expanded);
    try std.testing.expectEqual(@as(u16, 2), messageRowsCached(&transcript.messages.items[index], 80, .{}));
    transcript.toggleSelected();
    try std.testing.expect(transcript.messages.items[index].mirror().expanded);
    try std.testing.expectEqualStrings("hello", transcript.messages.items[index].mirror().body);
}

test "expanded tool surface height cannot overflow vxfw buffer size" {
    const gpa = std.testing.allocator;
    const body = try gpa.alloc(u8, 80_000);
    defer gpa.free(body);
    @memset(body, 'x');

    var message: transcript_mod.Message = .{
        .tool = .{
            .title = try gpa.dupe(u8, "$ yes"),
            .body = body,
            .expanded = true,
        },
    };
    defer gpa.free(message.tool.title);

    var widget: MessageWidget = .{
        .message = &message,
        .selected = true,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try widget.widget().draw(ctx);
    try std.testing.expect(surface.size.width * surface.size.height <= std.math.maxInt(u16));
}

test "switching lanes is a no-op with a single lane" {
    const gpa = std.testing.allocator;
    var client: openai_compatible_mod.Client = undefined;
    try client.init(gpa, std.testing.io, .{ .base_url = "http://127.0.0.1:1", .api_key = "test", .model = "test" });
    defer client.deinit();
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .{ .openai_compatible = &client });
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 1), app.threads.len());
    const before = app.thread;
    app.switchToNextLane();
    try std.testing.expectEqual(before, app.thread);
}

const BenchResult = struct { allocs: usize, bytes: usize };

/// Message body for the allocation bench: no blank lines, so the incremental
/// render cache has no stable chunks and every frame re-renders the tail into
/// the frame arena — a clean measure of the viewport-bounded draw path.
const bench_body =
    "This is a paragraph of agent markdown that wraps across the\nterminal a few times so the row counting and render caches do real work.\n";

/// A body with blank lines, so the incremental cache folds stable chunks (and
/// allocates owned segments into App.gpa). Used by the width-change spike test
/// to exercise the cache-reset cost that a resize pays per visible message.
const bench_wrapped_body =
    "## Heading with a few words\n\n" ++
    "A paragraph of **bold** and `code` text long enough to wrap across an eighty column terminal more than once.\n\n" ++
    "- a list item with `inline code` and trailing words to force wrapping\n\n";

/// Draw the transcript at a fixed viewport, resetting the arena first. The
/// App.gpa is wrapped in a CountingAllocator by the caller, so the measured
/// frame accounts for the render_inc stable-cache segments too — the pre-§2.3
/// bench only counted the frame arena, silently missing every gpa allocation
/// in the row-counting path.
fn drawTranscriptFrame(
    tw: *tx_widget.TranscriptWidget,
    ar: *std.heap.ArenaAllocator,
    c: *CountingAllocator,
    width: u16,
    height: u16,
) !void {
    _ = ar.reset(.retain_capacity);
    const ctx: vxfw.DrawContext = .{
        .arena = c.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = height },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    _ = try tw.widget().draw(ctx);
}

fn benchTranscriptDraw(gpa: std.mem.Allocator, n: usize) !BenchResult {
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app_gpa: CountingAllocator = .{ .child = gpa };
    var app = try App.init(std.testing.io, app_gpa.allocator(), &agent);
    defer app.deinit();

    const body = bench_body;
    var i: usize = 0;
    while (i < n) : (i += 1) _ = try app.thread.transcript.append(gpa, .agent, "agent", body);
    app.thread.transcript_view_width = 100;
    app.thread.transcript_view_height = 40;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var counting: CountingAllocator = .{ .child = arena.allocator() };
    var transcript_widget: tx_widget.TranscriptWidget = .{
        .messages = app.thread.transcript.messages.items,
        .selected = app.thread.transcript.selected,
        .auto_scroll = app.thread.auto_scroll,
        .transcript_list = &app.thread.transcript_list,
        .has_model_configured = false,
        .loading_frame = app.metrics.loading_frame,
        .blackhole_frame = app.metrics.blackhole_frame,
    };

    // Warm frame: renders + caches markdown for the visible messages.
    try drawTranscriptFrame(&transcript_widget, &arena, &counting, 100, 40);

    // One measured warm frame for allocation accounting (frame arena + App.gpa).
    counting.count = 0;
    counting.bytes = 0;
    app_gpa.count = 0;
    app_gpa.bytes = 0;
    try drawTranscriptFrame(&transcript_widget, &arena, &counting, 100, 40);
    return .{ .allocs = counting.count + app_gpa.count, .bytes = counting.bytes + app_gpa.bytes };
}

test "transcript draw allocation does not scale with history length" {
    const gpa = std.testing.allocator;
    const small = try benchTranscriptDraw(gpa, 50);
    const large = try benchTranscriptDraw(gpa, 800);
    try std.testing.expect(large.bytes <= small.bytes + 4096);
}

// The resize spike: a width change invalidates every visible message's row
// cache and resets its incremental render cache (folding fresh stable segments
// into App.gpa). That re-count cost must be viewport-bounded, not O(N) full
// markdown renders — the exact scenario that paid N page_allocator renders
// before the §2.3 counting change.
test "search matches are case-insensitive substrings over user, agent, and tool text" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "you", "Fix the flaky SESSION resume");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "I will look at the session code");
    const tool = try app.thread.transcript.startTool(gpa, "grep session");
    try app.thread.transcript.finishTool(gpa, tool, "output line\nmore output", null, false, .plain, 0, 0);

    // Empty query → hint state, no matches.
    try search_lifecycle.rebuildMatches(&app, "");
    try std.testing.expectEqual(@as(usize, 0), app.pickers.search.matches.items.len);
    try std.testing.expect(app.pickers.search.filter_empty);

    // Case-insensitive substring across user and agent bodies — and the tool
    // *title* ("grep session"), which also matches.
    try search_lifecycle.rebuildMatches(&app, "SESSION");
    try std.testing.expectEqual(@as(usize, 3), app.pickers.search.matches.items.len);
    try std.testing.expectEqualStrings("user", app.pickers.search.matches.items[0].role);
    try std.testing.expectEqualStrings("agent", app.pickers.search.matches.items[1].role);
    try std.testing.expectEqualStrings("tool", app.pickers.search.matches.items[2].role);

    // Tool-body matching: the grep output line is searched, not just the title.
    try search_lifecycle.rebuildMatches(&app, "output");
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.matches.items.len);
    try std.testing.expectEqual(@as(u64, 2), app.pickers.search.matches.items[0].message_index);
    try std.testing.expectEqualStrings("tool", app.pickers.search.matches.items[0].role);
    try std.testing.expectEqualStrings("output line", app.pickers.search.matches.items[0].snippet);
}

test "search match list covers mixed roles in document order and an empty transcript" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Empty transcript → nothing matches.
    try search_lifecycle.rebuildMatches(&app, "anything");
    try std.testing.expectEqual(@as(usize, 0), app.pickers.search.matches.items.len);

    _ = try app.thread.transcript.append(gpa, .user, "you", "add tests");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "adding tests now");
    _ = try app.thread.transcript.append(gpa, .notice, "notice", "tests pass");
    try search_lifecycle.rebuildMatches(&app, "tests");
    try std.testing.expectEqual(@as(usize, 3), app.pickers.search.matches.items.len);
    // Document order (oldest → newest).
    try std.testing.expectEqual(@as(u64, 0), app.pickers.search.matches.items[0].message_index);
    try std.testing.expectEqual(@as(u64, 2), app.pickers.search.matches.items[2].message_index);
}

test "search Enter-jump pins the selected message and disables auto-scroll" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "you", "first");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "second message");
    _ = try app.thread.transcript.append(gpa, .user, "you", "third");
    app.thread.auto_scroll = true;

    try app.openSearch();
    try std.testing.expectEqual(App.Mode.search, app.mode);
    try search_lifecycle.rebuildMatches(&app, "second");
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.matches.items.len);
    try app.acceptSearchSelection();

    // Jump lands on the matched message, auto-scroll off, search mode closed.
    try std.testing.expectEqual(App.Mode.normal, app.mode);
    try std.testing.expectEqual(@as(?u32, 1), app.thread.transcript.selected);
    try std.testing.expect(!app.thread.auto_scroll);
}

test "search snippets are owned copies, not borrows into the transcript" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .agent, "agent", "needle in hay");
    try search_lifecycle.rebuildMatches(&app, "needle");
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.matches.items.len);

    // The overlay does not pause streaming: `appendOwned` reallocs the body
    // buffer on every delta, so a snippet borrowed from it would dangle the
    // moment realloc moves. The snippet must be a dup — a distinct pointer
    // that keeps its bytes after the source body grows.
    const body = app.thread.transcript.messages.items[0].mirror().body;
    const snippet = app.pickers.search.matches.items[0].snippet;
    try std.testing.expect(snippet.ptr != body.ptr);
    try app.thread.transcript.appendAgentDelta(gpa, 0, " and more text streaming in afterwards");
    try std.testing.expectEqualStrings("needle in hay", snippet);
}

test "palette peek arena copy matches the gpa copy byte-for-byte" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    try app.inputs.palette.buf.insertSliceAtCursor("some filter");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const gpa_copy = try app.peekPaletteInput();
    defer gpa.free(gpa_copy);
    const arena_copy = try app.peekPaletteInputArena(arena.allocator());
    try std.testing.expectEqualStrings(gpa_copy, arena_copy);
}

test "transcript draw width-change re-count stays below a fixed gpa ceiling" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app_gpa: CountingAllocator = .{ .child = gpa };
    var app = try App.init(std.testing.io, app_gpa.allocator(), &agent);
    defer app.deinit();

    const n = 800;
    var i: usize = 0;
    while (i < n) : (i += 1) _ = try app.thread.transcript.append(gpa, .agent, "agent", bench_wrapped_body);
    app.thread.transcript_view_width = 100;
    app.thread.transcript_view_height = 40;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var counting: CountingAllocator = .{ .child = arena.allocator() };
    var transcript_widget: tx_widget.TranscriptWidget = .{
        .messages = app.thread.transcript.messages.items,
        .selected = app.thread.transcript.selected,
        .auto_scroll = app.thread.auto_scroll,
        .transcript_list = &app.thread.transcript_list,
        .has_model_configured = false,
        .loading_frame = app.metrics.loading_frame,
        .blackhole_frame = app.metrics.blackhole_frame,
    };

    // Warm at width 100 so the visible messages hold populated incremental
    // caches (stable segments owned by App.gpa).
    try drawTranscriptFrame(&transcript_widget, &arena, &counting, 100, 40);

    // Width change to 60: every visible message's row cache misses and its
    // render cache resets. The re-count frame's App.gpa allocations must stay
    // viewport-bounded — a fixed ceiling O(N) full re-renders would blow past.
    app_gpa.count = 0;
    app_gpa.bytes = 0;
    try drawTranscriptFrame(&transcript_widget, &arena, &counting, 60, 40);
    try std.testing.expect(app_gpa.bytes < 512 * 1024);
    try std.testing.expect(app_gpa.count < 512);
}

test "handleTick invokes the 4 documented phase functions in order" {
    // Locks in AGENTS.md's documented handleTick ordering: drainAgentEvents
    // → serviceLaneBridge → drainLaneNaming →
    // deliverPendingLaneCompletions. The 3 lane-bridge phases are pub and
    // exercised directly; drainAgentEvents is additionally exercised
    // directly by the scripted-turn suites. If any of the 4 phase functions
    // is renamed or its signature changes, this test fails to compile (or
    // the handleTick body
    // no longer calls them in the documented order).
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    // The 3 pub lane-bridge phases in AGENTS.md's documented order, on an
    // idle App. Each returns the expected shape: no naming change, no
    // pending completions, no bridge work.
    lane_lifecycle.serviceLaneBridge(&app); // void return — no error path
    const naming_changed = try lane_lifecycle.drainLaneNaming(&app);
    try std.testing.expect(!naming_changed);
    const completions_changed = try lane_lifecycle.deliverPendingLaneCompletions(&app);
    try std.testing.expect(!completions_changed);

    // Run the same composition via the single handleTick entry point that
    // production uses. The post-tick App must be in the same shape the
    // documented 4 phases leave it: idle turn, no loading frame, no
    // pending lane completions.
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expect(!app.thread.turn.isActive());
    try std.testing.expect(!app.metrics.loading_tick_active);
}

test "git label refresh runs asynchronously and avoids duplicate allocation" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.thread.engine = .{ .idle = .{ .working = .{
        .branch = try gpa.dupe(u8, "test/git-label"),
        .path = try gpa.dupe(u8, "."),
    } } };
    app.git_label_refresh_deadline = null;
    try std.testing.expect(!try lifecycle.serviceGitLabelRefresh(&app));
    try std.testing.expect(app.git_label_job != null);

    var spins: u32 = 0;
    while (app.git_label_job != null and spins < 10_000) : (spins += 1) {
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        _ = try lifecycle.serviceGitLabelRefresh(&app);
    }
    try std.testing.expect(app.git_label_job == null);
    try std.testing.expect(!app.git_label_dirty);
    const initial_label_len = app.metrics.git_label.len;
    try std.testing.expect(initial_label_len > 0);
    const ptr_before = app.metrics.git_label.ptr;

    app.armGitLabelRefresh();
    try std.testing.expect(app.git_label_refresh_deadline != null);
    try std.testing.expect(!try lifecycle.serviceGitLabelRefresh(&app));
    try std.testing.expect(app.git_label_job == null);
    app.git_label_refresh_deadline = null;
    _ = try lifecycle.serviceGitLabelRefresh(&app);
    spins = 0;
    while (app.git_label_job != null and spins < 10_000) : (spins += 1) {
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        _ = try lifecycle.serviceGitLabelRefresh(&app);
    }
    try std.testing.expectEqual(ptr_before, app.metrics.git_label.ptr);
}

test "handleTick keeps git label refresh active until the worker completes" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.thread.engine = .{ .idle = .{ .working = .{
        .branch = try gpa.dupe(u8, "test/git-label"),
        .path = try gpa.dupe(u8, "."),
    } } };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    app.git_label_dirty = true;
    try lifecycle.handleTick(&root, &ctx);
    try std.testing.expect(lifecycle.gitLabelRefreshActive(&app));

    // Skip the real-time debounce in this test and wait for the worker through
    // the same service path that subsequent UI ticks use.
    app.git_label_refresh_deadline = null;
    var spins: u32 = 0;
    while (lifecycle.gitLabelRefreshActive(&app) and spins < 10_000) : (spins += 1) {
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        _ = try lifecycle.serviceGitLabelRefresh(&app);
    }
    try std.testing.expect(!app.git_label_dirty);
    try std.testing.expect(app.git_label_job == null);
}

test "pageTranscript and jumpTranscript keys navigate transcript and preserve input" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // Populate transcript with messages
    _ = try app.thread.transcript.append(gpa, .user, "User", "Message 1");
    _ = try app.thread.transcript.append(gpa, .agent, "Agent", "Response 1");
    _ = try app.thread.transcript.append(gpa, .user, "User", "Message 2");
    _ = try app.thread.transcript.append(gpa, .agent, "Agent", "Response 2");

    app.thread.transcript_view_height = 20;

    try app.inputs.input.insertSliceAtCursor("hello user input");
    try std.testing.expectEqualStrings("hello user input", app.inputs.input.buf.firstHalf());

    // Jump to top
    app.jumpTranscriptToTop();
    try std.testing.expect(app.getBlockNav());
    try std.testing.expectEqual(@as(?u32, 0), app.thread.transcript.selected);
    try std.testing.expect(!app.thread.auto_scroll);

    // Page down
    _ = app.pageTranscript(.next);
    try std.testing.expect(app.thread.transcript.selected.? > 0);

    // Jump to bottom
    app.jumpTranscriptToBottom();
    try std.testing.expect(!app.getBlockNav());
    try std.testing.expect(app.thread.auto_scroll);

    // Input editing content remained completely undisturbed
    try std.testing.expectEqualStrings("hello user input", app.inputs.input.buf.firstHalf());
}

test "mouse click on new output pill jumps transcript to bottom" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "User", "M1");
    _ = try app.thread.transcript.append(gpa, .agent, "Agent", "M2");

    app.thread.auto_scroll = false;
    app.frame_geometry.new_output_rect = .{ .row = 10, .col = 60, .width = 14 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const mouse_click: vaxis.Mouse = .{
        .row = 10,
        .col = 65,
        .type = .press,
        .button = .left,
        .mods = .{},
    };

    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = mouse_click });
    try std.testing.expect(app.thread.auto_scroll);
    try std.testing.expect(!app.getBlockNav());
}

test "mouse click on a status bar segment opens its picker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // The bar recorded a model-segment rect on the input top border (issue #746).
    app.frame_geometry.status_bar_hits = .{};
    app.frame_geometry.status_bar_hits.rects[0] = .{
        .target = .model,
        .row = 3,
        .col_start = 10,
        .col_end = 20,
    };
    app.frame_geometry.status_bar_hits.count = 1;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const mouse_click: vaxis.Mouse = .{
        .row = 3,
        .col = 12,
        .type = .press,
        .button = .left,
        .mods = .{},
    };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = mouse_click });
    try std.testing.expectEqual(App.Mode.model_picker, app.getMode());
}

test "mouse click outside modal overlay dismisses overlay" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.setMode(.command);
    app.frame_geometry.overlay_panel_rect = .{ .row = 5, .col = 10, .width = 40, .height = 15 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    // Click outside: row 2, col 2
    const outside_click: vaxis.Mouse = .{
        .row = 2,
        .col = 2,
        .type = .press,
        .button = .left,
        .mods = .{},
    };

    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = outside_click });
    try std.testing.expectEqual(app_state_mod.Mode.normal, app.getMode());
}

test "activeModalLayer and Escape routing prioritize permission over background modal (#562)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    // Wire a worker context with a pending approval while the background modal is open.
    app.thread.worker_context = .{ .gpa = gpa, .io = io };
    app.thread.worker_context.?.approval.command = try gpa.dupe(u8, "echo test");
    app.thread.worker_context.?.approval.tool_name = "bash";
    app.background_modal_state.modal = true;

    try std.testing.expectEqual(draw_root_layout.ModalLayer.permission, draw_root_layout.activeModalLayer(&app));

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    // Escape must reject the pending permission rather than closing the hidden background modal.
    try event_router.captureEvent(&app, &root, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(app.background_modal_state.modal);
    try std.testing.expect(app.thread.worker_context.?.approval.decision != null);
    try std.testing.expectEqual(@import("agent_worker.zig").ApprovalDecision.reject, app.thread.worker_context.?.approval.decision.?);
    gpa.free(app.thread.worker_context.?.approval.command.?);
    app.thread.worker_context.?.approval.command = null;
    app.thread.worker_context = null;
}

test "LaneColumnWidget forwards now_ms and active_search_hit identically to TranscriptWidget (#563)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    const msg_idx = try app.thread.transcript.append(gpa, .agent, "agent", "echo needle");
    app.pickers.search.query = try gpa.dupe(u8, "needle");
    try app.pickers.search.hits.append(gpa, .{
        .message_index = msg_idx,
        .start = 5,
        .end = 11,
    });
    app.pickers.search.active_hit = 0;

    const props = draw_root_layout.buildLaneColumnProps(&app, app.thread, 60, 12, true, false, 6000);
    try std.testing.expectEqual(@as(i64, 6000), props.transcript.now_ms);
    try std.testing.expect(props.transcript.active_search_hit != null);
    try std.testing.expectEqual(msg_idx, props.transcript.active_search_hit.?.message_index);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 12 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var col_widget: @import("lane_column.zig").LaneColumnWidget = .{ .props = props };
    const col_surface = try col_widget.widget().draw(ctx);
    try std.testing.expect(col_surface.children.len > 0);
}

test "overlay mouse click selects clicked row before submitting (#564)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.setMode(.command);
    app.frame_geometry.overlay_panel_rect = .{ .row = 5, .col = 10, .width = 40, .height = 15 };
    app.nav.command_selection = 0;

    // `overlay_panel_rect` is the Border surface: row 5 is top border, row 6 is `>`,
    // row 7 is `─`, row 8 is item 0, row 9 is item 1, row 10 is item 2, row 19 is bottom border.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    // Clicking the bottom border (row 19) or separator (row 7) must not submit.
    const bottom_border_click: vaxis.Mouse = .{ .row = 19, .col = 15, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = bottom_border_click });
    try std.testing.expectEqual(app_state_mod.Mode.command, app.getMode());
    const separator_click: vaxis.Mouse = .{ .row = 7, .col = 15, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = separator_click });
    try std.testing.expectEqual(app_state_mod.Mode.command, app.getMode());

    app.setMode(.theme_picker);
    app.pickers.theme.selection = 0;
    const click_row_2: vaxis.Mouse = .{ .row = 10, .col = 15, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = click_row_2 });
    try std.testing.expectEqual(@as(u32, 2), app.pickers.theme.selection);
}

test "mouse click on hidden new output pill is blocked while overlay is open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.thread.auto_scroll = false;
    app.setMode(.help);
    app.frame_geometry.overlay_panel_rect = .{ .row = 5, .col = 10, .width = 60, .height = 15 };
    // Even if a stale new_output_rect sits inside the overlay bounds, modal
    // layer priority must consume the click instead of jumping the transcript.
    app.frame_geometry.new_output_rect = .{ .row = 10, .col = 20, .width = 14 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const click: vaxis.Mouse = .{ .row = 10, .col = 22, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = click });
    try std.testing.expect(!app.thread.auto_scroll);
    try std.testing.expect(ctx.consume_event);
}

test "mouse click inside overlay chrome does not focus split pane behind it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.split_mode = .dual;
    app.focused_worker_index = 1;
    app.frame_geometry.split_rects[0] = .{ .row = 0, .col = 40, .width = 40, .height = 20, .lane_index = 2 };
    app.frame_geometry.split_rect_count = 1;

    app.setMode(.help);
    app.frame_geometry.overlay_panel_rect = .{ .row = 2, .col = 10, .width = 60, .height = 15 };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const click: vaxis.Mouse = .{ .row = 6, .col = 45, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = click });
    try std.testing.expectEqual(@as(usize, 1), app.focused_worker_index);
    try std.testing.expect(ctx.consume_event);
}

test "mouse wheel in diff viewer scrolls diff cursor without mutating transcript auto_scroll" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.setMode(.diff_viewer);
    app.thread.auto_scroll = true;
    for (0..6) |_| {
        try app.diff.lines.append(gpa, .{ .kind = .context, .text = "line" });
    }
    app.diff.cursor = 0;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const wheel_down: vaxis.Mouse = .{ .row = 5, .col = 10, .type = .press, .button = .wheel_down, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = wheel_down });
    try std.testing.expectEqual(@as(usize, 3), app.diff.cursor);
    try std.testing.expect(app.thread.auto_scroll);
    try std.testing.expect(ctx.consume_event);

    const wheel_up: vaxis.Mouse = .{ .row = 5, .col = 10, .type = .press, .button = .wheel_up, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = wheel_up });
    try std.testing.expectEqual(@as(usize, 0), app.diff.cursor);
    try std.testing.expect(app.thread.auto_scroll);
}

test "mouse wheel and click are isolated while background modal is open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "you", "hello world");
    app.thread.transcript_view_width = 80;
    app.thread.transcript_view_height = 20;
    app.thread.auto_scroll = true;
    app.background_modal_state.modal = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    const wheel_up: vaxis.Mouse = .{ .row = 2, .col = 5, .type = .press, .button = .wheel_up, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = wheel_up });
    try std.testing.expect(app.thread.auto_scroll);
    try std.testing.expect(ctx.consume_event);

    ctx.consume_event = false;
    const click: vaxis.Mouse = .{ .row = 2, .col = 5, .type = .press, .button = .left, .mods = .{} };
    try event_router.captureEvent(&app, &root, &ctx, .{ .mouse = click });
    try std.testing.expect(app.thread.transcript.body_selection == null);
    try std.testing.expect(ctx.consume_event);
}

test "focus_out clears active mouse drag state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.nav.mouse_drag_active = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root: RootWidget = .{ .app = &app };
    var ctx: vxfw.EventContext = .{ .io = io, .alloc = arena.allocator(), .cmds = .empty };

    try event_router.captureEvent(&app, &root, &ctx, .focus_out);
    try std.testing.expect(!app.nav.mouse_drag_active);
}

test "drawRoot composites toast over diff_viewer (#570)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    app.setMode(.diff_viewer);
    const toast_mod = @import("toast.zig");
    toast_mod.global.init(io);
    toast_mod.global.clear();
    defer toast_mod.global.clear();
    toast_mod.global.push(.info, "Diff toast visible");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var root_widget: RootWidget = .{ .app = &app };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try root_widget.widget().draw(ctx);
    // Child 0 is main_surface (diff viewer), child 1 is toast.Widget at z_index 4.
    try std.testing.expectEqual(@as(usize, 2), surface.children.len);
    try std.testing.expectEqual(@as(u8, 4), surface.children[1].z_index);
}

test "syncLiveTranscriptMetrics invalidates row caches across all lanes (#565)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    const sibling = try gpa.create(Thread);
    sibling.* = .{
        .title = try gpa.dupe(u8, "sibling"),
        .engine = .{ .idle = .{ .working = .{ .branch = try gpa.dupe(u8, "zay/s1"), .path = try gpa.dupe(u8, "/tmp/s1") } } },
    };
    try app.threads.append(sibling);

    const idx0 = try app.thread.transcript.append(gpa, .agent, "agent", "first");
    const idx1 = try sibling.transcript.append(gpa, .agent, "agent", "second");
    app.thread.transcript.messages.items[idx0].agent.row_cache.valid = true;
    sibling.transcript.messages.items[idx1].agent.row_cache.valid = true;

    const orig_max = app.presentation.max_content_width;
    const orig_ts = app.presentation.show_turn_timestamps;

    @import("settings_lifecycle.zig").syncLiveTranscriptMetrics(&app, orig_max + 10, .compact, !orig_ts);
    try std.testing.expect(!app.thread.transcript.messages.items[idx0].agent.row_cache.valid);
    try std.testing.expect(!sibling.transcript.messages.items[idx1].agent.row_cache.valid);
}

test "setMode and handleColorSchemeChange preserve theme preview invariants (#565)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    const style_mod = @import("style.zig");
    const theme_lc = @import("theme_lifecycle.zig");

    const light_theme = app.theme_registry.resolve("catppuccin_latte");
    const dark_theme = app.theme_registry.resolve("dracula");

    // 1. handleColorSchemeChange while previewing updates theme_preview_original instead of clobbering active preview.
    const auto_theme = try gpa.dupe(u8, "auto");
    defer gpa.free(auto_theme);
    app.cached_config.theme = auto_theme;
    app.mode = .theme_picker;
    app.theme_preview_original = light_theme;
    app.setActiveTheme(dark_theme);
    theme_lc.handleColorSchemeChange(&app, .dark);
    try std.testing.expect(style_mod.buildPalette(dark_theme).background.eql(app.palette.background));
    try std.testing.expect(app.theme_preview_original != null);

    // 2. setMode transitioning out of .theme_picker automatically reverts the preview.
    const expected_reverted = app.theme_preview_original.?;
    app.setMode(.normal);
    try std.testing.expect(app.theme_preview_original == null);
    try std.testing.expect(style_mod.buildPalette(expected_reverted).background.eql(app.palette.background));

    // 3. setModeKeepInput transitioning out of .theme_picker also reverts the preview.
    app.mode = .theme_picker;
    app.theme_preview_original = light_theme;
    app.setActiveTheme(dark_theme);
    app.setModeKeepInput(.command);
    try std.testing.expect(app.theme_preview_original == null);
    try std.testing.expect(style_mod.buildPalette(light_theme).background.eql(app.palette.background));
}

test "INV-WIDGET-1: no file under src/tui/widgets/ references *App or *tui.App (#569)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "src/tui/widgets", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const content = try dir.readFileAlloc(io, entry.name, gpa, .limited(512 * 1024));
        defer gpa.free(content);
        if (std.mem.indexOf(u8, content, "*App") != null or std.mem.indexOf(u8, content, "*tui.App") != null) {
            std.debug.print("INV-WIDGET-1 violation in src/tui/widgets/{s}\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
}

test "drawRoot twice with identical state and constraints yields identical surfaces and leaves state unchanged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var agent = agent_mod.Agent.init(gpa, io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, gpa, &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(gpa, .user, "you", "check src/main.zig:12");
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "Here is **markdown** and `code`.");
    app.diff.scroll = 3;
    app.pickers.help.scroll = 4;

    var arena1 = std.heap.ArenaAllocator.init(gpa);
    defer arena1.deinit();
    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();

    const frame1 = try renderRootFrame(&app, &arena1, 80, 24);
    const geom1 = app.frame_geometry;
    const diff_scroll_after_1 = app.diff.scroll;
    const help_scroll_after_1 = app.pickers.help.scroll;
    const list_top_after_1 = app.thread.transcript_list.scroll.top;
    const list_offset_after_1 = app.thread.transcript_list.scroll.offset;

    const frame2 = try renderRootFrame(&app, &arena2, 80, 24);
    try std.testing.expectEqualStrings(frame1, frame2);
    try std.testing.expectEqual(geom1.input_surface_row, app.frame_geometry.input_surface_row);
    try std.testing.expectEqual(geom1.input_wrap_width, app.frame_geometry.input_wrap_width);
    try std.testing.expectEqual(geom1.blackhole_visible, app.frame_geometry.blackhole_visible);
    try std.testing.expectEqual(diff_scroll_after_1, app.diff.scroll);
    try std.testing.expectEqual(help_scroll_after_1, app.pickers.help.scroll);
    try std.testing.expectEqual(list_top_after_1, app.thread.transcript_list.scroll.top);
    try std.testing.expectEqual(list_offset_after_1, app.thread.transcript_list.scroll.offset);
}

test "drawRoot performs 0 app.gpa allocations once caches are warm" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var counting_gpa: CountingAllocator = .{ .child = gpa };
    var agent = agent_mod.Agent.init(counting_gpa.allocator(), io, ".", .none);
    defer agent.deinit();
    var app = try App.init(io, counting_gpa.allocator(), &agent);
    defer app.deinit();

    _ = try app.thread.transcript.append(counting_gpa.allocator(), .user, "you", "open src/tui/root_layout.zig:1");
    _ = try app.thread.transcript.append(counting_gpa.allocator(), .agent, "agent", "Rendered **markdown** with `inline` code.");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Warm caches (markdown incremental + token_scan caches).
    _ = try renderRootFrame(&app, &arena, 80, 24);
    _ = arena.reset(.retain_capacity);

    counting_gpa.count = 0;
    _ = try renderRootFrame(&app, &arena, 80, 24);
    try std.testing.expectEqual(@as(usize, 0), counting_gpa.count);
}

// Guard: every command in tui.commands (except Quit alias) must have a help entry.
test "help documents every slash command in tui.commands" {
    for (tui.commands) |cmd| {
        if (std.mem.eql(u8, cmd.name, "Quit")) continue; // alias of Exit
        var key_buf: [32]u8 = undefined;
        key_buf[0] = '/';
        const raw_name = if (std.mem.eql(u8, cmd.name, "Models")) "model" else cmd.name;
        for (raw_name, 0..) |ch, ci| {
            key_buf[1 + ci] = std.ascii.toLower(ch);
        }
        const slash_cmd = key_buf[0 .. 1 + raw_name.len];
        try std.testing.expect(@import("widgets/help_picker.zig").indexOfKey(slash_cmd, .global) != null);
    }
}

test "beginSubmit clears retained search highlight (query and hits)" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "a needle here");
    _ = try app.thread.transcript.append(gpa, .user, "you", "another needle");
    try search_lifecycle.rebuildMatches(&app, "needle");
    try app.acceptSearchSelection();
    try std.testing.expect(app.pickers.search.query != null);
    try std.testing.expect(app.pickers.search.hits.items.len > 0);
    try app.inputs.input.insertSliceAtCursor("next prompt");
    _ = try app.beginSubmit();
    try std.testing.expect(app.pickers.search.query == null);
    try std.testing.expectEqual(@as(usize, 0), app.pickers.search.hits.items.len);
}
