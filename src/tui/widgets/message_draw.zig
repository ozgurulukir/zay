//! Message-widget shared cell-writing and text-overlay plumbing (split from
//! `message.zig`, issue #742). Low-level surface primitives (wrap, write, card
//! background) plus the search/selection/path-token overlay model used by every
//! message body renderer. No `App` references (INV-WIDGET-1).

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const message_mod = @import("message.zig");
const tui_style = @import("../style.zig");
const token_scan = @import("../token_scan.zig");
const text_fit = @import("../text_fit.zig");
const tui_metrics = @import("../metrics.zig");

const ConversationLayout = message_mod.ConversationLayout;

/// The single seam for transcript cell styling: every message cell's final
/// style is built here from (base style, optional overlay span, selected).
/// Dim is applied LAST and always wins over span styling, so an unselected
/// message stays muted even where search/selection overlays paint it —
/// the overlay must never erase the "not current" cue. With a span present
/// each attribute is only ever added, never cleared: bold/italic/reverse
/// are OR-ed in, underline is taken only when the span sets one (a span
/// without underline keeps the base underline, e.g. markdown headings and
/// links), and non-default span fg/bg replace the base. The span's own dim
/// is ignored (dim comes from `selected` alone). Callers shape
/// palette-dependent overlay styles (onSelectionBg) before passing them
/// in, keeping this seam palette-free.
pub fn cellStyle(base: vaxis.Style, span: ?vaxis.Style, selected: bool) vaxis.Style {
    var merged = base;
    if (span) |span_style| {
        merged.bold = base.bold or span_style.bold;
        merged.reverse = base.reverse or span_style.reverse;
        merged.italic = base.italic or span_style.italic;
        if (span_style.ul_style != .off) merged.ul_style = span_style.ul_style;
        if (span_style.fg != .default) merged.fg = span_style.fg;
        if (span_style.bg != .default) merged.bg = span_style.bg;
    }
    // Dim is derived from selection alone and only ever added: a style that
    // is already dimmed (truncation footer, turn anchor) stays dimmed even
    // on the selected message, and no span may clear the unselected dim.
    if (!selected) merged.dim = true;
    return merged;
}

/// Overlay span covering byte offset `offset` in `hls`, if any. The first
/// matching span wins (overlaySpans appends active-hit before passive
/// hits before selection, so priority is encoded by slice order).
pub fn spanAtOffset(hls: []const StyleSpan, offset: usize) ?vaxis.Style {
    for (hls) |range| {
        if (offset >= range.start and offset < range.end) return range.style;
    }
    return null;
}

/// A byte-span into some text plus the vaxis style to draw those bytes with.
/// Draw helpers map `parts_mod.JsonSpan` tokens to these before rendering.
pub const StyleSpan = struct {
    start: usize,
    end: usize,
    style: vaxis.Style,
};

/// Maximum highlighted matches per body (a long body stops highlighting
/// after this many hits).
pub const max_search_spans: usize = 32;

pub fn drawWrapped(
    surface: *vxfw.Surface,
    text: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    bar_style: ?vaxis.Style,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    const content_width = tui_metrics.effectiveContentWidth(surface.size.width, max_content_width);
    const width = @max(content_width -| indent, 1);
    if (text.len == 0) {
        drawLine(surface, "", style, selected, row, ctx, indent, bar_style, p);
        return;
    }

    var line_start: usize = 0;
    while (line_start <= text.len) {
        const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
        drawWrappedHardLine(surface, text[line_start..line_end], style, selected, row, ctx, indent, bar_style, width, p);
        if (line_end == text.len) break;
        line_start = line_end + 1;
    }
}

pub fn drawWrappedHardLine(
    surface: *vxfw.Surface,
    line: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    bar_style: ?vaxis.Style,
    width: u16,
    p: *const tui_style.Palette,
) void {
    if (line.len == 0) {
        drawLine(surface, "", style, selected, row, ctx, indent, bar_style, p);
        return;
    }
    var start: usize = 0;
    while (start < line.len) {
        const end = text_fit.wrappedLineEnd(line, start, width);
        drawLine(surface, line[start..end], style, selected, row, ctx, indent, bar_style, p);
        start = text_fit.skipLinearWhitespace(line, end);
    }
}

