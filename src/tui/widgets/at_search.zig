const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const panel = @import("panel.zig");
const tui_style = @import("../style.zig");
const config_mod = @import("../../config/config.zig");

/// Layout policy for the floating at-search panel: the body shows one row for
/// the empty/status message or up to `max_visible_rows` results, wrapped in a
/// single-cell border on top and bottom (`border_rows`). The host sizes the
/// panel through `panelHeight`.
const max_visible_rows = 8;
const border_rows = 2;

/// Total panel height, including the border, for the given result count and
/// optional notice row.
pub fn panelHeight(result_count: usize, notice_visible: bool) u16 {
    const rows: u16 = if (result_count == 0)
        1
    else
        @intCast(@min(result_count, max_visible_rows));
    return rows + @intFromBool(notice_visible) + border_rows;
}

pub const Content = struct {
    results: []const []const u8,
    selection: u32,
    query: []const u8,
    indexing: bool = false,
    sigil: u8 = '@',
    title: []const u8 = "Files",
    /// Optional inline notice shown below results (e.g. a search error).
    notice: []const u8 = "",
    highlight_enabled: bool = true,
    highlight_style: config_mod.FuzzyHighlightStyle = .accent,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *Content) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn emptyMessage(self: *const Content) []const u8 {
        if (self.indexing) return "Indexing…";
        if (self.query.len == 0) {
            if (self.sigil == '$') return "Type a skill after $";
            return "Type a path after @";
        }
        return "No matches";
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Content = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        var body: Body = .{ .content = self };
        var border: vxfw.Border = .{
            .child = body.widget(),
            .style = p.border,
            .labels = &.{.{ .text = self.title, .alignment = .top_left }},
        };
        return border.widget().draw(ctx);
    }
};

/// Floating `@`-results panel. Presentational only: renders the prepared
/// `Content` built by `overlay_builder.buildAtSearchContent`; the main input keeps focus.
pub const AtSearchWidget = struct {
    content: Content,

    pub fn widget(self: *AtSearchWidget) vxfw.Widget {
        return .{ .userdata = self, .drawFn = drawAtSearch };
    }

    fn drawAtSearch(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *AtSearchWidget = @ptrCast(@alignCast(ptr));
        return self.content.widget().draw(ctx);
    }
};

const Body = struct {
    content: *Content,

    fn widget(self: *Body) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Body = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), .{ .width = width, .height = height }, &.{});
        const content = self.content;
        const p = content.palette;
        panel.fillBackground(&surface, p);

        if (content.results.len == 0) {
            try panel.lineAt(&surface, 0, content.emptyMessage(), ctx, false, 0, p);
            if (content.notice.len > 0 and surface.size.height > 1) {
                try panel.lineAt(&surface, 1, "! ", ctx, false, 0, p);
                try panel.lineAt(&surface, 1, content.notice, ctx, false, 2, p);
            }
            return surface;
        }

        // Scroll the visible window so the selection stays on screen even when
        // there are more results than fit (height < results.len).
        const count: u32 = @intCast(content.results.len);
        // Reserve the notice row so it is never displaced by a full result
        // viewport (#765).
        const notice_rows: u16 = if (content.notice.len > 0) 1 else 0;
        const list_height = surface.size.height -| notice_rows;
        const viewport = panel.ViewportWindow.compute(content.selection, count, list_height);
        var row: u16 = 0;
        while (row < viewport.visible_height and viewport.start_index + row < count) : (row += 1) {
            const index = viewport.start_index + row;
            const selected = index == content.selection;
            try panel.drawFuzzyListRow(&surface, row, ctx, .{
                .prefix = "  ",
                .text = content.results[index],
                .query = content.query,
                .selected = selected,
                .start_col = 0,
                .highlight_enabled = content.highlight_enabled,
                .highlight_style = content.highlight_style,
                .palette = p,
            });
        }
        const result_rows: u16 = @intCast(viewport.end_index - viewport.start_index);
        const notice_row = result_rows;
        if (content.notice.len > 0 and notice_row < surface.size.height) {
            try panel.lineAt(&surface, notice_row, "! ", ctx, false, 0, p);
            try panel.lineAt(&surface, notice_row, content.notice, ctx, false, 2, p);
        }
        return surface;
    }
};

