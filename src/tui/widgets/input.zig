//! The command input box and its word-wrapping math.
//!
//! Pulled out of `tui.zig` (R6.1 of `_pm/Projects/tui-split`) — the
//! `InputWidget` (bordered input field, queued-message preview, hint line,
//! lanes/background badges, diff counts) and `CommandInputText` (the prompt
//! renderer inside the input border — the single owned draw path for
//! one-row and multi-row text, #512). The pure word-wrap math
//! (`wrappedPosition`, `visualRowStart`, `byteAtVisualColumn`,
//! `wrappedTextRows`, the `WrappedInputDraw`/`WrappedTextPosition`/
//! `VerticalMove` types) lives in `input_wrap.zig` (issue #742 split) and is
//! re-exported below so historical call sites stay stable.
//!
//! Symbols a caller outside this file reaches:
//! - `InputWidget` — instantiated by `drawRoot`.
//! - `VerticalMove`, `wrappedPosition`, `visualRowStart`, `byteAtVisualColumn`,
//!   `wrappedTextRows`, `WrappedTextPosition` — used by
//!   `App.moveInputCursorVertical`.
//! - `writeDiffCounts`, `inputHintText` — used by inline tests in `tui.zig`.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const text_fit = @import("../text_fit.zig");

const input_wrap = @import("input_wrap.zig");
const tui_style = @import("../style.zig");
const status_bar = @import("status_bar.zig");
const symbols = @import("../../symbols.zig");
const app_state = @import("../app_state.zig");
const thread_mod = @import("../thread.zig");
const provider_picker = @import("provider_picker.zig");

pub const VerticalMove = input_wrap.VerticalMove;
pub const WrappedTextPosition = input_wrap.WrappedTextPosition;
pub const WrapCache = input_wrap.WrapCache;
pub const visualRowStart = input_wrap.visualRowStart;
pub const byteAtVisualColumn = input_wrap.byteAtVisualColumn;
pub const firstVisibleLine = input_wrap.firstVisibleLine;
pub const wrappedTextRows = input_wrap.wrappedTextRows;
pub const wrappedTextPositionAt = input_wrap.wrappedTextPositionAt;
pub const wrappedPosition = input_wrap.wrappedPosition;
pub const drawInputWrapped = input_wrap.drawInputWrapped;

const DiffCounts = app_state.DiffCounts;
const StatusBarWidget = status_bar.StatusBarWidget;

/// Everything the hint line selects on, gathered by the frame build. Pure —
/// the returned text depends only on these fields.
pub const HintInputs = struct {
    pending_quit: bool = false,
    mode: app_state.Mode,
    /// The @-mention popup is open: Tab and Enter both accept the selected
    /// completion, so the hint advertises them instead of the prompt tips.
    at_search_active: bool = false,
    session_action: app_state.NavState.SessionAction = .browsing,
    provider_stage: provider_picker.Stage = .list,
    lanes_purpose: app_state.NavState.LanesPurpose = .manage,
};

/// The mode-dependent hint line under the input box. Pure: a function of
/// `HintInputs` only, so the `hintText pins every mode's text` test in this
/// file pins every mode without an App.
pub fn hintText(hint: HintInputs) []const u8 {
    if (hint.pending_quit) return "Press Ctrl+C or Ctrl+D again to exit";
    if (hint.at_search_active) return "[TAB]/[ENTER] Accept" ++ symbols.separator_dot_padded ++ "[ESC] Dismiss";
    return switch (hint.mode) {
        .command => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Execute" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .session_picker => switch (hint.session_action) {
            .browsing => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Resume" ++ symbols.separator_dot_padded ++ "[D] Delete" ++ symbols.separator_dot_padded ++ "[R] Rename" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
            .renaming => "[ENTER] Save" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
            .deleting => "[Y] Delete" ++ symbols.separator_dot_padded ++ "[N/ESC] Cancel",
            .blocked => "[Any key] Dismiss",
            .locating_project => "[ENTER] Bind & Resume" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        },
        .provider_picker => switch (hint.provider_stage) {
            .list => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Select" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
            .form => "[ENTER] Save API Key" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        },
        .model_picker => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "←/→ Effort" ++ symbols.separator_dot_padded ++ "[ENTER] Select" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .theme_picker => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Select" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .link_picker => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER/Y] Copy" ++ symbols.separator_dot_padded ++ "[O] Open" ++ symbols.separator_dot_padded ++ "[ESC] Close",
        .tree_picker => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Jump to branch" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .save_message => "[ENTER] Save" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .lanes => switch (hint.lanes_purpose) {
            .manage => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[M] Merge into current" ++ symbols.separator_dot_padded ++ "[X] Delete" ++ symbols.separator_dot_padded ++ "[ESC] Back",
            .merge_dest => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Merge into" ++ symbols.separator_dot_padded ++ "[ESC] Back",
        },
        .diff_viewer => "[ / ] Hunks" ++ symbols.separator_dot_padded ++ "Ctrl+W Comment" ++ symbols.separator_dot_padded ++ "Ctrl+P Files" ++ symbols.separator_dot_padded ++ "Ctrl+S Send" ++ symbols.separator_dot_padded ++ "[ESC] Close",
        .help => "[ESC] / [ENTER] Close Help",
        .settings => "Tab Section" ++ symbols.separator_dot_padded ++ "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Toggle/Edit" ++ symbols.separator_dot_padded ++ "Ctrl+S Save" ++ symbols.separator_dot_padded ++ "[ESC] Close",
        .mcp => "[Space] Toggle" ++ symbols.separator_dot_padded ++ "Ctrl+R Reconnect" ++ symbols.separator_dot_padded ++ "[ESC] Close",
        .plugins => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ESC] Close",
        .search => "↑↓ Navigate" ++ symbols.separator_dot_padded ++ "[ENTER] Jump to message" ++ symbols.separator_dot_padded ++ "[ESC] Cancel",
        .normal => "Type prompt, @file, $skill or / for menu" ++ symbols.separator_dot_padded ++ "Ctrl+K Menu" ++ symbols.separator_dot_padded ++ "Ctrl+O Background" ++ symbols.separator_dot_padded ++ "Shift+Tab Lanes" ++ symbols.separator_dot_padded ++ "Ctrl+F Search",
    };
}