pub fn drawLine(
    surface: *vxfw.Surface,
    text: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    bar_style: ?vaxis.Style,
    p: *const tui_style.Palette,
) void {
    if (row.* >= surface.size.height) return;
    if (bar_style) |active_bar_style| writeText(surface, "┃", active_bar_style, selected, row.*, ctx, 0, p);
    writeText(surface, text, style, selected, row.*, ctx, indent, p);
    row.* += 1;
}

pub fn writeText(
    surface: *vxfw.Surface,
    text: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: u16,
    ctx: vxfw.DrawContext,
    start_col: u16,
    p: *const tui_style.Palette,
) void {
    writeTextWithLink(surface, text, style, selected, row, ctx, start_col, "", &.{}, p);
}

pub fn writeTextWithLink(
    surface: *vxfw.Surface,
    text: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: u16,
    ctx: vxfw.DrawContext,
    start_col: u16,
    link_url: []const u8,
    hls: []const StyleSpan,
    p: *const tui_style.Palette,
) void {
    var col = ConversationLayout.left +| start_col;
    const col_limit = surface.size.width -| ConversationLayout.right;
    var iter = ctx.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        if (col >= col_limit) return;
        const bytes = grapheme.bytes(text);
        const width: u16 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (col +| width > col_limit) return;
        // Search-hit / selection overlay (issues #484/#487/#519): `hls` are
        // byte ranges relative to `text`; graphemes inside any range draw
        // with the match style through the shared cellStyle seam so the
        // selected-derived dim always survives the overlay.
        const overlay_span: ?vaxis.Style = if (hls.len > 0) blk: {
            const offset = @intFromPtr(bytes.ptr) - @intFromPtr(text.ptr);
            const range_style = spanAtOffset(hls, offset) orelse break :blk null;
            // Preserve the historical plain-path overlay semantics (bold,
            // base fg kept, palette selection bg/reverse) as the span fed
            // to the seam; the seam then re-applies the selected dim.
            break :blk tui_style.onSelectionBg(.{ .bold = true, .fg = style.fg, .reverse = range_style.reverse }, selected, p);
        } else null;
        var cell: vaxis.Cell = .{
            .char = .{ .grapheme = bytes, .width = @intCast(width) },
            .style = cellStyle(style, overlay_span, selected),
        };
        if (link_url.len > 0) {
            // A stable per-URI OSC 8 `id` lets terminals treat fragments of
            // one link wrapped across rows (or split by style spans) as a
            // single hover/click region. Arena-owned: cells are written
            // within the frame, same lifetime as the span texts above.
            const link_id = std.fmt.allocPrint(ctx.arena, "id={x}", .{std.hash.Wyhash.hash(0, link_url)}) catch "";
            cell.link = .{ .uri = link_url, .params = link_id };
        }
        writeCellOnCard(surface, col, row, cell);
        col += width;
    }
}

/// Pre-fill the message surface so cells no text path writes (ConversationLayout
/// margins, blank lines, black-hole void) carry the themed card background. An
/// explicit (non-`.default`) cell is required — `.default` composites as
/// terminal-default. `writeCellOnCard` then preserves this on text cells.
pub fn fillCardBackground(surface: *vxfw.Surface, p: *const tui_style.Palette) void {
    const bg: vaxis.Style = p.background;
    const fill_cell = vaxis.Cell{
        .char = .{}, // default space grapheme
        .style = .{ .bg = bg.bg },
    };
    for (surface.buffer) |*cell| cell.* = fill_cell; // buffer.len == w*h (from Surface.init)
}

/// Write a cell onto the card surface, preserving the pre-filled themed bg when
/// `cell.style.bg` is `.default`. This is the C1 fix: text styles are bg-less by
/// design (shared styles must not carry a bg — MA-1), so full-cell-replacement
/// `Surface.writeCell` would otherwise reset text cells to terminal-default.
pub fn writeCellOnCard(surface: *vxfw.Surface, col: u16, row: u16, cell: vaxis.Cell) void {
    var written = cell;
    // Streaming deltas are not display-normalized (an escape can split
    // across deltas), so a raw control byte may reach here. Written to the
    // terminal it moves the cursor (tab/CR/ESC) and desyncs vaxis's diff
    // state until the next full repaint.
    if (isControlGrapheme(written.char.grapheme)) {
        written.char = .{ .grapheme = " ", .width = 1 };
    }
    if (written.style.bg == .default) {
        const idx = (@as(usize, row) * surface.size.width) + col;
        const prev_bg = surface.buffer[idx].style.bg; // the fillCardBackground bg
        written.style.bg = prev_bg;
    }
    surface.writeCell(col, row, written);
}

