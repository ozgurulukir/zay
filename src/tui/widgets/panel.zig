const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const c = @import("c");

const text_fit = @import("../text_fit.zig");
const tui_style = @import("../style.zig");
const config_mod = @import("../../config/config.zig");
const tools_common = @import("../../tools/common.zig");

pub const panel_margin_x: u16 = 1;
pub const panel_margin_right: u16 = 2;
const secondary_column: u16 = 52;

pub const Shell = struct {
    child: vxfw.Widget,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *Shell) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Shell = @ptrCast(@alignCast(ptr));
        var border: vxfw.Border = .{ .child = self.child, .style = self.palette.tool };
        return border.widget().draw(ctx);
    }
};

pub fn listSurface(ctx: vxfw.DrawContext, owner: vxfw.Widget, list: vxfw.Widget) !vxfw.Surface {
    const width = ctx.max.width orelse 0;
    const height = ctx.max.height orelse 0;
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{
        .origin = .{ .row = 0, .col = 0 },
        .surface = try list.draw(ctx.withConstraints(
            .{ .width = width, .height = height },
            .{ .width = width, .height = height },
        )),
        .z_index = 0,
    };
    return vxfw.Surface.initWithChildren(ctx.arena, owner, .{ .width = width, .height = height }, children);
}

pub const ListScrollState = struct {
    scroll_top: u32 = 0,
};

pub const ViewportWindow = struct {
    scroll_top: u32,
    start_index: u32,
    end_index: u32,
    visible_height: u32,

    pub fn compute(selection: u32, total_count: u32, height: u16) ViewportWindow {
        return computeWithScroll(selection, total_count, height, 0);
    }

    /// Pure viewport computation starting from `initial_scroll_top` without
    /// mutating any caller-owned state (safe for `draw` and hit-testing).
    pub fn computeWithScroll(selection: u32, total_count: u32, height: u16, initial_scroll_top: u32) ViewportWindow {
        const visible_height: u32 = height;
        if (visible_height == 0 or total_count == 0) {
            return .{ .scroll_top = 0, .start_index = 0, .end_index = 0, .visible_height = 0 };
        }

        const clamped_sel = @min(selection, total_count - 1);
        const max_scroll = total_count -| visible_height;
        var scroll_top = @min(initial_scroll_top, max_scroll);
        if (clamped_sel < scroll_top) {
            scroll_top = clamped_sel;
        } else if (clamped_sel >= scroll_top + visible_height) {
            scroll_top = clamped_sel - visible_height + 1;
        }

        const end_index = @min(total_count, scroll_top + visible_height);
        return .{
            .scroll_top = scroll_top,
            .start_index = scroll_top,
            .end_index = end_index,
            .visible_height = visible_height,
        };
    }

    pub fn computeStateful(selection: u32, total_count: u32, height: u16, scroll_state: *ListScrollState) ViewportWindow {
        const viewport = computeWithScroll(selection, total_count, height, scroll_state.scroll_top);
        scroll_state.scroll_top = viewport.scroll_top;
        return viewport;
    }

    pub fn screenRow(self: ViewportWindow, index: u32) u16 {
        return @intCast(index - self.scroll_top);
    }
};

pub fn secondaryColumn(width: u16) u16 {
    return @min(secondary_column, width / 2);
}

pub fn drawViewportScrollbar(surface: *vxfw.Surface, viewport: ViewportWindow, total_count: u32, p: *const tui_style.Palette) void {
    if (total_count <= viewport.visible_height or viewport.visible_height == 0) return;
    drawViewportScrollbarAt(surface, 0, @intCast(viewport.visible_height), viewport, total_count, p);
}

pub fn drawViewportScrollbarAt(surface: *vxfw.Surface, start_row: u16, track_height: u16, viewport: ViewportWindow, total_count: u32, p: *const tui_style.Palette) void {
    if (surface.buffer.len == 0 or surface.size.width == 0 or surface.size.height == 0 or track_height == 0) return;
    if (total_count <= viewport.visible_height or viewport.visible_height == 0) return;
    const col = surface.size.width -| 1;
    const max_s = total_count -| viewport.visible_height;
    if (max_s == 0) return;

    const bar_height: usize = @max(1, @as(usize, track_height) * @as(usize, viewport.visible_height) / @as(usize, total_count));
    const max_top = track_height -| @as(u16, @intCast(bar_height));
    const clamped_scroll = @min(viewport.scroll_top, max_s);
    const top: u16 = @intCast(@as(usize, clamped_scroll) * @as(usize, max_top) / @as(usize, max_s));

    var r: u16 = 0;
    while (r < track_height and start_row + r < surface.size.height) : (r += 1) {
        const is_thumb = r >= top and r < top + bar_height;
        const grapheme: []const u8 = if (r == 0) "▲" else if (r == track_height - 1) "▼" else if (is_thumb) "█" else "│";
        const style: vaxis.Style = if (is_thumb) p.border_label else p.border;
        surface.writeCell(col, start_row + r, .{
            .char = .{ .grapheme = grapheme, .width = 1 },
            .style = style,
        });
    }
}

pub fn drawScrollbar(surface: *vxfw.Surface, height: u16, scroll: u16, total: u16, p: *const tui_style.Palette) void {
    drawScrollbarAt(surface, 0, height, scroll, total, p);
}