test "hintText pins every mode's text" {
    const dot = symbols.separator_dot_padded;
    // The pending-quit prompt wins over every mode.
    try std.testing.expectEqualStrings("Press Ctrl+C or Ctrl+D again to exit", hintText(.{ .pending_quit = true, .mode = .normal }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Execute" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .command }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Resume" ++ dot ++ "[D] Delete" ++ dot ++ "[R] Rename" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .session_picker, .session_action = .browsing }));
    try std.testing.expectEqualStrings("[ENTER] Save" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .session_picker, .session_action = .renaming }));
    try std.testing.expectEqualStrings("[Y] Delete" ++ dot ++ "[N/ESC] Cancel", hintText(.{ .mode = .session_picker, .session_action = .deleting }));
    try std.testing.expectEqualStrings("[Any key] Dismiss", hintText(.{ .mode = .session_picker, .session_action = .blocked }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Select" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .provider_picker, .provider_stage = .list }));
    try std.testing.expectEqualStrings("[ENTER] Save API Key" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .provider_picker, .provider_stage = .form }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "←/→ Effort" ++ dot ++ "[ENTER] Select" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .model_picker }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Select" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .theme_picker }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER/Y] Copy" ++ dot ++ "[O] Open" ++ dot ++ "[ESC] Close", hintText(.{ .mode = .link_picker }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Jump to branch" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .tree_picker }));
    try std.testing.expectEqualStrings("[ENTER] Save" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .save_message }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[M] Merge into current" ++ dot ++ "[X] Delete" ++ dot ++ "[ESC] Back", hintText(.{ .mode = .lanes, .lanes_purpose = .manage }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Merge into" ++ dot ++ "[ESC] Back", hintText(.{ .mode = .lanes, .lanes_purpose = .merge_dest }));
    try std.testing.expectEqualStrings("[ / ] Hunks" ++ dot ++ "Ctrl+W Comment" ++ dot ++ "Ctrl+P Files" ++ dot ++ "Ctrl+S Send" ++ dot ++ "[ESC] Close", hintText(.{ .mode = .diff_viewer }));
    try std.testing.expectEqualStrings("[ESC] / [ENTER] Close Help", hintText(.{ .mode = .help }));
    try std.testing.expectEqualStrings("Tab Section" ++ dot ++ "↑↓ Navigate" ++ dot ++ "[ENTER] Toggle/Edit" ++ dot ++ "Ctrl+S Save" ++ dot ++ "[ESC] Close", hintText(.{ .mode = .settings }));
    try std.testing.expectEqualStrings("[Space] Toggle" ++ dot ++ "Ctrl+R Reconnect" ++ dot ++ "[ESC] Close", hintText(.{ .mode = .mcp }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ESC] Close", hintText(.{ .mode = .plugins }));
    try std.testing.expectEqualStrings("↑↓ Navigate" ++ dot ++ "[ENTER] Jump to message" ++ dot ++ "[ESC] Cancel", hintText(.{ .mode = .search }));
    try std.testing.expectEqualStrings("Type prompt, @file, $skill or / for menu" ++ dot ++ "Ctrl+K Menu" ++ dot ++ "Ctrl+O Background" ++ dot ++ "Shift+Tab Lanes" ++ dot ++ "Ctrl+F Search", hintText(.{ .mode = .normal }));

    // Context override: while the @-search popup is open, Tab and Enter both
    // accept the selected completion, so the hint advertises them instead of
    // the plain prompt tips.
    try std.testing.expectEqualStrings("[TAB]/[ENTER] Accept" ++ dot ++ "[ESC] Dismiss", hintText(.{ .mode = .normal, .at_search_active = true }));
    // The pending-quit prompt still wins over the popup context.
    try std.testing.expectEqualStrings("Press Ctrl+C or Ctrl+D again to exit", hintText(.{ .pending_quit = true, .mode = .normal, .at_search_active = true }));
}

pub fn writeDiffCounts(surface: *vxfw.Surface, ctx: vxfw.DrawContext, counts: DiffCounts, p: *const tui_style.Palette) void {
    const additions = std.fmt.allocPrint(ctx.arena, "+{d}", .{@min(counts.additions, 99999)}) catch return;
    const deletions = std.fmt.allocPrint(ctx.arena, "-{d}", .{@min(counts.deletions, 99999)}) catch return;
    const total_width = additions.len + 1 + deletions.len;
    const start_col: u16 = if (total_width >= surface.size.width)
        0
    else
        @intCast(surface.size.width - total_width);
    writeAscii(surface, additions, p.tool, start_col);
    writeAscii(surface, deletions, p.tool_failed, start_col + @as(u16, @intCast(additions.len + 1)));
}

fn writeAscii(surface: *vxfw.Surface, text: []const u8, style: vaxis.Style, col_start: u16) void {
    var col = col_start;
    for (text, 0..) |_, index| {
        if (col >= surface.size.width) return;
        surface.writeCell(col, 0, .{
            .char = .{ .grapheme = text[index .. index + 1], .width = 1 },
            .style = style,
        });
        col += 1;
    }
}

/// The dim inline completion preview (#749): the exact remainder Tab would
/// append after the cursor when accepted — never the full candidate. The
/// slice is owned by the frame (the arena-built at-search token, or the
/// static command table for the command menu).
pub const CompletionPreview = struct { suffix: []const u8 };

/// Per-frame view model for `InputWidget` (INV-WIDGET-1): render-ready facts
/// computed by the frame build (`root_layout.buildInputProps`), so the widget
/// is a pure function of its props and never references the App. Strings are
/// arena-owned by the frame; the two pointer fields are write-backs whose
/// targets (App fields) outlive the draw.
pub const InputProps = struct {
    /// The live text field — the prompt's gap buffer. Its widget is the
    /// drawn surface's owner (the focus handoff target); its own draw is
    /// not called anymore (#512).
    input_field: *vxfw.TextField,
    /// Combined buffer halves (arena-owned), plus the cursor's byte offset.
    input_text: []const u8,
    input_cursor: usize,
    /// Queued (steer) messages and the selected index.
    queued: []const thread_mod.Thread.QueuedMessage = &.{},
    queued_selection: usize = 0,
    /// Non-null renders the dim completion remainder right after the cursor
    /// (#749). Draw-only: it is not part of `input_text`, so the wrap, scroll,
    /// and cursor math never see it.
    completion_preview: ?CompletionPreview = null,
    /// Prompt glyph: `>` in normal mode, blank otherwise.
    prompt_text: []const u8 = ">",
    hint_text: []const u8 = "",
    /// Arms the red "press again to exit" hint styling.
    pending_quit: bool = false,
    /// Non-null renders the +/- diff-count overlay.
    diff_counts: ?DiffCounts = null,
    /// Running background-job count (drives the blue badge).
    background_jobs: usize = 0,
    /// Pink lanes chip: fullscreen (`.tab`) with other lanes open.
    show_lanes_chip: bool = false,
    lanes_count: usize = 0,
    /// Active durable skill names shown in the status area, never as chat rows.
    skill_inventory: []const []const u8 = &.{},
    // Render-ready status-line strings (precomputed by the frame build).
    status_text: []const u8 = "no model",
    meter_text: []const u8 = "",
    meter_style: vaxis.Style = .{},
    velocity_text: []const u8 = "",
    /// Structured segments (issue #746): when non-empty the status bar uses
    /// `layoutSegments` with compact fallbacks instead of the legacy
    /// three-piece layout.
    custom_segments: []const status_bar.BarSegment = &.{},
    /// Write-back target for segment click rects; `status_bar_row` is the
    /// absolute screen row of the bar (the input top border).
    status_hits: ?*status_bar.StatusBarHits = null,
    status_bar_row: u16 = 0,
    git_label: []const u8 = "",
    palette: *const tui_style.Palette = &tui_style.default_palette,
};

pub const CommandInputText = struct {
    props: *const InputProps,

    fn widget(self: *CommandInputText) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = drawInputText,
        };
    }

    fn drawInputText(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *CommandInputText = @ptrCast(@alignCast(ptr));
        // One owned draw path for one-row and multi-row prompts alike
        // (#512): the wrapped renderer handles a single row identically, so
        // the two wrap/cursor models can no longer drift. The vendored
        // TextField stays the gap buffer; its draw is no longer called, and
        // its surface identity (the focus handoff target) is kept.
        return self.drawMultiline(ctx);
    }

    fn drawMultiline(self: *CommandInputText, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse 0;
        const height: u16 = @max(ctx.max.height orelse 1, 1);
        var surface = try vxfw.Surface.init(ctx.arena, self.props.input_field.widget(), .{ .width = width, .height = height });
        if (width == 0) return surface;

        const combined = self.props.input_text;
        const cursor_pos = wrappedTextPositionAt(ctx, combined, self.props.input_cursor, width);
        // Reuse the cursor scan for the row count when the cursor is at the end.
        const total_lines = if (self.props.input_cursor == combined.len)
            cursor_pos.row +| 1
        else
            wrappedTextRows(ctx, combined, width);
        const first_visible = firstVisibleLine(cursor_pos.row, total_lines, height);

        drawInputWrapped(&surface, ctx, combined, .{
            .first_visible = first_visible,
            .height = height,
            .width = width,
        });

        // The completion preview paints after the real text so it can never
        // influence the wrap, scroll, or cursor math above (draw-only, #749).
        if (self.props.completion_preview) |preview| {
            const dim_style: vaxis.Style = .{ .fg = self.props.palette.thinking_body.fg, .dim = true };
            drawCompletionPreview(&surface, ctx, preview.suffix, cursor_pos, first_visible, height, dim_style);
        }

        surface.cursor = .{ .row = cursor_pos.row -| first_visible, .col = cursor_pos.col };
        return surface;
    }
};