pub fn drawWrappedStyled(
    surface: *vxfw.Surface,
    text: []const u8,
    spans: []const StyleSpan,
    default_style: vaxis.Style,
    prefix: []const u8,
    bar_style: ?vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    const content_width = tui_metrics.effectiveContentWidth(surface.size.width, max_content_width);
    const width = @max(content_width -| indent, 1);
    if (text.len == 0) {
        if (row.* >= surface.size.height) return;
        if (bar_style) |active_bar| writeText(surface, "┃", active_bar, selected, row.*, ctx, 0, p);
        if (prefix.len > 0) writeText(surface, prefix, p.thinking_label, selected, row.*, ctx, 0, p);
        row.* += 1;
        return;
    }

    var line_start: usize = 0;
    var first_line = true;
    while (line_start <= text.len) {
        const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line_prefix = if (first_line) prefix else "";
        drawStyledHardLine(surface, text[line_start..line_end], line_start, spans, default_style, line_prefix, bar_style, selected, row, ctx, indent, width, p);
        if (line_end == text.len) break;
        line_start = line_end + 1;
        first_line = false;
    }
}

/// Word-wrap one hard line of `text` and render each wrapped segment with its
/// per-grapheme style. `text_abs` is `line`'s byte offset within the full text,
/// so segment spans stay aligned with `spans`.
pub fn drawStyledHardLine(
    surface: *vxfw.Surface,
    line: []const u8,
    text_abs: usize,
    spans: []const StyleSpan,
    default_style: vaxis.Style,
    prefix: []const u8,
    bar_style: ?vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    width: u16,
    p: *const tui_style.Palette,
) void {
    if (row.* >= surface.size.height) return;
    if (line.len == 0) {
        if (bar_style) |active_bar| writeText(surface, "┃", active_bar, selected, row.*, ctx, 0, p);
        if (prefix.len > 0) writeText(surface, prefix, p.thinking_label, selected, row.*, ctx, 0, p);
        row.* += 1;
        return;
    }
    var segment_offset: usize = 0;
    var first_segment = true;
    while (segment_offset < line.len) {
        const line_end = text_fit.wrappedLineEnd(line, segment_offset, width);
        const segment_prefix = if (first_segment) prefix else "";
        drawStyledSegment(surface, line[segment_offset..line_end], text_abs + segment_offset, spans, default_style, segment_prefix, bar_style, selected, row, ctx, indent, p);
        segment_offset = text_fit.skipLinearWhitespace(line, line_end);
        first_segment = false;
    }
}

/// Draw one wrapped segment (a visual row) of a styled text. Each grapheme
/// picks the `StyleSpan` covering its absolute byte offset.
pub fn drawStyledSegment(
    surface: *vxfw.Surface,
    segment: []const u8,
    text_abs: usize,
    spans: []const StyleSpan,
    default_style: vaxis.Style,
    prefix: []const u8,
    bar_style: ?vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    p: *const tui_style.Palette,
) void {
    if (row.* >= surface.size.height) return;
    if (bar_style) |active_bar| writeText(surface, "┃", active_bar, selected, row.*, ctx, 0, p);
    if (prefix.len > 0) writeText(surface, prefix, p.thinking_label, selected, row.*, ctx, 0, p);
    var col = ConversationLayout.left + indent;
    const col_limit = surface.size.width -| ConversationLayout.right;
    var iter = ctx.graphemeIterator(segment);
    var byte_pos: usize = 0;
    while (iter.next()) |grapheme| {
        if (col >= col_limit) break;
        const bytes = grapheme.bytes(segment);
        const width: u16 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) {
            byte_pos += bytes.len;
            continue;
        }
        if (col +| width > col_limit) break;
        const style = styleAt(text_abs + byte_pos, text_abs + byte_pos + bytes.len, spans, default_style);
        writeCellOnCard(surface, col, row.*, .{
            .char = .{ .grapheme = bytes, .width = @intCast(width) },
            .style = cellStyle(style, null, selected),
        });
        col += width;
        byte_pos += bytes.len;
    }
    row.* += 1;
}