pub fn drawScrollbarAt(surface: *vxfw.Surface, start_row: u16, height: u16, scroll: u16, total: u16, p: *const tui_style.Palette) void {
    if (surface.buffer.len == 0 or surface.size.width == 0 or surface.size.height == 0 or height == 0) return;
    const col = surface.size.width -| 1;
    const max_s = total -| height;
    if (max_s == 0) return;

    const bar_height: usize = @max(1, @as(usize, height) * @as(usize, height) / @as(usize, total));
    const max_top = height -| @as(u16, @intCast(bar_height));
    const clamped_scroll = @min(scroll, max_s);
    const top: u16 = @intCast(@as(usize, clamped_scroll) * @as(usize, max_top) / @as(usize, max_s));

    var r: u16 = 0;
    while (r < height and start_row + r < surface.size.height) : (r += 1) {
        const is_thumb = r >= top and r < top + bar_height;
        const grapheme: []const u8 = if (r == 0) "▲" else if (r == height - 1) "▼" else if (is_thumb) "█" else "│";
        const style: vaxis.Style = if (is_thumb) p.border_label else p.border;
        surface.writeCell(col, start_row + r, .{
            .char = .{ .grapheme = grapheme, .width = 1 },
            .style = style,
        });
    }
}

pub fn commandLine(surface: *vxfw.Surface, row: u16, text: []const u8, ctx: vxfw.DrawContext, selected: bool, p: *const tui_style.Palette) !void {
    try lineAt(surface, row, text, ctx, selected, panel_margin_x, p);
}