/// Paint the completion remainder immediately after the cursor on the
/// cursor's row, dimmed, clipped to the row's remaining width. Mirrors
/// `drawRunWrapped`'s cell math so wide graphemes clip the same way the
/// wrapped text does.
fn drawCompletionPreview(
    surface: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    suffix: []const u8,
    cursor: WrappedTextPosition,
    first_visible: u16,
    height: u16,
    style: vaxis.Style,
) void {
    const row = cursor.row -| first_visible;
    if (row >= height) return;
    if (cursor.col >= surface.size.width) return;
    var col = cursor.col;
    var iter = ctx.graphemeIterator(suffix);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(suffix);
        const cell_width: u16 = @intCast(@min(ctx.stringWidth(bytes), std.math.maxInt(u16)));
        if (cell_width == 0) continue;
        if (col +| cell_width > surface.size.width) break;
        surface.writeCell(col, row, .{ .char = .{ .grapheme = bytes, .width = @intCast(cell_width) }, .style = style });
        col += cell_width;
    }
}

pub const InputWidget = struct {
    props: InputProps,
    /// Frame-scoped memo of the wrapped cursor position and row count; keyed on
    /// the buffer identity, width, and cursor so a mutation invalidates it.
    wrap_cache: ?WrapCache = null,

    pub fn widget(self: *InputWidget) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = drawInput,
        };
    }

    /// Return the wrapped cursor position and total row count for `text`, reusing
    /// the previous frame's scan when nothing it depends on changed.
    fn wrapMetrics(self: *InputWidget, text: []const u8, cursor: usize, width: u16) WrapCache {
        if (self.wrap_cache) |cached| {
            if (cached.text.ptr == text.ptr and cached.text.len == text.len and
                cached.width == width and cached.cursor == cursor) return cached;
        }
        const pos = wrappedPosition(text, cursor, width);
        // The row count is cursor-independent; when the cursor already sits at
        // the end (the common typing case) the same scan yields both.
        const rows: u16 = if (cursor == text.len)
            pos.row +| 1
        else
            wrappedPosition(text, text.len, width).row +| 1;
        const result: WrapCache = .{ .text = text, .width = width, .cursor = cursor, .pos = pos, .rows = rows };
        self.wrap_cache = result;
        return result;
    }

    const InputLayout = struct {
        max_width: u16,
        height: u16,
        input_row: u16,
        text_rows: u16,
        border_height: u16,
        base_row: u16,
        queued_visible: bool,
        show_hint: bool,
        show_diff: bool,
        show_badge: bool,
        show_lanes: bool,
        children_count: usize,
    };

    fn computeInputLayout(self: *InputWidget, ctx: vxfw.DrawContext) InputLayout {
        const max_width = ctx.max.width orelse 0;
        const height: u16 = ctx.max.height orelse 4;

        const queued_visible = self.props.queued.len > 0;
        const input_row: u16 = if (queued_visible) 1 else 0;
        const avail: u16 = height -| input_row;
        const input_width = max_width -| 4;
        const text_rows: u16 = @min(self.wrapMetrics(self.props.input_text, self.props.input_cursor, input_width).rows, @max(@as(u16, 1), avail -| 2));
        const border_height: u16 = text_rows + 2;
        const base_row: u16 = input_row + border_height;

        const show_hint = height >= base_row + 1;
        const show_diff = show_hint and self.props.diff_counts != null;
        const show_badge = show_hint and self.props.background_jobs > 0;
        // The pink lanes chip only makes sense while fullscreened (`.tab`,
        // not split) with other lanes hidden behind the active one.
        const show_lanes = show_hint and self.props.show_lanes_chip;

        const children_count: usize = 1 +
            @as(usize, if (show_hint) 1 else 0) +
            @as(usize, if (show_diff) 1 else 0) +
            @as(usize, if (show_badge) 1 else 0) +
            @as(usize, if (show_lanes) 1 else 0) +
            @as(usize, if (queued_visible) 1 else 0);

        return .{
            .max_width = max_width,
            .height = height,
            .input_row = input_row,
            .text_rows = text_rows,
            .border_height = border_height,
            .base_row = base_row,
            .queued_visible = queued_visible,
            .show_hint = show_hint,
            .show_diff = show_diff,
            .show_badge = show_badge,
            .show_lanes = show_lanes,
            .children_count = children_count,
        };
    }

    fn assembleInputChildren(
        self: *InputWidget,
        ctx: vxfw.DrawContext,
        layout: InputLayout,
    ) std.mem.Allocator.Error![]vxfw.SubSurface {
        const children = try ctx.arena.alloc(vxfw.SubSurface, layout.children_count);
        var child_index: usize = 0;

        if (layout.queued_visible) {
            children[child_index] = .{
                .origin = .{ .row = 0, .col = 1 },
                .surface = try self.drawQueuedMessage(ctx, layout.max_width -| 2),
                .z_index = 0,
            };
            child_index += 1;
        }

        children[child_index] = .{
            .origin = .{ .row = layout.input_row, .col = 0 },
            .surface = try self.drawInputBorder(ctx, layout.max_width, layout.border_height, layout.text_rows),
            .z_index = 0,
        };
        child_index += 1;

        // Lay the two bottom-left pills out left-to-right: pink lanes chip first,
        // then the blue background-jobs badge shifted past it when both show.
        // Measure them before placing the hint so the hint shifts right and
        // shrinks to the remaining budget without overlapping either pill or diff counts.
        var left_reserved: u16 = 0;
        if (layout.show_lanes) {
            const lanes_surface = try self.drawLanesBadge(ctx, layout.max_width -| 2);
            const lanes_width = lanes_surface.size.width;
            children[child_index] = .{
                .origin = .{ .row = layout.base_row, .col = 1 },
                .surface = lanes_surface,
                .z_index = 2,
            };
            child_index += 1;
            left_reserved +|= lanes_width + 1;
        }

        if (layout.show_badge) {
            const badge_col: u16 = 1 + left_reserved;
            const badge_surface = try self.drawBackgroundBadge(ctx, layout.max_width -| badge_col -| 1);
            children[child_index] = .{
                .origin = .{ .row = layout.base_row, .col = badge_col },
                .surface = badge_surface,
                .z_index = 2,
            };
            child_index += 1;
            left_reserved +|= badge_surface.size.width + 1;
        }

        var right_reserved: u16 = 0;
        if (layout.show_diff) {
            try self.drawDiffCounts(ctx, children, child_index, layout.base_row, layout.max_width);
            right_reserved = children[child_index].surface.size.width +| 2;
            child_index += 1;
        }

        if (layout.show_hint) {
            const padding_x: u16 = @min(@as(u16, 1), layout.max_width);
            const hint_col: u16 = @max(padding_x, 1 + left_reserved);
            const right_limit: u16 = (layout.max_width -| padding_x) -| right_reserved;
            const hint_width: u16 = right_limit -| hint_col;
            try self.drawInputHint(ctx, children, child_index, layout.base_row, hint_col, hint_width);
            child_index += 1;
        }

        return children;
    }

    fn drawInput(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *InputWidget = @ptrCast(@alignCast(ptr));
        const layout = self.computeInputLayout(ctx);

        if (layout.height < layout.input_row + layout.border_height) {
            return try self.drawInputBorder(ctx, layout.max_width, @min(layout.height, layout.border_height), layout.text_rows);
        }

        const children = try self.assembleInputChildren(ctx, layout);
        return .{
            .size = .{ .width = layout.max_width, .height = layout.height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    fn drawInputBorder(self: *InputWidget, ctx: vxfw.DrawContext, max_width: u16, border_height: u16, text_rows: u16) std.mem.Allocator.Error!vxfw.Surface {
        const p = self.props.palette;
        var prompt: vxfw.Text = .{ .text = self.props.prompt_text, .style = p.user, .softwrap = false, .width_basis = .parent };
        var prompt_box: vxfw.SizedBox = .{ .child = prompt.widget(), .size = .{ .width = 2, .height = 1 } };
        var command_input: CommandInputText = .{ .props = &self.props };
        var input_box: vxfw.SizedBox = .{ .child = command_input.widget(), .size = .{ .width = max_width -| 2, .height = text_rows } };
        var row: vxfw.FlexRow = .{
            .children = &.{
                .{ .widget = prompt_box.widget(), .flex = 0 },
                .{ .widget = input_box.widget(), .flex = 1 },
            },
        };
        var row_box: vxfw.SizedBox = .{ .child = row.widget(), .size = .{ .width = max_width -| 2, .height = text_rows } };
        var border: vxfw.Border = .{
            .child = row_box.widget(),
            .style = p.border,
        };
        var box: vxfw.SizedBox = .{ .child = border.widget(), .size = .{ .width = max_width, .height = border_height } };
        const border_surface = try box.widget().draw(ctx.withConstraints(.{ .width = max_width, .height = border_height }, .{ .width = max_width, .height = border_height }));

        var status_bar_w: StatusBarWidget = .{
            .status_text = self.props.status_text,
            .meter_text = self.props.meter_text,
            .meter_style = self.props.meter_style,
            .velocity_text = self.props.velocity_text,
            .skill_inventory = self.props.skill_inventory,
            .custom_segments = self.props.custom_segments,
            .hit_out = self.props.status_hits,
            .hit_row = self.props.status_bar_row,
            .palette = self.props.palette,
        };
        var status_box: vxfw.SizedBox = .{ .child = status_bar_w.widget(), .size = .{ .width = max_width, .height = 1 } };
        const status_surface = try status_box.widget().draw(ctx.withConstraints(.{ .width = max_width, .height = 1 }, .{ .width = max_width, .height = 1 }));

        const bottom = border_height -| 1;
        const git_label = self.props.git_label;
        var git_surface: ?vxfw.Surface = null;
        var git_origin_col: u16 = 0;
        if (git_label.len > 0) {
            var git_text: vxfw.Text = .{
                .text = git_label,
                .softwrap = false,
                .overflow = .ellipsis,
                .width_basis = .longest_line,
                .style = p.thinking_body,
            };
            const surf = try git_text.widget().draw(ctx.withConstraints(.{ .width = 0, .height = 1 }, .{ .width = max_width -| 2, .height = 1 }));
            if (surf.size.width > 0) {
                git_surface = surf;
                git_origin_col = (max_width -| 2) -| surf.size.width;
            }
        }

        const input_width = max_width -| 4;
        const metrics = self.wrapMetrics(self.props.input_text, self.props.input_cursor, input_width);
        const total_lines = metrics.rows;
        var overflow_surface: ?vxfw.Surface = null;
        if (total_lines > text_rows and max_width >= 8) {
            const cursor_pos = metrics.pos;
            const first_visible = firstVisibleLine(cursor_pos.row, total_lines, text_rows);
            const above = first_visible;
            const below = total_lines -| (first_visible + text_rows);
            const ov_text = if (above > 0 and below > 0)
                try std.fmt.allocPrint(ctx.arena, " ↑{d} ↓{d} ", .{ above, below })
            else if (above > 0)
                try std.fmt.allocPrint(ctx.arena, " ↑{d} ", .{above})
            else
                try std.fmt.allocPrint(ctx.arena, " ↓{d} ", .{below});
            const max_ov_w = if (git_surface != null) git_origin_col -| 2 else max_width -| 4;
            if (max_ov_w > 0) {
                var ov_w: vxfw.Text = .{
                    .text = ov_text,
                    .softwrap = false,
                    .overflow = .ellipsis,
                    .width_basis = .longest_line,
                    .style = .{ .fg = p.thinking_body.fg, .dim = true },
                };
                const surf = try ov_w.widget().draw(ctx.withConstraints(.{ .width = 0, .height = 1 }, .{ .width = max_ov_w, .height = 1 }));
                if (surf.size.width > 0) overflow_surface = surf;
            }
        }

        const child_count: usize = 2 + @as(usize, @intFromBool(git_surface != null)) + @as(usize, @intFromBool(overflow_surface != null));
        const children = try ctx.arena.alloc(vxfw.SubSurface, child_count);
        children[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = border_surface,
            .z_index = 0,
        };
        children[1] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = status_surface,
            .z_index = 1,
        };
        var idx: usize = 2;
        if (git_surface) |surf| {
            children[idx] = .{
                .origin = .{ .row = bottom, .col = git_origin_col },
                .surface = surf,
                .z_index = 1,
            };
            idx += 1;
        }
        if (overflow_surface) |surf| {
            children[idx] = .{
                .origin = .{ .row = bottom, .col = 2 },
                .surface = surf,
                .z_index = 1,
            };
        }

        return vxfw.Surface{
            .size = .{ .width = max_width, .height = border_height },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    fn drawQueuedMessage(self: *InputWidget, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!vxfw.Surface {
        const p = self.props.palette;
        const items = self.props.queued;
        const sel = @min(self.props.queued_selection, items.len - 1);
        const message = items[sel];
        // Position suffix only when there's more than one to navigate.
        const position = if (items.len > 1)
            try std.fmt.allocPrint(ctx.arena, " {d}/{d}", .{ sel + 1, items.len })
        else
            "";
        const text = if (message.steer)
            try std.fmt.allocPrint(ctx.arena, "↩ {s}{s}", .{ message.text, position })
        else
            try std.fmt.allocPrint(ctx.arena, "[...] {s} (CTRL → to steer){s}", .{ message.text, position });
        var queued_text: vxfw.Text = .{ .text = text, .style = .{ .fg = p.thinking_body.fg, .dim = true }, .softwrap = false, .overflow = .ellipsis, .width_basis = .parent };
        return queued_text.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 }));
    }

    fn drawInputHint(self: *InputWidget, ctx: vxfw.DrawContext, children: []vxfw.SubSurface, child_index: usize, row: u16, col: u16, width: u16) std.mem.Allocator.Error!void {
        const p = self.props.palette;
        const is_pending_quit = self.props.pending_quit;
        const style = if (is_pending_quit) p.warning else p.thinking_body;
        const text_to_draw = formatWidthAwareHint(self.props.hint_text, width, ctx.arena);
        var hint_text: vxfw.Text = .{ .text = text_to_draw, .style = style, .text_align = .center, .softwrap = false, .overflow = .ellipsis, .width_basis = .parent };
        children[child_index] = .{
            .origin = .{ .row = row, .col = col },
            .surface = try hint_text.widget().draw(ctx.withConstraints(.{ .width = width, .height = 1 }, .{ .width = width, .height = 1 })),
            .z_index = 0,
        };
    }

    /// Bottom-left pink pill: the count of open lanes, shown while the active
    /// lane is fullscreened (`.tab`). Black-on-pink so it reads as a control
    /// affordance; clicking it (mouse) or pressing Ctrl+W restores the split
    /// view.
    fn drawLanesBadge(self: *InputWidget, ctx: vxfw.DrawContext, max_width: u16) std.mem.Allocator.Error!vxfw.Surface {
        const p = self.props.palette;
        const text = try std.fmt.allocPrint(ctx.arena, " {d} Lanes ", .{self.props.lanes_count});
        var pill_text: vxfw.Text = .{
            .text = text,
            .style = p.lanes_badge,
            .softwrap = false,
            .overflow = .ellipsis,
            .width_basis = .longest_line,
        };
        return pill_text.widget().draw(ctx.withConstraints(.{ .width = 0, .height = 1 }, .{ .width = max_width, .height = 1 }));
    }

    /// Bottom-left status pill: live background-job count + the Ctrl+O hint, in
    /// black-on-blue so it reads as a control affordance.
    fn drawBackgroundBadge(self: *InputWidget, ctx: vxfw.DrawContext, max_width: u16) std.mem.Allocator.Error!vxfw.Surface {
        const p = self.props.palette;
        const count = self.props.background_jobs;
        const text = try std.fmt.allocPrint(ctx.arena, " {d} background job{s} · Ctrl+O ", .{ count, if (count == 1) "" else "s" });
        var pill_text: vxfw.Text = .{
            .text = text,
            .style = p.background_badge,
            .softwrap = false,
            .overflow = .ellipsis,
            .width_basis = .longest_line,
        };
        return pill_text.widget().draw(ctx.withConstraints(.{ .width = 0, .height = 1 }, .{ .width = max_width, .height = 1 }));
    }

    fn drawDiffCounts(self: *InputWidget, ctx: vxfw.DrawContext, children: []vxfw.SubSurface, child_index: usize, row: u16, width: u16) std.mem.Allocator.Error!void {
        const diff_width: u16 = 13;
        const surface_width = @min(diff_width, width);
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = surface_width, .height = 1 });
        if (surface_width > 0) writeDiffCounts(&surface, ctx, self.props.diff_counts.?, self.props.palette);
        children[child_index] = .{
            .origin = .{ .row = row, .col = width -| 2 -| surface_width },
            .surface = surface,
            .z_index = 1,
        };
    }
};

