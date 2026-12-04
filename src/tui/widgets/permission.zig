//! The permission overlay widget and its inner command/actions layout.
//!
//! Renders tool execution approval prompts with modern vxfw Border styling
//! and decision buttons (Approve / Reject).

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_style = @import("../style.zig");
const panel = @import("panel.zig");
const app_state = @import("../app_state.zig");
const agent_worker = @import("../agent_worker.zig");

pub const ApprovalSnapshot = agent_worker.ApprovalSnapshot;
pub const ApprovalDecision = agent_worker.ApprovalDecision;
pub const ApprovalChoice = agent_worker.ApprovalChoice;

/// Outer border widget. Shows the current approval snapshot (the
/// command the agent is about to run + Approve/Reject actions).
pub const PermissionWidget = struct {
    snapshot: ?ApprovalSnapshot = null,
    scroll: u32 = 0,
    /// Show the full command instead of the scroll-windowed head (#750).
    expanded: bool = false,
    label: []const u8 = "Tool Approval Request",
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *PermissionWidget) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *PermissionWidget = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const snapshot = self.snapshot orelse {
            return vxfw.Surface.init(ctx.arena, self.widget(), .{
                .width = ctx.max.width orelse 0,
                .height = ctx.max.height orelse 0,
            });
        };

        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = height });
        if (width == 0 or height == 0) return surface;

        const inner = try ctx.arena.create(PermissionInner);
        inner.* = .{
            .snapshot = snapshot,
            .scroll = self.scroll,
            .expanded = self.expanded,
            .palette = p,
        };
        var border: vxfw.Border = .{
            .child = inner.widget(),
            .labels = &.{.{ .text = self.label, .alignment = .top_left }},
            .style = p.border_label,
        };
        return border.widget().draw(ctx);
    }
};

/// Inner command + actions layout for the permission overlay.
const PermissionInner = struct {
    snapshot: ApprovalSnapshot,
    scroll: u32,
    expanded: bool = false,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *PermissionInner) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *PermissionInner = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = height });
        if (width == 0 or height == 0) return surface;
        panel.fillBackground(&surface, p);

        const tool = self.snapshot.tool_name orelse "bash";
        const lane = self.snapshot.lane_id orelse "1";
        const cwd = self.snapshot.cwd orelse "";
        const header = if (cwd.len > 0)
            std.fmt.allocPrint(ctx.arena, "Review {s} (lane {s}) in {s}:", .{ tool, lane, cwd }) catch "Review before running:"
        else
            std.fmt.allocPrint(ctx.arena, "Review {s} (lane {s}):", .{ tool, lane }) catch "Review before running:";
        panel.lineStyledAt(&surface, 0, header, ctx, 1, p.panel_header) catch {};

        // One-line risk summary so the dialog is scannable before the command
        // body (#750). Factual tool classification plus a destructive-pattern
        // flag; no I/O.
        const risk = riskSummary(ctx.arena, tool, self.snapshot.command);
        panel.lineStyledAt(&surface, 1, risk, ctx, 1, p.info) catch {};

        // The command body starts below the summary. Expanded mode ignores the
        // scroll window and shows the full command (clipped to the panel).
        const body_rows = height -| 4;
        const effective_scroll: u32 = if (self.expanded) 0 else self.scroll;
        drawPermissionCommand(&surface, ctx, self.snapshot.command, effective_scroll, body_rows, 2, p);
        if (!self.expanded) {
            drawScrollHint(&surface, ctx, self.snapshot.command, self.scroll, body_rows, height, p);
        } else if (body_rows > 0 and commandLineCount(self.snapshot.command) > @as(usize, body_rows)) {
            drawExpandedHint(&surface, ctx, height, p);
        }
        drawPermissionActions(&surface, ctx, height -| 1, self.snapshot.selected, p);
        return surface;
    }
};