pub fn fillRow(surface: *vxfw.Surface, row: u16, style: vaxis.Style) void {
    if (surface.buffer.len == 0 or row >= surface.size.height) return;
    var col: u16 = 0;
    while (col < surface.size.width) : (col += 1) {
        surface.writeCell(col, row, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

/// Pre-fill an entire modal/floating surface with the active palette's opaque
/// background color so underlying transcript cells never bleed through.
pub fn fillBackground(surface: *vxfw.Surface, p: *const tui_style.Palette) void {
    if (surface.buffer.len == 0) return;
    @memset(surface.buffer, .{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = p.background,
    });
}

/// True when `text` exceeds `max_width` terminal cells and would be ellipsized.
pub fn isTruncated(text: []const u8, max_width: u16) bool {
    return text_fit.measure(text) > max_width;
}

/// Render a one-line detail footer for a truncated highlighted picker row (#506).
pub fn drawDetailFooter(surface: *vxfw.Surface, ctx: vxfw.DrawContext, row: u16, full_value: []const u8, p: *const tui_style.Palette) void {
    if (surface.buffer.len == 0 or row >= surface.size.height or full_value.len == 0) return;
    fillRow(surface, row, p.selected);
    lineStyledAt(surface, row, full_value, ctx, 2, p.selected_item) catch {};
}

pub fn lineAt(surface: *vxfw.Surface, row: u16, text: []const u8, ctx: vxfw.DrawContext, selected: bool, start_col: u16, p: *const tui_style.Palette) !void {
    if (selected) fillRow(surface, row, p.selected);
    const active_style = if (selected) p.selected_item else p.thinking_body;
    try lineStyledAt(surface, row, text, ctx, start_col, active_style);
}

pub fn lineStyledAt(surface: *vxfw.Surface, row: u16, text: []const u8, ctx: vxfw.DrawContext, start_col: u16, active_style: vaxis.Style) !void {
    if (surface.buffer.len == 0 or row >= surface.size.height) return;
    if (start_col >= surface.size.width) return;
    const stable_text = try ctx.arena.dupe(u8, text);
    const avail_width: u16 = surface.size.width -| start_col;
    const fit = try text_fit.truncateEnd(ctx.arena, stable_text, avail_width);
    var col: u16 = start_col;
    var iter = ctx.graphemeIterator(fit.text);
    while (iter.next()) |grapheme| {
        if (col >= surface.size.width) break;
        const bytes = grapheme.bytes(fit.text);
        const width: u8 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (col + width > surface.size.width) break;
        surface.writeCell(col, row, .{
            .char = .{ .grapheme = bytes, .width = width },
            .style = active_style,
        });
        col += width;
    }
}

pub fn right(surface: *vxfw.Surface, row: u16, text: []const u8, ctx: vxfw.DrawContext, selected: bool, p: *const tui_style.Palette) !void {
    const active_style = if (selected) p.selected_item else p.thinking_body;
    try rightStyled(surface, row, text, ctx, active_style);
}

pub fn rightStyled(surface: *vxfw.Surface, row: u16, text: []const u8, ctx: vxfw.DrawContext, active_style: vaxis.Style) !void {
    if (row >= surface.size.height) return;
    const stable_text = try ctx.arena.dupe(u8, text);
    const end_col = surface.size.width -| panel_margin_right;
    if (end_col == 0) return;
    const fit = try text_fit.truncateStart(ctx.arena, stable_text, end_col);
    const display_width = text_fit.measure(fit.text);
    var col: u16 = end_col -| display_width;
    var iter = ctx.graphemeIterator(fit.text);
    while (iter.next()) |grapheme| {
        if (col >= end_col) break;
        const bytes = grapheme.bytes(fit.text);
        const width: u8 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (col + width > end_col) break;
        surface.writeCell(col, row, .{
            .char = .{ .grapheme = bytes, .width = width },
            .style = active_style,
        });
        col += width;
    }
}

/// Draw `text` on `row` so its last cell ends at `end_col` (inclusive), filling
/// leftward. Returns the first column the text occupies — or `end_col + 1` when
/// nothing was drawn — so a caller can place another label further left.
///
/// NOTE: Kept for list-row trailing text / marks (fuzzy list rows, pickers), NOT for widget layout.
pub fn writeBorderTextEndingAt(surface: *vxfw.Surface, ctx: vxfw.DrawContext, row: u16, end_col: u16, text: []const u8, style: vaxis.Style) u16 {
    if (text.len == 0 or row >= surface.size.height or end_col == 0) return end_col + 1;
    const text_w = text_fit.measure(text);
    if (text_w == 0) return end_col + 1;
    if (text_w > end_col + 1) {
        // This helper right-anchors its text at `end_col`; keep the rightmost
        // `end_col` cells of an overlong label and mark the cut with `…` instead
        // of dropping the description entirely (callers rely on the right edge
        // staying put — descriptions hug the right border).
        const tail = text_fit.tailStart(text, end_col);
        surface.writeCell(0, row, .{
            .char = .{ .grapheme = "…", .width = 1 },
            .style = style,
        });
        var col: u16 = 1;
        var iter = ctx.graphemeIterator(text[tail..]);
        while (iter.next()) |grapheme| {
            // The last cell must land on `end_col` (inclusive) — the same right
            // edge the fits-path uses — so truncation never shortens the block.
            if (col > end_col) break;
            const bytes = grapheme.bytes(text[tail..]);
            const width: u16 = @intCast(ctx.stringWidth(bytes));
            if (width == 0) continue;
            if (col + width > end_col + 1) break;
            surface.writeCell(col, row, .{
                .char = .{ .grapheme = bytes, .width = @intCast(width) },
                .style = style,
            });
            col += width;
        }
        return 0;
    }
    const start = end_col + 1 - text_w;
    var col = start;
    var iter = ctx.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const width: u16 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (col + width > end_col + 1) break;
        surface.writeCell(col, row, .{
            .char = .{ .grapheme = bytes, .width = @intCast(width) },
            .style = style,
        });
        col += width;
    }
    return start;
}

/// Score a query against a text using vendored fzy subsequence matching.
/// Returns score or null if there is no match. Query is case-insensitive on ASCII.
pub fn fzyScore(query: []const u8, text: []const u8) ?f64 {
    if (query.len == 0) return 0.0;
    if (query.len > 256 or text.len > 1024) return null;
    if (std.mem.indexOfScalar(u8, query, 0) != null or std.mem.indexOfScalar(u8, text, 0) != null) return null;
    var q_buf: [257:0]u8 = undefined;
    var t_buf: [1025:0]u8 = undefined;
    for (query, 0..) |b, i| {
        q_buf[i] = std.ascii.toLower(b);
    }
    q_buf[query.len] = 0;
    @memcpy(t_buf[0..text.len], text);
    t_buf[text.len] = 0;

    const q_ptr: [*:0]const u8 = @ptrCast(&q_buf);
    const t_ptr: [*:0]const u8 = @ptrCast(&t_buf);
    if (c.has_match(q_ptr, t_ptr) == 0) return null;
    return c.match(q_ptr, t_ptr);
}

/// Compute optimal matching positions in text for query using fzy.
/// Returns score and fills positions with matched byte offsets.
pub fn fzyMatchPositions(query: []const u8, text: []const u8, positions: []usize) ?f64 {
    if (query.len == 0) return 0.0;
    if (query.len > 256 or text.len > 1024) return null;
    if (std.mem.indexOfScalar(u8, query, 0) != null or std.mem.indexOfScalar(u8, text, 0) != null) return null;
    var q_buf: [257:0]u8 = undefined;
    var t_buf: [1025:0]u8 = undefined;
    for (query, 0..) |b, i| {
        q_buf[i] = std.ascii.toLower(b);
    }
    q_buf[query.len] = 0;
    @memcpy(t_buf[0..text.len], text);
    t_buf[text.len] = 0;

    const q_ptr: [*:0]const u8 = @ptrCast(&q_buf);
    const t_ptr: [*:0]const u8 = @ptrCast(&t_buf);
    if (c.has_match(q_ptr, t_ptr) == 0) return null;

    var c_pos: [1024]usize = undefined;
    const score = c.match_positions(q_ptr, t_ptr, &c_pos);
    const n = @min(query.len, positions.len);
    @memcpy(positions[0..n], c_pos[0..n]);
    return score;
}

/// Score a candidate item with both a name and an optional description.
/// Name matches use ranked fuzzy subsequence matching with a significant bonus (1000.0).
/// Description matches require a substring match so that randomly scattered letters
/// across long description sentences do not produce false positive matches.
pub fn scoreCandidate(query: []const u8, name: []const u8, description: []const u8) ?f64 {
    if (query.len == 0) return 0.0;
    const name_score = fzyScore(query, name);
    const desc_matches = if (description.len > 0) containsIgnoreCase(description, query) else false;
    const desc_score = if (desc_matches) (fzyScore(query, description) orelse 10.0) else null;

    if (name_score == null and desc_score == null) return null;

    const name_bonus: f64 = 1000.0;
    if (name_score) |ns| {
        if (desc_score) |ds| {
            return ns + name_bonus + (ds * 0.01);
        }
        return ns + name_bonus;
    }
    return desc_score;
}

fn isAllAscii(slice: []const u8) bool {
    for (slice) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

/// Subsequence match: uses optimal fzy matching for ASCII text/query, falling back to
/// greedy rune matching for UTF-8 multi-byte sequences.
pub fn fuzzyMatchPositions(query: []const u8, text: []const u8, positions: []usize) usize {
    if (isAllAscii(query) and isAllAscii(text)) {
        if (fzyMatchPositions(query, text, positions)) |_| {
            return @min(query.len, positions.len);
        }
    }
    return greedyRunePositions(query, text, positions);
}

fn greedyRunePositions(query: []const u8, text: []const u8, positions: []usize) usize {
    var matched: usize = 0;
    var text_offset: usize = 0;
    var q: usize = 0;
    while (q < query.len and matched < positions.len) {
        const q_len = std.unicode.utf8ByteSequenceLength(query[q]) catch break;
        const q_rune = query[q .. q + q_len];
        var found = false;
        while (text_offset < text.len) {
            const t_len = std.unicode.utf8ByteSequenceLength(text[text_offset]) catch break;
            const t_rune = text[text_offset .. text_offset + t_len];
            if (runeMatches(q_rune, t_rune)) {
                positions[matched] = text_offset;
                matched += 1;
                text_offset += t_len;
                found = true;
                break;
            }
            text_offset += t_len;
        }
        if (!found) break;
        q += q_len;
    }
    return matched;
}

/// Case-insensitive substring match shared by every picker filter (command
/// palette, model/provider/theme pickers, tree selector, transcript search)
/// so the filters never drift. Re-export of the shared ASCII-folding
/// primitive in `tools/common.zig` (#557); picker call sites keep the
/// `panel.containsIgnoreCase` path.
pub const containsIgnoreCase = tools_common.containsIgnoreCase;

/// Compare two decoded runes (as byte slices) for the fuzzy matcher: single-byte
/// (ASCII) runes compare case-insensitively; multi-byte runes compare exactly.
fn runeMatches(query: []const u8, text: []const u8) bool {
    if (query.len != text.len) return false;
    if (query.len == 1) return std.ascii.toLower(query[0]) == std.ascii.toLower(text[0]);
    return std.mem.eql(u8, query, text);
}

/// Options for `drawFuzzyListRow` — the shared row renderer for the five search
/// pickers. `start_col` is the leftmost cell (commandLine starts at col 1;
/// at_search draws at col 0). `base_style` overrides the default selected/
/// unselected base (model_picker passes its column-focus style).
pub const ListRowOptions = struct {
    prefix: []const u8 = "",
    text: []const u8,
    trailing_mark: ?[]const u8 = null,
    query: []const u8 = "",
    selected: bool = false,
    /// The pointer rests on this row without any button held (issue #739).
    /// Rendered as an underline on the unselected base style; ignored when
    /// the row is selected so the cursor always wins.
    hover: bool = false,
    base_style: ?vaxis.Style = null,
    start_col: u16 = 1,
    highlight_enabled: bool = true,
    highlight_style: config_mod.FuzzyHighlightStyle = .accent,
    palette: *const tui_style.Palette = &tui_style.default_palette,
};

/// Draw one picker list row: an optional prefix, the fuzzy-highlighted text, and
/// an optional right-anchored trailing mark. The default base style is
/// `p.thinking_body` (unselected) / `p.selected_item` (selected); `base_style`
/// overrides both. Text spans are passed as sub-slices to `lineStyledAt` (no
/// gpa allocation; the arena-bumped per-span dupes are cheap).
pub fn drawFuzzyListRow(surface: *vxfw.Surface, screen_row: u16, ctx: vxfw.DrawContext, options: ListRowOptions) !void {
    if (screen_row >= surface.size.height) return;
    const p = options.palette;
    var base_style = options.base_style orelse (if (options.selected) p.selected_item else p.thinking_body);
    if (options.hover and !options.selected) base_style.ul_style = .single;
    if (options.selected) fillRow(surface, screen_row, p.selected);

    const prefix_width: u16 = @intCast(@min(ctx.stringWidth(options.prefix), std.math.maxInt(u16)));
    const text_col: u16 = options.start_col + prefix_width;

    if (options.prefix.len > 0) {
        try lineStyledAt(surface, screen_row, options.prefix, ctx, options.start_col, base_style);
    }

    var pos_buf: [64]usize = undefined;
    const match_count = if (options.highlight_enabled and options.query.len > 0 and options.query.len <= pos_buf.len)
        fuzzyMatchPositions(options.query, options.text, &pos_buf)
    else
        0;

    if (match_count == 0) {
        try lineStyledAt(surface, screen_row, options.text, ctx, text_col, base_style);
    } else {
        const match_style = matchStyle(base_style, options.highlight_style, p);
        var span_start: usize = 0;
        for (pos_buf[0..match_count]) |match_byte| {
            if (match_byte > span_start) {
                const seg_col = textCol(ctx, text_col, options.text, span_start);
                try lineStyledAt(surface, screen_row, options.text[span_start..match_byte], ctx, seg_col, base_style);
            }
            const rlen = std.unicode.utf8ByteSequenceLength(options.text[match_byte]) catch 1;
            const match_col = textCol(ctx, text_col, options.text, match_byte);
            try lineStyledAt(surface, screen_row, options.text[match_byte .. match_byte + rlen], ctx, match_col, match_style);
            span_start = match_byte + rlen;
        }
        if (span_start < options.text.len) {
            const seg_col = textCol(ctx, text_col, options.text, span_start);
            try lineStyledAt(surface, screen_row, options.text[span_start..], ctx, seg_col, base_style);
        }
    }

    if (options.trailing_mark) |mark| {
        const mark_style = if (options.selected) p.selected_item else p.thinking_body;
        _ = writeBorderTextEndingAt(surface, ctx, screen_row, surface.size.width -| 1, mark, mark_style);
    }
}

/// The display column in `text` at a byte offset, relative to `base_col`.
fn textCol(ctx: vxfw.DrawContext, base_col: u16, text: []const u8, byte_offset: usize) u16 {
    const w: u16 = @intCast(@min(ctx.stringWidth(text[0..byte_offset]), std.math.maxInt(u16)));
    return base_col + w;
}

/// The style for matched runes, from a configurable `FuzzyHighlightStyle`.
fn matchStyle(base: vaxis.Style, style: config_mod.FuzzyHighlightStyle, p: *const tui_style.Palette) vaxis.Style {
    return switch (style) {
        .accent => .{ .fg = p.selected_item.fg, .bg = base.bg },
        .bold => .{ .fg = base.fg, .bold = true, .bg = base.bg },
        .underline => .{ .fg = base.fg, .ul_style = .single, .bg = base.bg },
    };
}

/// Options for `drawFlatPickerList`.
pub const FlatPickerListOptions = struct {
    total_matches: u32,
    selection: u32,
    scroll_top: u32 = 0,
    /// The hovered match index (issue #739), in the caller's ordered match
    /// space. Null when the pointer is not over the list.
    hover_match: ?u32 = null,
    /// Row budget for the list. Defaults to the full surface height; pickers
    /// that reserve a detail-footer row pass `height - 1`.
    list_height: ?u16 = null,
    empty_message: []const u8,
    /// Style for the empty-state line. Defaults to `p.muted`.
    empty_style: ?vaxis.Style = null,
    show_scrollbar: bool = true,
};

/// Shared flat-picker list skeleton (issue #742): the empty-state line,
/// `ViewportWindow` computation, per-match row loop, and scrollbar that the
/// flat text-filtered pickers (command palette, theme, links, provider,
/// transcript search) previously repeated. The caller owns match collection
/// and ordering and supplies a `RowCtx` whose `drawRow` renders one match
/// (`match_idx` indexes the caller's ordered match list) at `screen_row`;
/// `selected` and `hovered` report the cursor row and the pointer row.
/// Returns the viewport so callers can
/// align post-list chrome (e.g. a detail footer) with the same geometry, and
/// so hit-testing can share the exact row math.
pub fn drawFlatPickerList(
    comptime RowCtx: type,
    row_ctx: *const RowCtx,
    surface: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    options: FlatPickerListOptions,
    p: *const tui_style.Palette,
) !ViewportWindow {
    const zero = ViewportWindow{ .scroll_top = 0, .start_index = 0, .end_index = 0, .visible_height = 0 };
    const height = options.list_height orelse surface.size.height;
    if (surface.size.height == 0 or height == 0) return zero;
    if (options.total_matches == 0) {
        try lineStyledAt(surface, 0, options.empty_message, ctx, 1, options.empty_style orelse p.muted);
        return zero;
    }
    const viewport = ViewportWindow.computeWithScroll(options.selection, options.total_matches, height, options.scroll_top);
    var match_idx = viewport.start_index;
    while (match_idx < viewport.end_index) : (match_idx += 1) {
        const hovered = options.hover_match != null and options.hover_match.? == match_idx;
        try row_ctx.drawRow(surface, ctx, match_idx, viewport.screenRow(match_idx), match_idx == options.selection, hovered);
    }
    if (options.show_scrollbar) drawViewportScrollbar(surface, viewport, options.total_matches, p);
    return viewport;
}

// ---------------------------------------------------------------------------
// Tests
//
// The panel drawing helpers used to drop overflowing text silently (a long
// command name just ended mid-air; a right-aligned column wider than its space
// vanished entirely). These tests lock in the truncation contract — the `…`
// marker, cell-level (not byte-level) boundaries for wide graphemes, and the
// right-anchored suffix semantics of `rightStyled` / `writeBorderTextEndingAt`.

fn testSurface(arena: std.mem.Allocator, width: u16, height: u16) !vxfw.Surface {
    return vxfw.Surface.init(arena, .{ .userdata = undefined, .drawFn = undefined }, .{ .width = width, .height = height });
}

/// Reconstruct a row's written graphemes, skipping default (never-written)
/// cells, so tests can assert on the rendered text without inspecting styles.
pub fn readRow(surface: *const vxfw.Surface, row: u16, out: []u8) []const u8 {
    var len: usize = 0;
    var col: u16 = 0;
    while (col < surface.size.width) : (col += 1) {
        const cell = surface.readCell(col, row);
        if (cell.default) continue;
        const grapheme = cell.char.grapheme;
        if (len + grapheme.len > out.len) break;
        @memcpy(out[len..][0..grapheme.len], grapheme);
        len += grapheme.len;
    }
    return out[0..len];
}

test "lineStyledAt fits exact-width text without an ellipsis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 12, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 12, 1);
    try lineStyledAt(&surface, 0, "abcdef", ctx, 0, .{});
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abcdef", readRow(&surface, 0, &buf));
}

test "lineStyledAt truncates with an ellipsis when text overflows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 7, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    // Overflow by one cell: six cells of text + the reserved ellipsis cell.
    var surface = try testSurface(arena.allocator(), 7, 1);
    try lineStyledAt(&surface, 0, "abcdefgh", ctx, 0, .{});
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abcdef…", readRow(&surface, 0, &buf));

    // Overflow by many: the tail is cut to the available cells.
    var surface2 = try testSurface(arena.allocator(), 5, 1);
    try lineStyledAt(&surface2, 0, "abcdefghij", ctx, 0, .{});
    try std.testing.expectEqualStrings("abcd…", readRow(&surface2, 0, &buf));
}

test "lineStyledAt truncates wide graphemes at cell granularity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 5, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    // "日本語です" is 10 cells of width-2 graphemes; only 4 text cells fit.
    var surface = try testSurface(arena.allocator(), 5, 1);
    try lineStyledAt(&surface, 0, "日本語です", ctx, 0, .{});
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("日本…", readRow(&surface, 0, &buf));
}