/// Format hint text for available width (in display cells). When the full hint fits, returns it verbatim.
/// When available width is constrained, retains the highest-priority action (such as
/// [ESC] Cancel / [ESC] Close) and adds additional segments from the left as space allows,
/// ensuring that critical cancel/escape affordances are never lost behind an ellipsis.
pub fn formatWidthAwareHint(full_hint: []const u8, available_width: u16, arena: std.mem.Allocator) []const u8 {
    if (full_hint.len == 0 or available_width == 0) return full_hint;
    const sep = symbols.separator_dot_padded;
    const sep_w = input_wrap.gw(sep);
    if (input_wrap.gw(full_hint) <= available_width) return full_hint;

    var seg_iter = std.mem.splitSequence(u8, full_hint, sep);
    var count: usize = 0;
    while (seg_iter.next()) |_| {
        count += 1;
    }
    if (count <= 1) return full_hint;

    var segs: [16][]const u8 = undefined;
    const num_segs = @min(count, 16);
    seg_iter = std.mem.splitSequence(u8, full_hint, sep);
    for (0..num_segs) |i| {
        segs[i] = seg_iter.next().?;
    }

    const esc_seg = segs[num_segs - 1];
    const esc_w = input_wrap.gw(esc_seg);
    if (esc_w >= available_width) return esc_seg;

    var chosen_count: usize = 0;
    var current_w: u16 = esc_w;
    for (0..num_segs - 1) |i| {
        const added_w = input_wrap.gw(segs[i]) +| sep_w;
        if (current_w +| added_w <= available_width) {
            current_w +|= added_w;
            chosen_count += 1;
        } else {
            break;
        }
    }

    if (chosen_count == 0) return esc_seg;

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(arena);
    for (0..chosen_count) |i| {
        result.appendSlice(arena, segs[i]) catch return full_hint;
        result.appendSlice(arena, sep) catch return full_hint;
    }
    result.appendSlice(arena, esc_seg) catch return full_hint;
    return result.toOwnedSlice(arena) catch full_hint;
}