/// The style for a `[text_start, text_end)` byte range: the first `StyleSpan`
/// that overlaps it, else `default_style`.
pub fn styleAt(text_start: usize, text_end: usize, spans: []const StyleSpan, default_style: vaxis.Style) vaxis.Style {
    var i: usize = 0;
    while (i < spans.len) : (i += 1) {
        const span = spans[i];
        if (text_start >= span.end) continue;
        if (text_end <= span.start) continue;
        return span.style;
    }
    return default_style;
}

/// All case-insensitive `query` hits in `text` as byte-offset style spans
/// (the same overlay model `drawWrappedStyled` already renders), or null
/// when there is no query or no hit. Arena-owned.
pub fn findMatchSpans(arena: std.mem.Allocator, text: []const u8, query: ?[]const u8, p: *const tui_style.Palette) ?[]StyleSpan {
    const q = query orelse return null;
    if (q.len == 0 or q.len > text.len) return null;
    var spans: std.ArrayList(StyleSpan) = .empty;
    var i: usize = 0;
    while (i + q.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + q.len], q)) {
            spans.append(arena, .{ .start = i, .end = i + q.len, .style = searchMatchStyle(p) }) catch return null;
            i += q.len - 1;
        }
        if (spans.items.len >= max_search_spans) break;
    }
    if (spans.items.len == 0) return null;
    return spans.toOwnedSlice(arena) catch null;
}

/// The search-hit overlay: bold body text over the selection background
/// (or reverse video in no-color mode).
pub fn searchMatchStyle(p: *const tui_style.Palette) vaxis.Style {
    return tui_style.onSelectionBg(.{ .bold = true }, true, p);
}

pub fn activeSearchMatchStyle(p: *const tui_style.Palette) vaxis.Style {
    return tui_style.onSelectionBg(.{ .bold = true, .reverse = true }, true, p);
}

/// Combined byte-offset overlays for a body: search hits (issue #484),
/// active cycled hit (#502), Shift-arrow/mouse selection (#487/#513), and
/// `path[:line[:col]]` token underlines (#514).
pub fn overlaySpans(
    arena: std.mem.Allocator,
    text: []const u8,
    query: ?[]const u8,
    active_range: ?[2]usize,
    selection: ?[2]usize,
    cached_path_tokens: []const token_scan.PathLineToken,
    p: *const tui_style.Palette,
) ?[]StyleSpan {
    var spans: std.ArrayList(StyleSpan) = .empty;
    if (active_range) |range| {
        if (range[1] > range[0] and range[1] <= text.len) {
            spans.append(arena, .{ .start = range[0], .end = range[1], .style = activeSearchMatchStyle(p) }) catch {};
        }
    }
    if (findMatchSpans(arena, text, query, p)) |matches| {
        spans.appendSlice(arena, matches) catch {};
    }
    if (selection) |range| {
        if (range[1] > range[0] and range[1] <= text.len) {
            spans.append(arena, .{ .start = range[0], .end = range[1], .style = searchMatchStyle(p) }) catch {};
        }
    }
    if (cached_path_tokens.len > 0) {
        var token_style = p.tool;
        token_style.ul_style = .single;
        for (cached_path_tokens) |tok| {
            spans.append(arena, .{ .start = tok.start, .end = tok.end, .style = token_style }) catch {};
        }
    }
    if (spans.items.len == 0) return null;
    return spans.toOwnedSlice(arena) catch null;
}