/// Factual one-line risk summary for the approval dialog (#750). Classifies the
/// tool and flags a small set of destructive command patterns. Pure.
fn riskSummary(arena: std.mem.Allocator, tool: []const u8, command: []const u8) []const u8 {
    const base: []const u8 = blk: {
        if (containsAny(tool, &.{ "bash", "shell", "sh" })) break :blk "Shell command — runs in the lane shell";
        if (containsAny(tool, &.{ "edit", "write", "patch", "apply", "create" })) break :blk "File change — modifies files on disk";
        if (containsAny(tool, &.{ "read", "view", "cat", "open" })) break :blk "File read — reads a file";
        if (containsAny(tool, &.{ "fetch", "http", "web", "url" })) break :blk "Network — retrieves remote content";
        break :blk "Tool call — review the input below";
    };
    if (isDestructiveCommand(command)) {
        return std.fmt.allocPrint(arena, "⚠ {s} · destructive pattern", .{base}) catch base;
    }
    return base;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.ascii.indexOfIgnoreCase(haystack, n) != null) return true;
    }
    return false;
}

/// Conservative destructive-command detector for the summary flag. Not a
/// security boundary (the classifier is), just a scannable warning.
fn isDestructiveCommand(command: []const u8) bool {
    const patterns = [_][]const u8{
        "rm -rf",      "rm -fr",   "rm -r ",  "mkfs",     "dd if=",   "dd of=",
        ":(){:|:&};:", "chmod -R", "> /dev/", "of=/dev/", "shutdown", "reboot",
        "halt ",       "wipefs",
    };
    for (patterns) |pat| {
        if (std.ascii.indexOfIgnoreCase(command, pat) != null) return true;
    }
    return false;
}

/// Compute the permission panel height, growing up to `input_row` when
/// `expanded` is true so long commands actually reveal more lines (#750).
/// Shared by `root_layout.drawRoot` and `frame_geometry.computeFrameGeometry`.
pub fn panelHeight(input_row: u16, command: []const u8, expanded: bool) u16 {
    const collapsed: u16 = @min(@as(u16, 12), @max(@as(u16, 5), input_row));
    if (!expanded) return collapsed;
    const lines: u16 = @intCast(@min(commandLineCount(command), @as(usize, std.math.maxInt(u16))));
    // 2 outer border rows + 4 inner chrome rows (header, risk, hint, actions).
    return @max(collapsed, @min(input_row, lines +| 6));
}

fn commandLineCount(command: []const u8) usize {
    return std.mem.count(u8, command, "\n") + 1;
}

fn drawExpandedHint(surface: *vxfw.Surface, ctx: vxfw.DrawContext, height: u16, p: *const tui_style.Palette) void {
    const hint_row = height -| 2;
    if (hint_row == 0 or hint_row >= surface.size.height) return;
    panel.lineStyledAt(surface, hint_row, " [E] collapse ", ctx, 1, p.info) catch {};
}

fn drawPermissionCommand(surface: *vxfw.Surface, ctx: vxfw.DrawContext, command: []const u8, scroll: u32, rows: u16, start_row: u16, p: *const tui_style.Palette) void {
    if (rows == 0) return;
    var line_index: u32 = 0;
    var drawn: u16 = 0;
    var iterator = std.mem.splitScalar(u8, command, '\n');
    while (iterator.next()) |line| {
        if (line_index < scroll) {
            line_index += 1;
            continue;
        }
        if (drawn >= rows) return;
        panel.lineStyledAt(surface, start_row + drawn, line, ctx, 1, p.markdown_code) catch {};
        drawn += 1;
        line_index += 1;
    }
}

fn drawScrollHint(surface: *vxfw.Surface, ctx: vxfw.DrawContext, command: []const u8, scroll: u32, body_rows: u16, height: u16, p: *const tui_style.Palette) void {
    if (body_rows == 0) return;
    const hint_row = height -| 2;
    if (hint_row == 0 or hint_row >= surface.size.height) return;
    const hint = scrollHintText(ctx.arena, command, scroll, body_rows) orelse return;
    panel.lineStyledAt(surface, hint_row, hint, ctx, 1, p.info) catch {};
}

/// Pure: build the scroll-affordance text, or null when the command fits the
/// body. Clamps over-scroll for display so the numbers stay sane.
fn scrollHintText(arena: std.mem.Allocator, command: []const u8, scroll: u32, body_rows: u16) ?[]const u8 {
    const total_lines: u32 = @intCast(std.mem.count(u8, command, "\n") + 1);
    if (total_lines <= body_rows) return null;
    const max_scroll = total_lines -| @as(u32, body_rows);
    const eff = @min(scroll, max_scroll);
    const first = eff + 1;
    const last = eff + @as(u32, body_rows);
    return std.fmt.allocPrint(arena, " {s} lines {d}-{d} of {d} {s} · [E] expand ", .{
        if (eff > 0) "↑" else " ",
        first,
        last,
        total_lines,
        if (last < total_lines) "↓" else " ",
    }) catch null;
}