test "formatWidthAwareHint prioritizes escape action when space is constrained" {
    const arena = std.testing.allocator;
    const dot = symbols.separator_dot_padded;
    const full = "↑↓ Navigate" ++ dot ++ "[ENTER] Execute" ++ dot ++ "[ESC] Cancel";

    // Fits completely (display cell width of full is 44 cells, though byte length is 52):
    try std.testing.expectEqualStrings(full, formatWidthAwareHint(full, 44, arena));

    // Constrained width: retains "[ESC] Cancel" and fits leading actions if possible
    const mid = formatWidthAwareHint(full, 30, arena);
    defer arena.free(mid);
    try std.testing.expect(std.mem.endsWith(u8, mid, "[ESC] Cancel"));
    try std.testing.expect(input_wrap.gw(mid) <= 30);

    // Very narrow width: keeps just "[ESC] Cancel"
    const narrow = formatWidthAwareHint(full, 15, arena);
    try std.testing.expectEqualStrings("[ESC] Cancel", narrow);
}

test "InputWidget shifts hint past left pills and reserves right diff counts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    var widget: InputWidget = .{
        .props = .{
            .input_field = &text_field,
            .input_text = "",
            .input_cursor = 0,
            .hint_text = "Type prompt · [ESC] Cancel",
            .diff_counts = .{ .additions = 10, .deletions = 2 },
            .background_jobs = 2,
            .show_lanes_chip = true,
            .lanes_count = 3,
        },
    };

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 80, .height = 4 },
        .max = .{ .width = 80, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try widget.widget().draw(ctx);

    var lanes_end: u16 = 0;
    var badge_end: u16 = 0;
    var hint_start: u16 = 0;
    var hint_end: u16 = 0;
    var diff_start: u16 = 80;
    for (surface.children) |child| {
        if (child.origin.row != 3) continue;
        const col: u16 = @intCast(@max(0, child.origin.col));
        if (child.z_index == 2 and col == 1) {
            lanes_end = col + child.surface.size.width;
        } else if (child.z_index == 2 and col > 1) {
            badge_end = col + child.surface.size.width;
        } else if (child.z_index == 0) {
            hint_start = col;
            hint_end = col + child.surface.size.width;
        } else if (child.z_index == 1) {
            diff_start = col;
        }
    }
    try std.testing.expect(lanes_end > 1);
    try std.testing.expect(badge_end > lanes_end);
    try std.testing.expect(hint_start > badge_end);
    try std.testing.expect(hint_end < diff_start);
}