test "at_search draws a selected result without overrunning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const results = [_][]const u8{ "src/agent.zig", "src/ai.zig", "src/tui.zig" };
    var content: Content = .{ .results = &results, .selection = 1, .query = "src" };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 6 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try content.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 40), surface.size.width);
}

test "ViewportWindow.compute keeps the selection within the window" {
    // Full case table lives in panel.zig; this pins the at-search sizing.
    try std.testing.expectEqual(@as(u32, 42), panel.ViewportWindow.compute(49, 50, max_visible_rows).start_index);
}

test "rendersNotice_whenResultsEmptyAndNoticePresent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const results = [_][]const u8{};
    var content: Content = .{ .results = &results, .selection = 0, .query = "foo", .notice = "Search index building" };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const outer_surface = try content.widget().draw(ctx);
    try std.testing.expect(outer_surface.children.len > 0);
    const inner_surface = outer_surface.children[0].surface;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("! Search index building", std.mem.trimEnd(u8, panel.readRow(&inner_surface, 1, &buf), " "));
}

test "panelHeight reserves a row for the notice" {
    try std.testing.expectEqual(@as(u16, 3), panelHeight(0, false));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(0, true));
    try std.testing.expectEqual(@as(u16, 4), panelHeight(2, false));
    try std.testing.expectEqual(@as(u16, 5), panelHeight(2, true));
}

test "rendersNotice_whenResultsPresentAndNoticePresent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const results = [_][]const u8{ "src/agent.zig", "src/ai.zig" };
    var content: Content = .{ .results = &results, .selection = 0, .query = "src", .notice = "Search error: timeout" };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 6 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const outer_surface = try content.widget().draw(ctx);
    try std.testing.expect(outer_surface.children.len > 0);
    const inner_surface = outer_surface.children[0].surface;

    // Row 0 and 1 have results, row 2 has the notice.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("! Search error: timeout", std.mem.trimEnd(u8, panel.readRow(&inner_surface, 2, &buf), " "));
}

test "rendersNotice_whenResultsOverflowTheViewport (#765)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // More results than fit: the reserved notice row must not be displaced by a
    // full result viewport (#765). A 2-row inner height with a notice leaves
    // list_height = 1, so exactly one result shows and the notice takes the
    // last row instead of being pushed off the bottom.
    const results = [_][]const u8{ "src/a", "src/b", "src/c", "src/d", "src/e" };
    var content: Content = .{ .results = &results, .selection = 0, .query = "src", .notice = "Search error: timeout" };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 }, // 2 inner rows after the border
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const outer_surface = try content.widget().draw(ctx);
    try std.testing.expect(outer_surface.children.len > 0);
    const inner_surface = outer_surface.children[0].surface;
    try std.testing.expectEqual(@as(u16, 2), inner_surface.size.height);

    var buf: [64]u8 = undefined;
    // Row 0 holds the single visible result; the last row is the notice, never
    // a second result.
    const row0 = std.mem.trim(u8, panel.readRow(&inner_surface, 0, &buf), " ");
    try std.testing.expect(std.mem.startsWith(u8, row0, "src/a"));
    const row1 = std.mem.trimEnd(u8, panel.readRow(&inner_surface, 1, &buf), " ");
    try std.testing.expectEqualStrings("! Search error: timeout", row1);
}

fn expectNoRgbCells(surface: vxfw.Surface) !void {
    for (surface.buffer) |cell| {
        try std.testing.expect(cell.style.fg != .rgb);
        try std.testing.expect(cell.style.bg != .rgb);
    }
    for (surface.children) |child| {
        try expectNoRgbCells(child.surface);
    }
}

test "at_search renders with monochrome palette without rgb cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mono = tui_style.buildMonochromePalette();
    const results = [_][]const u8{"src/agent.zig"};
    var content: Content = .{
        .results = &results,
        .selection = 0,
        .query = "src",
        .palette = &mono,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 6 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try content.widget().draw(ctx);
    try expectNoRgbCells(surface);
}