test "lineStyledAt empty text writes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 10, 1);
    try lineStyledAt(&surface, 0, "", ctx, 0, .{});
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", readRow(&surface, 0, &buf));
}

test "rightStyled keeps the suffix with a leading ellipsis on overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var buf: [64]u8 = undefined;

    // Fits: right-aligned, no marker.
    var fits = try testSurface(arena.allocator(), 10, 1);
    try rightStyled(&fits, 0, "ab", ctx, .{});
    try std.testing.expectEqualStrings("ab", readRow(&fits, 0, &buf));

    // Overflow: end_col = 8 (right margin 2), so 7 text cells + leading `…`.
    var overflow = try testSurface(arena.allocator(), 10, 1);
    try rightStyled(&overflow, 0, "abcdefghij", ctx, .{});
    try std.testing.expectEqualStrings("…defghij", readRow(&overflow, 0, &buf));

    // Overflow by many keeps just the tail: end_col = 8 (right margin 2), so
    // 7 text cells + the leading ellipsis.
    var overflow_many = try testSurface(arena.allocator(), 10, 1);
    try rightStyled(&overflow_many, 0, "abcdefghijklmnopqrstuvwxyz", ctx, .{});
    try std.testing.expectEqualStrings("…tuvwxyz", readRow(&overflow_many, 0, &buf));

    // Wide graphemes truncate at cell granularity: the longest suffix fitting 7
    // cells is "語です" (3 chars × 2 cells); "本語です" would need 8.
    var wide = try testSurface(arena.allocator(), 10, 1);
    try rightStyled(&wide, 0, "日本語です", ctx, .{});
    try std.testing.expectEqualStrings("…語です", readRow(&wide, 0, &buf));
}