test "InputWidget draws overflow indicator when multi-line prompt exceeds viewport" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    const text = "line1\nline2\nline3\nline4\nline5";
    var widget: InputWidget = .{
        .props = .{
            .input_field = &text_field,
            .input_text = text,
            .input_cursor = 0,
        },
    };

    // Height 4 gives 2 visible text rows (4 - 2 border rows) for 5 lines of text.
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 40, .height = 4 },
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try widget.widget().draw(ctx);
    // Border surface is the child at origin (0, 0) with z_index 0; overflow indicator is on row 3, col 2.
    var found_overflow = false;
    for (surface.children) |child| {
        if (child.origin.row == 0 and child.origin.col == 0 and child.z_index == 0) {
            for (child.surface.children) |bc| {
                if (bc.origin.row == 3 and bc.origin.col == 2) {
                    found_overflow = true;
                }
            }
        }
    }
    try std.testing.expect(found_overflow);
}

// ── #512: one owned draw path for one-row and multi-row prompts ──────

fn expectGraphemesEqual(want: []const []const u8, surface: vxfw.Surface) !void {
    for (want, 0..) |grapheme, col| {
        const cell = surface.buffer[col];
        try std.testing.expectEqualStrings(grapheme, cell.char.grapheme);
        try std.testing.expectEqual(@as(u8, 1), cell.char.width);
    }
}

