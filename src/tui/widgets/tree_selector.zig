const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const session_mod = @import("../../session.zig");
const panel = @import("panel.zig");
const tui_style = @import("../style.zig");
const tree_art = @import("tree_art.zig");
const tree_state = @import("tree_state.zig");

pub const FilterMode = tree_state.FilterMode;
pub const TreeState = tree_state.TreeState;
pub const VisibleNode = tree_state.VisibleNode;

const assert = std.debug.assert;
const entry_id_len = session_mod.entry_id_len;
const Id = [entry_id_len]u8;

pub const Content = struct {
    state: *TreeState,
    list: *vxfw.ListView,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    /// Hovered visible-row index (issue #739), from the router's hover state.
    hover_row: ?u32 = null,

    pub fn widget(self: *Content) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Content = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), .{ .width = width, .height = height }, &.{});

        if (self.state.isEmpty()) {
            try panel.commandLine(&surface, 0, "No messages yet.", ctx, false, p);
            return surface;
        }

        // Row 0 is a white status header: filter mode on the left, position on
        // the right (justify-between). Row 1 is blank padding; the scrollable
        // list starts at row 2.
        const white = p.panel_header;
        const start_col = panel.panel_margin_x;
        const mode_label = try std.fmt.allocPrint(ctx.arena, "Filter: {s}", .{self.state.filter_mode.label()});
        try panel.lineStyledAt(&surface, 0, mode_label, ctx, start_col, white);
        const position = if (self.state.visible.len == 0) 0 else self.state.selection + 1;
        const count = try std.fmt.allocPrint(ctx.arena, "{d}/{d}", .{ position, self.state.visible.len });
        try panel.right(&surface, 0, count, ctx, false, p);

        const widgets = try self.rowWidgets(ctx);
        self.list.children = .{ .slice = widgets };
        self.list.item_count = @intCast(widgets.len);
        self.list.cursor = self.state.selection;
        self.list.ensureScroll();

        const detail: ?[]const u8 = if (self.state.selection < self.state.visible.len and height > 3) blk: {
            const node = self.state.visible[self.state.selection];
            if (panel.isTruncated(node.text, width -| 8)) break :blk node.text;
            break :blk null;
        } else null;

        const list_row: u16 = 2;
        const list_height = (height -| list_row) -| @as(u16, @intFromBool(detail != null));
        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{
            .origin = .{ .row = list_row, .col = 0 },
            .surface = try self.list.widget().draw(ctx.withConstraints(
                .{ .width = width, .height = list_height },
                .{ .width = width, .height = list_height },
            )),
            .z_index = 0,
        };
        surface.children = children;
        if (detail) |full| {
            panel.drawDetailFooter(&surface, ctx, height -| 1, full, p);
        }
        return surface;
    }

    fn rowWidgets(self: *Content, ctx: vxfw.DrawContext) ![]vxfw.Widget {
        const visible = self.state.visible;
        const widgets = try ctx.arena.alloc(vxfw.Widget, visible.len);
        const rows = try ctx.arena.alloc(Row, visible.len);
        for (visible, 0..) |*node, i| {
            const row_i: u32 = @intCast(i);
            rows[i] = .{
                .node = node,
                .selected = i == self.state.selection,
                .hovered = self.hover_row != null and self.hover_row.? == row_i,
                .palette = self.palette,
            };
            widgets[i] = rows[i].widget();
        }
        return widgets;
    }
};

const Row = struct {
    node: *const VisibleNode,
    selected: bool,
    /// Passive-motion hover (issue #739): underline only, never on the
    /// selected row.
    hovered: bool = false,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    fn widget(self: *Row) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Row = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const width = ctx.max.width orelse 0;
        var surface = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), .{ .width = width, .height = 1 }, &.{});
        if (self.selected) panel.fillRow(&surface, 0, p.selected);

        // Tree rows anchor at the same left column as the "Filter:" header.
        var col = panel.panel_margin_x;
        try panel.lineStyledAt(&surface, 0, self.node.prefix, ctx, col, tui_style.onSelectionBg(p.thinking_body, self.selected, p));
        col += @intCast(ctx.stringWidth(self.node.prefix));

        const text = try self.displayText(ctx);
        var text_style = rowStyle(self.node.kind, self.node.tool_failed, self.selected, p);
        if (self.hovered and !self.selected) text_style.ul_style = .single;
        try panel.lineStyledAt(&surface, 0, text, ctx, col, text_style);
        return surface;
    }

    fn displayText(self: *const Row, ctx: vxfw.DrawContext) ![]const u8 {
        if (self.node.kind != .tool) return self.node.text;
        if (std.mem.startsWith(u8, self.node.text, "🛠  ")) return self.node.text;
        return std.fmt.allocPrint(ctx.arena, "🛠  {s}", .{self.node.text});
    }
};

fn rowStyle(kind: session_mod.EntryKind, tool_failed: bool, selected: bool, p: *const tui_style.Palette) vaxis.Style {
    _ = tool_failed;
    const style = switch (kind) {
        .user => p.user,
        .assistant, .assistant_empty => p.thinking_label,
        .tool => p.thinking_body,
        .checkpoint => p.checkpoint,
        .branch_summary, .session_info, .other => p.thinking_body,
    };
    return tui_style.onSelectionBg(style, selected, p);
}