test "writeBorderTextEndingAt truncates a description instead of dropping it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var buf: [64]u8 = undefined;

    // Fits exactly: text ends at end_col, returns its first column.
    var fits = try testSurface(arena.allocator(), 20, 1);
    const start = writeBorderTextEndingAt(&fits, ctx, 0, 7, "abcdefgh", .{});
    try std.testing.expectEqual(@as(u16, 0), start);
    try std.testing.expectEqualStrings("abcdefgh", readRow(&fits, 0, &buf));

    // Overflow-by-one: end_col 4 leaves 4 text cells + ellipsis.
    var overflow = try testSurface(arena.allocator(), 20, 1);
    _ = writeBorderTextEndingAt(&overflow, ctx, 0, 4, "abcdef", .{});
    try std.testing.expectEqualStrings("…cdef", readRow(&overflow, 0, &buf));

    // Overflow-by-many keeps the tail.
    var many = try testSurface(arena.allocator(), 20, 1);
    _ = writeBorderTextEndingAt(&many, ctx, 0, 3, "abcdefghij", .{});
    try std.testing.expectEqualStrings("…hij", readRow(&many, 0, &buf));

    // Wide graphemes truncate at cell granularity.
    var wide = try testSurface(arena.allocator(), 20, 1);
    _ = writeBorderTextEndingAt(&wide, ctx, 0, 3, "日本語です", .{});
    try std.testing.expectEqualStrings("…す", readRow(&wide, 0, &buf));
}