test "unified draw path renders a one-row prompt like the TextField did" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    try text_field.insertSliceAtCursor("hello");

    var props: InputProps = .{ .input_field = &text_field, .input_text = "hello", .input_cursor = 5 };
    var command_input: CommandInputText = .{ .props = &props };

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 10, .height = 1 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    // The vendored draw, kept as the reference for the single-row contract
    // it used to own. The unified path must render the same cells and put
    // the cursor in the same column.
    const reference = try text_field.draw(ctx);
    const unified = try command_input.widget().draw(ctx);

    try std.testing.expectEqual(reference.size, unified.size);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 5 }), unified.cursor);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 5 }), reference.cursor);
    for (0..reference.size.width) |col| {
        const index: usize = @intCast(col);
        try std.testing.expectEqualStrings(reference.buffer[index].char.grapheme, unified.buffer[index].char.grapheme);
        try std.testing.expectEqual(reference.buffer[index].char.width, unified.buffer[index].char.width);
        try std.testing.expectEqual(reference.buffer[index].style, unified.buffer[index].style);
    }
    try expectGraphemesEqual(&.{ "h", "e", "l", "l", "o" }, unified);
}

test "unified draw path places a mid-text cursor by grapheme column" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    // "héllo" with the gap parked after 'é' (byte 3, display column 2):
    // insert the whole text — the gap lands at the end — then move it back.
    try text_field.insertSliceAtCursor("héllo");
    text_field.buf.moveGapLeft(3);

    var props: InputProps = .{
        .input_field = &text_field,
        .input_text = "héllo",
        .input_cursor = text_field.buf.firstHalf().len,
    };
    var command_input: CommandInputText = .{ .props = &props };

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 10, .height = 1 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const reference = try text_field.draw(ctx);
    const unified = try command_input.widget().draw(ctx);

    try std.testing.expectEqual(reference.cursor, unified.cursor);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 2 }), unified.cursor);
    try expectGraphemesEqual(&.{ "h", "é", "l", "l", "o" }, unified);
}