fn drawPermissionActions(surface: *vxfw.Surface, ctx: vxfw.DrawContext, row: u16, selected: ApprovalChoice, p: *const tui_style.Palette) void {
    if (row >= surface.size.height) return;
    const w = surface.size.width;

    const items = [_]struct {
        choice: ApprovalChoice,
        text: []const u8,
        style: vaxis.Style,
    }{
        .{ .choice = .approve, .text = "Approve [Y]", .style = p.permission_approve },
        .{ .choice = .approve_session, .text = "Session [S]", .style = p.info },
        .{ .choice = .reject, .text = "Reject [N]", .style = p.error_style },
        .{ .choice = .reject_with_reason, .text = "Reason [R]", .style = p.thinking_body },
    };

    var col: u16 = 1;
    for (items) |item| {
        if (col >= w) break;
        const is_sel = selected == item.choice;
        const style: vaxis.Style = if (is_sel) item.style else p.thinking_body;
        const label = actionLabel(ctx, item.text, is_sel);
        const label_width: u16 = @intCast(ctx.stringWidth(label));
        panel.lineStyledAt(surface, row, label, ctx, col, style) catch {};
        col += label_width + 2;
    }
}

fn actionLabel(ctx: vxfw.DrawContext, text: []const u8, selected: bool) []const u8 {
    if (selected) return std.fmt.allocPrint(ctx.arena, "▶ [ {s} ]", .{text}) catch text;
    return std.fmt.allocPrint(ctx.arena, "    {s}  ", .{text}) catch text;
}

test "permission scroll hint reports the visible window of a long command" {
    const gpa = std.testing.allocator;
    const cmd = "a\nb\nc\nd\ne"; // 5 lines
    try std.testing.expect(scrollHintText(gpa, cmd, 0, 5) == null); // fits
    const top = (scrollHintText(gpa, cmd, 0, 2)).?;
    defer gpa.free(top);
    try std.testing.expect(std.mem.indexOf(u8, top, "of 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, top, "↓") != null);
}

test "PermissionWidget renders cleanly with null and non-null snapshot" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    // 1. Null snapshot renders empty surface
    var empty_view: PermissionWidget = .{};
    const empty_surface = try empty_view.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 80), empty_surface.size.width);
    try std.testing.expectEqual(@as(u16, 10), empty_surface.size.height);

    // 2. Active snapshot renders border with command and actions
    var cmd_buf = [_]u8{ 'g', 'i', 't', ' ', 's', 't', 'a', 't', 'u', 's' };
    var active_view: PermissionWidget = .{
        .snapshot = .{
            .command = &cmd_buf,
            .selected = .approve,
        },
        .scroll = 0,
        .label = "Lane 1 requests approval",
    };
    const active_surface = try active_view.widget().draw(ctx);
    try std.testing.expectEqual(@as(u16, 80), active_surface.size.width);
    try std.testing.expectEqual(@as(u16, 10), active_surface.size.height);
}

test "riskSummary classifies the tool and flags destructive commands" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const shell = riskSummary(a, "bash", "git status");
    try std.testing.expect(std.mem.indexOf(u8, shell, "Shell command") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell, "destructive") == null);

    const edit = riskSummary(a, "edit", "modify file");
    try std.testing.expect(std.mem.indexOf(u8, edit, "File change") != null);

    const danger = riskSummary(a, "bash", "rm -rf /scratch");
    try std.testing.expect(std.mem.indexOf(u8, danger, "destructive") != null);

    try std.testing.expect(isDestructiveCommand("dd if=/dev/zero of=/dev/sda"));
    try std.testing.expect(!isDestructiveCommand("git status"));
}

test "commandLineCount counts newlines plus one" {
    try std.testing.expectEqual(@as(usize, 1), commandLineCount("one"));
    try std.testing.expectEqual(@as(usize, 3), commandLineCount("a\nb\nc"));
}

test "panelHeight expands up to input_row for long commands" {
    try std.testing.expectEqual(@as(u16, 12), panelHeight(40, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no", false));
    try std.testing.expectEqual(@as(u16, 21), panelHeight(40, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15", true));
    try std.testing.expectEqual(@as(u16, 16), panelHeight(16, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15", true));
}