test "writeBorderTextEndingAt empty or out-of-row text draws nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 20, 1);
    const empty = writeBorderTextEndingAt(&surface, ctx, 0, 5, "", .{});
    try std.testing.expectEqual(@as(u16, 6), empty);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", readRow(&surface, 0, &buf));
}

/// The accent fg of the default palette, used to verify matched-rune styling.
fn cellFgRgb(surface: *const vxfw.Surface, row: u16, col: u16) ?tui_style.Rgb {
    const cell = surface.readCell(col, row);
    switch (cell.style.fg) {
        .rgb => |rgb| return rgb,
        else => return null,
    }
}

test "fuzzyMatchPositions finds ASCII subsequence byte offsets" {
    var pos: [16]usize = undefined;
    const n = fuzzyMatchPositions("abc", "xxabcxx", &pos);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(usize, 2), pos[0]);
    try std.testing.expectEqual(@as(usize, 3), pos[1]);
    try std.testing.expectEqual(@as(usize, 4), pos[2]);
}

test "fuzzyMatchPositions is case-insensitive on ASCII" {
    var pos: [16]usize = undefined;
    const n = fuzzyMatchPositions("ABC", "abc", &pos);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(usize, 0), pos[0]);
    try std.testing.expectEqual(@as(usize, 2), pos[2]);
}