test "a one-row prompt that exactly fills its row keeps its text and cursor" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    try text_field.insertSliceAtCursor("0123456789");

    var props: InputProps = .{ .input_field = &text_field, .input_text = "0123456789", .input_cursor = 10 };
    var command_input: CommandInputText = .{ .props = &props };

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 10, .height = 1 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const unified = try command_input.widget().draw(ctx);

    // The vendored draw used to replace the last cell with an ellipsis and
    // park the cursor at column 0 the moment the text reached full width.
    // The owned path shows the text and rides the cursor to its end.
    try expectGraphemesEqual(&.{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }, unified);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 10 }), unified.cursor);
}

test "wrappedTextRows saturates instead of panicking on huge pastes" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // 70k newlines at width 10 exceeds the u16 row clamp (65535); the
    // non-saturating `row + 1` used to panic here.
    const text = try arena.allocator().alloc(u8, 70_000);
    @memset(text, '\n');
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), wrappedTextRows(ctx, text, 10));
}

// ── #749: dim inline completion preview ──────────────────────────────

/// Row-offset variant of `expectGraphemesEqual` over a raw cell slice, so
/// assertions can start at the preview's first column.
fn expectBufferGraphemesEqual(want: []const []const u8, cells: []const vaxis.Cell) !void {
    for (want, 0..) |grapheme, col| {
        try std.testing.expectEqualStrings(grapheme, cells[col].char.grapheme);
        try std.testing.expectEqual(@as(u8, 1), cells[col].char.width);
    }
}

fn previewDrawContext(arena: std.mem.Allocator, width: u16, height: u16) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{ .width = width, .height = height },
        .max = .{ .width = width, .height = height },
        .cell_size = .{ .width = 10, .height = 20 },
    };
}

test "completion preview renders dim after the cursor without shifting it" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    try text_field.insertSliceAtCursor("hello");

    var base_props: InputProps = .{ .input_field = &text_field, .input_text = "hello", .input_cursor = 5 };
    var preview_props: InputProps = .{
        .input_field = &text_field,
        .input_text = "hello",
        .input_cursor = 5,
        .completion_preview = .{ .suffix = "world" },
    };
    var base: CommandInputText = .{ .props = &base_props };
    var with_preview: CommandInputText = .{ .props = &preview_props };

    const ctx = previewDrawContext(arena.allocator(), 12, 1);
    const plain = try base.widget().draw(ctx);
    const previewed = try with_preview.widget().draw(ctx);

    // Draw-only: the preview never shifts the cursor or the drawn text.
    try std.testing.expectEqual(plain.cursor, previewed.cursor);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 5 }), previewed.cursor);
    for (0..5) |col| {
        const index: usize = @intCast(col);
        try std.testing.expectEqualStrings(plain.buffer[index].char.grapheme, previewed.buffer[index].char.grapheme);
        try std.testing.expectEqual(plain.buffer[index].style, previewed.buffer[index].style);
        try std.testing.expect(!previewed.buffer[index].style.dim);
    }

    // The suffix occupies exactly the cells after the cursor, dimmed. `.dim`
    // is an attribute, not a color, so the preview survives NO_COLOR.
    try expectBufferGraphemesEqual(&.{ "w", "o", "r", "l", "d" }, previewed.buffer[5..10]);
    for (5..10) |col| {
        try std.testing.expect(previewed.buffer[col].style.dim);
    }
    // Cells past the suffix stay blank.
    for (10..12) |col| {
        try std.testing.expectEqualStrings(" ", previewed.buffer[col].char.grapheme);
    }
}

test "completion preview clips to the row's remaining width" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    try text_field.insertSliceAtCursor("hi");

    var props: InputProps = .{
        .input_field = &text_field,
        .input_text = "hi",
        .input_cursor = 2,
        // 9 cells after a cursor at col 2 on a 10-wide surface: only the
        // first 8 fit; the tail clips.
        .completion_preview = .{ .suffix = "abcdefghi" },
    };
    var command_input: CommandInputText = .{ .props = &props };

    const ctx = previewDrawContext(arena.allocator(), 10, 1);
    const surface = try command_input.widget().draw(ctx);

    try expectBufferGraphemesEqual(&.{ "a", "b", "c", "d", "e", "f", "g", "h" }, surface.buffer[2..10]);
    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 0, .col = 2 }), surface.cursor);
}

test "completion preview follows the cursor onto its wrapped row" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var text_field: vxfw.TextField = .init(gpa);
    defer text_field.deinit();
    try text_field.insertSliceAtCursor("ab\ncd");

    var props: InputProps = .{
        .input_field = &text_field,
        .input_text = "ab\ncd",
        .input_cursor = 5,
        .completion_preview = .{ .suffix = "EF" },
    };
    var command_input: CommandInputText = .{ .props = &props };

    // Two visible rows: the cursor sits on row 1 (col 2) and the preview
    // renders there, not on row 0.
    const ctx = previewDrawContext(arena.allocator(), 10, 2);
    const surface = try command_input.widget().draw(ctx);

    try std.testing.expectEqual(@as(vxfw.CursorState, .{ .row = 1, .col = 2 }), surface.cursor);
    const row1: usize = 1 * 10;
    try std.testing.expectEqualStrings("E", surface.buffer[row1 + 2].char.grapheme);
    try std.testing.expectEqualStrings("F", surface.buffer[row1 + 3].char.grapheme);
    try std.testing.expect(surface.buffer[row1 + 2].style.dim);
    // Row 0 keeps its own text without preview bleed.
    try std.testing.expectEqualStrings("a", surface.buffer[0].char.grapheme);
    try std.testing.expectEqualStrings("b", surface.buffer[1].char.grapheme);
    try std.testing.expect(!surface.buffer[2].style.dim);
}