/// Draw a plain body, overlaying search-hit and selection styles when
/// active (issues #484/#487). Falls back to plain `drawWrapped`
/// otherwise — including the left bar, which the highlighted path omits
/// (transient modes).
pub fn drawBodyText(
    surface: *vxfw.Surface,
    text: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    bar_style: ?vaxis.Style,
    query: ?[]const u8,
    active_range: ?[2]usize,
    selection: ?[2]usize,
    cached_path_tokens: []const token_scan.PathLineToken,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    if (overlaySpans(ctx.arena, text, query, active_range, selection, cached_path_tokens, p)) |spans| {
        drawWrappedStyled(surface, text, spans, style, "", bar_style, selected, row, ctx, indent, p, max_content_width);
        return;
    }
    drawWrapped(surface, text, style, selected, row, ctx, indent, bar_style, p, max_content_width);
}

/// Clamp a body-level `[start, end)` byte range into a segment-relative
/// range, or null when the segment is not covered.
pub fn sliceRangeForSegment(range: ?[2]usize, seg_start: usize, seg_len: usize) ?[2]usize {
    const r = range orelse return null;
    const seg_end = seg_start + seg_len;
    const start = @max(r[0], seg_start);
    const end = @min(r[1], seg_end);
    if (start >= end) return null;
    return .{ start - seg_start, end - seg_start };
}

fn isControlGrapheme(grapheme: []const u8) bool {
    if (grapheme.len == 0) return false;
    return grapheme[0] < 0x20 or grapheme[0] == 0x7f;
}

test "isControlGrapheme flags tab, CR, ESC and DEL but not text" {
    try std.testing.expect(isControlGrapheme("\t"));
    try std.testing.expect(isControlGrapheme("\r"));
    try std.testing.expect(isControlGrapheme("\x1b"));
    try std.testing.expect(isControlGrapheme("\x7f"));
    try std.testing.expect(!isControlGrapheme("a"));
    try std.testing.expect(!isControlGrapheme(" "));
    try std.testing.expect(!isControlGrapheme("é"));
}

test "cellStyle keeps unselected dim under an overlay span" {
    const base: vaxis.Style = .{ .fg = .{ .rgb = .{ 200, 200, 200 } } };
    const span: vaxis.Style = .{ .bold = true, .fg = .{ .rgb = .{ 200, 200, 200 } }, .bg = .{ .rgb = .{ 38, 38, 38 } } };
    const un = cellStyle(base, span, false);
    try std.testing.expect(un.dim);
    try std.testing.expect(un.bold);
    try std.testing.expectEqual(@as([3]u8, .{ 38, 38, 38 }), un.bg.rgb);
    const sel = cellStyle(base, span, true);
    try std.testing.expect(!sel.dim);
    try std.testing.expect(sel.bold);
}

test "cellStyle span only adds attributes, never clears base styling" {
    // A search-match span reshaped through onSelectionBg carries bold +
    // selection bg but no italic/underline; italic/underline already on the
    // base (emphasis, headings, links) must survive under a match.
    const base: vaxis.Style = .{ .italic = true, .ul_style = .single, .fg = .{ .rgb = .{ 200, 200, 200 } } };
    const span: vaxis.Style = .{ .bold = true, .bg = .{ .rgb = .{ 38, 38, 38 } } };
    const merged = cellStyle(base, span, true);
    try std.testing.expect(merged.bold);
    try std.testing.expect(merged.italic);
    try std.testing.expectEqual(vaxis.Style.Underline.single, merged.ul_style);
    // A span that sets its own underline adopts it.
    const underlined: vaxis.Style = .{ .ul_style = .double };
    try std.testing.expectEqual(vaxis.Style.Underline.double, cellStyle(base, underlined, true).ul_style);
}

test "cellStyle never clears an already-dimmed style" {
    const base: vaxis.Style = .{ .dim = true, .fg = .{ .rgb = .{ 200, 200, 200 } } };
    try std.testing.expect(cellStyle(base, null, true).dim);
    try std.testing.expect(cellStyle(base, null, false).dim);
}

test "spanAtOffset returns the first covering span" {
    const a: vaxis.Style = .{ .bold = true };
    const b: vaxis.Style = .{ .italic = true };
    const hls = [_]StyleSpan{ .{ .start = 2, .end = 6, .style = a }, .{ .start = 4, .end = 9, .style = b } };
    try std.testing.expect((spanAtOffset(&hls, 5)).?.bold);
    try std.testing.expect((spanAtOffset(&hls, 8)).?.italic);
    try std.testing.expect(spanAtOffset(&hls, 1) == null);
}