test "fuzzyMatchPositions finds multi-byte UTF-8 runes" {
    var pos: [16]usize = undefined;
    const n = fuzzyMatchPositions("語", "日本語", &pos);
    try std.testing.expectEqual(@as(usize, 1), n);
    // 日 = 3 bytes, 本 = 3 bytes, so 語 starts at byte 6.
    try std.testing.expectEqual(@as(usize, 6), pos[0]);
}

test "fuzzyMatchPositions returns 0 when there is no match" {
    var pos: [16]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), fuzzyMatchPositions("xyz", "abc", &pos));
}

test "fuzzyMatchPositions is bounded by the positions buffer" {
    var pos: [2]usize = undefined;
    const n = fuzzyMatchPositions("abcd", "abcd", &pos);
    try std.testing.expectEqual(@as(usize, 2), n);
}

test "drawFuzzyListRow highlights matched runes in accent and honors start_col" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 20, 1);
    try drawFuzzyListRow(&surface, 0, ctx, .{
        .prefix = "  ",
        .text = "tokyo_night",
        .query = "tok",
        .selected = false,
        .start_col = 1,
    });
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("  tokyo_night", readRow(&surface, 0, &buf));
    // start_col=1 + prefix width 2 → text starts at col 3; 't' is matched.
    const p = tui_style.buildPalette(tui_style.default_theme);
    try std.testing.expectEqual(p.selected_item.fg.rgb, cellFgRgb(&surface, 0, 3).?);
    // 'o' (col 4) is also matched by "tok" → accent.
    try std.testing.expectEqual(p.selected_item.fg.rgb, cellFgRgb(&surface, 0, 4).?);
    // The 'y' (col 6) is unmatched → base thinking_body fg.
    try std.testing.expectEqual(p.thinking_body.fg.rgb, cellFgRgb(&surface, 0, 6).?);
}

test "drawFuzzyListRow bold and underline match styles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    var bold_surface = try testSurface(arena.allocator(), 20, 1);
    try drawFuzzyListRow(&bold_surface, 0, ctx, .{
        .text = "abcd",
        .query = "a",
        .start_col = 0,
        .highlight_style = .bold,
    });
    const bold_cell = bold_surface.readCell(0, 0);
    try std.testing.expect(bold_cell.style.bold);

    var ul_surface = try testSurface(arena.allocator(), 20, 1);
    try drawFuzzyListRow(&ul_surface, 0, ctx, .{
        .text = "abcd",
        .query = "a",
        .start_col = 0,
        .highlight_style = .underline,
    });
    const ul_cell = ul_surface.readCell(0, 0);
    try std.testing.expectEqual(vaxis.Style.Underline.single, ul_cell.style.ul_style);
}

test "drawFuzzyListRow preserves rune alignment for multi-byte text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 20, 1);
    try drawFuzzyListRow(&surface, 0, ctx, .{
        .text = "日本語",
        .query = "語",
        .start_col = 0,
    });
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("日本語", readRow(&surface, 0, &buf));
    // The matched rune 語 (3 bytes wide, 2 cells) is at col 4 and styled accent.
    const p = tui_style.buildPalette(tui_style.default_theme);
    try std.testing.expectEqual(p.selected_item.fg.rgb, cellFgRgb(&surface, 0, 4).?);
}

test "ViewportWindow.compute keeps the selection within the window" {
    // Pins the window once the selection scrolls past the fold.
    try std.testing.expectEqual(@as(u32, 0), ViewportWindow.compute(0, 50, 8).start_index);
    try std.testing.expectEqual(@as(u32, 0), ViewportWindow.compute(7, 50, 8).start_index);
    try std.testing.expectEqual(@as(u32, 1), ViewportWindow.compute(8, 50, 8).start_index);
    try std.testing.expectEqual(@as(u32, 12), ViewportWindow.compute(19, 50, 8).start_index);
    try std.testing.expectEqual(@as(u32, 38), ViewportWindow.compute(45, 50, 8).start_index);
    try std.testing.expectEqual(@as(u32, 42), ViewportWindow.compute(49, 50, 8).start_index);
    // Snaps back to the top while everything still fits.
    try std.testing.expectEqual(@as(u32, 0), ViewportWindow.compute(4, 5, 8).start_index);
}

test "ViewportWindow.compute degenerate sizes render nothing" {
    const empty = ViewportWindow.compute(0, 0, 8);
    try std.testing.expectEqual(@as(u32, 0), empty.end_index);
    try std.testing.expectEqual(@as(u32, 0), ViewportWindow.compute(0, 10, 0).visible_height);
    // A short list leaves start/end clamped to the content.
    const short = ViewportWindow.compute(2, 3, 8);
    try std.testing.expectEqual(@as(u32, 0), short.start_index);
    try std.testing.expectEqual(@as(u32, 3), short.end_index);
}

test "fzyScore scores matches and respects case-insensitivity" {
    try std.testing.expect(fzyScore("st", "Status") != null);
    try std.testing.expect(fzyScore("stg", "Settings") != null);
    try std.testing.expect(fzyScore("xyz", "Settings") == null);
    try std.testing.expect(fzyScore("", "Settings").? == 0.0);
}

test "scoreCandidate awards name bonus so name hits outrank description hits" {
    const status_score = scoreCandidate("st", "Status", "Show agent runtime & git state").?;
    const settings_score = scoreCandidate("st", "Settings", "View and edit configuration settings").?;
    // "Undo" has "st" in description ("...restore its prompt") but not in name ("Undo")
    const undo_score = scoreCandidate("st", "Undo", "Rewind the last turn and restore its prompt").?;

    try std.testing.expect(status_score > undo_score);
    try std.testing.expect(settings_score > undo_score);

    // "stg" matches "Settings" on name (high score with name bonus)
    const stg_settings = scoreCandidate("stg", "Settings", "View and edit configuration settings").?;
    const stg_status = scoreCandidate("stg", "Status", "Show agent runtime & git state");
    // "Settings" gets the name bonus, whereas "Status" only matches in description if at all
    if (stg_status) |st_score| {
        try std.testing.expect(stg_settings > st_score);
    }
    // "xyz" matches neither name nor description
    try std.testing.expect(scoreCandidate("xyz", "Status", "Show agent runtime & git state") == null);
}

test "ViewportWindow.computeStateful preserves scroll_top on upward navigation (#571)" {
    var scroll: ListScrollState = .{};
    // Scroll down to row 10 in a 5-row viewport: scroll_top becomes 6 (window 6..11).
    const down = ViewportWindow.computeStateful(10, 20, 5, &scroll);
    try std.testing.expectEqual(@as(u32, 6), down.scroll_top);

    // Move up to row 9: still inside [6, 11), so scroll_top stays 6 (does not pin to bottom).
    const up_inside = ViewportWindow.computeStateful(9, 20, 5, &scroll);
    try std.testing.expectEqual(@as(u32, 6), up_inside.scroll_top);

    // Move up to row 5: above scroll_top, so scroll_top shifts to 5.
    const up_above = ViewportWindow.computeStateful(5, 20, 5, &scroll);
    try std.testing.expectEqual(@as(u32, 5), up_above.scroll_top);
}

test "drawScrollbarAt clamps scroll exceeding max_s onto the track" {
    const gpa = std.testing.allocator;
    const dummy_widget: vxfw.Widget = .{
        .userdata = @ptrCast(@constCast(&gpa)),
        .drawFn = struct {
            fn draw(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
                unreachable;
            }
        }.draw,
    };
    var surface = try vxfw.Surface.init(gpa, dummy_widget, .{ .width = 4, .height = 6 });
    defer gpa.free(surface.buffer);

    drawScrollbarAt(&surface, 0, 6, 999, 12, &tui_style.default_palette);
    // Thumb (bar_height = 3, top = 3) must land on rows 3..5 rather than off-track.
    var saw_thumb = false;
    for (1..5) |r| {
        const cell = surface.readCell(3, @intCast(r));
        if (std.mem.eql(u8, cell.char.grapheme, "█")) saw_thumb = true;
    }
    try std.testing.expect(saw_thumb);
}

test "drawFlatPickerList marks the hovered match for the row renderer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 40, 5);

    const Recorder = struct {
        calls: usize = 0,
        hovered_at: ?u32 = null,
    };
    var rec: Recorder = .{};
    const Rows = struct {
        rec: *Recorder,

        pub fn drawRow(self: *const @This(), row_surface: *vxfw.Surface, row_ctx: vxfw.DrawContext, match_idx: u32, screen_row: u16, selected: bool, hovered: bool) !void {
            _ = row_surface;
            _ = row_ctx;
            _ = screen_row;
            _ = selected;
            self.rec.calls += 1;
            if (hovered) self.rec.hovered_at = match_idx;
        }
    };
    const rows = Rows{ .rec = &rec };
    _ = try drawFlatPickerList(Rows, &rows, &surface, ctx, .{
        .total_matches = 3,
        .selection = 0,
        .hover_match = 1,
        .empty_message = "  none",
    }, &tui_style.default_palette);

    try std.testing.expectEqual(@as(usize, 3), rec.calls);
    try std.testing.expectEqual(@as(?u32, 1), rec.hovered_at);
}

test "drawFuzzyListRow underlines only the hovered unselected row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 2 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface = try testSurface(arena.allocator(), 20, 2);
    try drawFuzzyListRow(&surface, 0, ctx, .{ .text = "abc", .hover = true });
    // Rows start at start_col=1 (col 0 is the row gutter).
    try std.testing.expectEqual(vaxis.Style.Underline.single, surface.readCell(1, 0).style.ul_style);

    // The selected row keeps the selection fill; hover is ignored so the
    // cursor always wins.
    var surface2 = try testSurface(arena.allocator(), 20, 2);
    try drawFuzzyListRow(&surface2, 0, ctx, .{ .text = "abc", .selected = true, .hover = true });
    try std.testing.expect(vaxis.Style.Underline.off == surface2.readCell(1, 0).style.ul_style);
}
