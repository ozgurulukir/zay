//! The diff viewer widget family: body (per-line rendering), comment editor
//! (bordered input box), and file-search popup.
//!
//! Pulled out of `tui.zig` (R5.1b of `_pm/Projects/tui-split`) — these three
//! widgets plus the seven row/segment helpers formed a 340-line block that
//! only read `App.diff` / `App.inputs.palette` / `App.inputs.comment` and
//! the panel/style helpers, so they earn their own file.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_style = @import("../style.zig");
const overlay = @import("overlay.zig");
const panel = @import("panel.zig");
const diff_viewer = @import("../diff_viewer.zig");
const text_fit = @import("../text_fit.zig");

// Left-margin columns: [0..3] line number, [4] diff sign, [5] comment bracket,
// [6..] content.
pub const diff_content_col: u16 = 6;
const diff_bracket_col: u16 = 5;

// Side-by-side half layout (relative to the half's origin): [0..3) line
// number, [3] diff sign, [4] comment bracket, [5..] text — the unified row's
// columns with the number gutter narrowed to 3 so both halves stay symmetric.
const sbs_sign_col: u16 = 3;
const sbs_bracket_col: u16 = 4;
const sbs_text_col: u16 = 5;

pub const DiffBodyWidget = struct {
    state: *diff_viewer.State,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *DiffBodyWidget) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *DiffBodyWidget = @ptrCast(@alignCast(ptr));
        const state = self.state;
        const w = ctx.max.width orelse 0;
        const h = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = w, .height = h });
        if (w == 0 or h == 0) return surface;

        const lines = state.lines.items;
        const comments = state.comments.items;

        // Effective layout (#744): side-by-side halves re-interpret the row
        // columns and force wrap off (one display row per diff line).
        const side_by_side = diff_viewer.effectiveView(state.view, w -| diff_content_col) == .side_by_side;
        const wrap = state.wrap and !side_by_side;

        // Display rows = diff lines interleaved with one preview row per comment
        // (inserted after the comment's last line). We never materialize the full
        // list: only on-screen rows allocate, so a huge diff stays bounded.
        var total: usize = comments.len;
        var cursor_display: usize = 0;
        for (lines, 0..) |line, li| {
            const rows_for_line = lineDisplayRows(ctx.arena, line, w, wrap);
            if (li < state.cursor) cursor_display += rows_for_line;
            total += rows_for_line;
        }
        for (comments) |comment| {
            if (comment.row_end < state.cursor) cursor_display += 1;
        }

        var scroll = state.scroll;
        if (cursor_display < scroll) scroll = cursor_display;
        if (cursor_display >= scroll + h) scroll = cursor_display + 1 - h;
        if (total > h) {
            if (scroll > total - h) scroll = total - h;
        } else {
            scroll = 0;
        }

        const sel = state.selection();
        const active = state.activeComment();

        // Walk display rows, drawing only those inside [scroll, scroll + h).
        var display: usize = 0;
        var li: usize = 0;
        while (li < lines.len and display < scroll + h) : (li += 1) {
            const line_rows = lineDisplayRows(ctx.arena, lines[li], w, wrap);
            if (display + line_rows > scroll) {
                const start_sub: usize = if (scroll > display) scroll - display else 0;
                drawDiffLine(&surface, ctx, state, li, display, start_sub, scroll, h, li >= sel.start and li <= sel.end, active, self.palette, side_by_side);
            }
            display += line_rows;
            for (comments, 0..) |comment, ci| {
                if (comment.row_end != li) continue;
                if (display >= scroll and display < scroll + h) {
                    drawCommentPreview(&surface, ctx, state, ci, @intCast(display - scroll), ci == active, self.palette, side_by_side);
                }
                display += 1;
            }
        }
        return surface;
    }
};

fn lineWrapWidth(kind: diff_viewer.LineKind, surface_width: u16) u16 {
    return switch (kind) {
        .file_header => @max(surface_width, 1),
        .hunk_header => @max(surface_width -| 1, 1),
        else => @max(surface_width -| diff_content_col, 1),
    };
}

fn lineDisplayRows(arena: std.mem.Allocator, line: diff_viewer.Line, surface_width: u16, wrap: bool) usize {
    if (!wrap) return 1;
    const width = lineWrapWidth(line.kind, surface_width);
    if (line.kind == .modified) {
        const d = diff_viewer.inlineDiff(line.old_text, line.new_text);
        const total_cols = expandedWidth(arena, d.prefix) + expandedWidth(arena, d.old_mid) + expandedWidth(arena, d.new_mid) + expandedWidth(arena, d.suffix);
        return @max((total_cols + width - 1) / width, 1);
    }
    const expanded = expandTabs(arena, line.text) catch line.text;
    const cols = displayWidth(expanded);
    return @max((cols + width - 1) / width, 1);
}

fn expandedWidth(arena: std.mem.Allocator, text: []const u8) usize {
    const expanded = expandTabs(arena, text) catch text;
    return displayWidth(expanded);
}

fn displayWidth(text: []const u8) usize {
    var cols: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |g| {
        cols += text_fit.measure(g.bytes(text));
    }
    return cols;
}

fn drawDiffLine(
    surface: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    state: *diff_viewer.State,
    idx: usize,
    display_base: usize,
    start_sub: usize,
    scroll: usize,
    viewport_h: u16,
    highlighted: bool,
    active: ?usize,
    p: *const tui_style.Palette,
    side_by_side: bool,
) void {
    // Side-by-side halves always render one row per line, so wrap only applies
    // in unified mode.
    const wrap = state.wrap and !side_by_side;
    if (!wrap) {
        drawDiffRow(surface, ctx, state, idx, @intCast(display_base - scroll), highlighted, active, p, side_by_side);
        return;
    }
    const line = state.lines.items[idx];
    const wrap_w = lineWrapWidth(line.kind, surface.size.width);
    const total_rows = lineDisplayRows(ctx.arena, line, surface.size.width, true);

    var sub: usize = start_sub;
    while (sub < total_rows and display_base + sub < scroll + viewport_h) : (sub += 1) {
        const row: u16 = @intCast(display_base + sub - scroll);
        const skip_cols: u16 = @intCast(@min(sub * wrap_w, std.math.maxInt(u16)));
        if (sub == 0) {
            drawDiffRow(surface, ctx, state, idx, row, highlighted, active, p, side_by_side);
            continue;
        }
        // Continuation rows keep the row background wash without repeating the line number/sign.
        const row_bg: ?vaxis.Style = if (highlighted)
            p.selected
        else switch (line.kind) {
            .added => p.diff_added_row,
            .removed => p.diff_removed_row,
            else => null,
        };
        if (row_bg) |bg| panel.fillRow(surface, row, bg);
        switch (line.kind) {
            .file_header => {
                const content = sliceFromDisplayCol(line.text, skip_cols);
                panel.lineStyledAt(surface, row, content, ctx, 0, mergedDiffStyle(p.diff_file_header, highlighted, p)) catch {};
            },
            .hunk_header => {
                const content = sliceFromDisplayCol(line.text, skip_cols);
                panel.lineStyledAt(surface, row, content, ctx, 1, mergedDiffStyle(p.diff_hunk, highlighted, p)) catch {};
            },
            .meta => {
                const content = sliceFromDisplayCol(line.text, skip_cols);
                panel.lineStyledAt(surface, row, content, ctx, diff_content_col, mergedDiffStyle(p.diff_hunk, highlighted, p)) catch {};
            },
            .modified => {
                const d = diff_viewer.inlineDiff(line.old_text, line.new_text);
                const neutral = bgMerged(p.thinking_body, row_bg);
                var remaining = skip_cols;
                var col = diff_content_col;
                col = writeDiffSegmentScrolled(surface, ctx, row, col, d.prefix, neutral, &remaining, surface.size.width);
                col = writeDiffSegmentScrolled(surface, ctx, row, col, d.old_mid, p.diff_inline_del, &remaining, surface.size.width);
                col = writeDiffSegmentScrolled(surface, ctx, row, col, d.new_mid, p.diff_inline_add, &remaining, surface.size.width);
                _ = writeDiffSegmentScrolled(surface, ctx, row, col, d.suffix, neutral, &remaining, surface.size.width);
            },
            .added, .removed, .context => {
                const fg = switch (line.kind) {
                    .added => p.tool,
                    .removed => p.tool_failed,
                    else => p.thinking_body,
                };
                const expanded = expandTabs(ctx.arena, line.text) catch line.text;
                const content = sliceFromDisplayCol(expanded, skip_cols);
                panel.lineStyledAt(surface, row, content, ctx, diff_content_col, bgMerged(fg, row_bg)) catch {};
            },
        }
    }
}

fn drawDiffRow(surface: *vxfw.Surface, ctx: vxfw.DrawContext, state: *diff_viewer.State, idx: usize, row: u16, highlighted: bool, active: ?usize, p: *const tui_style.Palette, side_by_side: bool) void {
    const line = state.lines.items[idx];
    switch (line.kind) {
        .file_header => {
            if (highlighted) panel.fillRow(surface, row, p.selected);
            panel.lineStyledAt(surface, row, line.text, ctx, 0, mergedDiffStyle(p.diff_file_header, highlighted, p)) catch {};
            return;
        },
        .hunk_header => {
            if (highlighted) panel.fillRow(surface, row, p.selected);
            drawHunkHeader(surface, ctx, line.text, row, highlighted, p);
            return;
        },
        .meta => {
            if (highlighted) panel.fillRow(surface, row, p.selected);
            panel.lineStyledAt(surface, row, line.text, ctx, diff_content_col, mergedDiffStyle(p.diff_hunk, highlighted, p)) catch {};
            return;
        },
        .added, .removed, .context, .modified => {},
    }

    if (side_by_side) {
        drawDiffRowHalves(surface, ctx, state, line, idx, row, highlighted, active, p);
        return;
    }
    drawDiffRowUnified(surface, ctx, state, line, idx, row, highlighted, active, p);
}

/// Unified content row — the pre-#744 layout. Unchanged by the side-by-side
/// work so the default (and narrow-auto) rendering stays byte-identical.
fn drawDiffRowUnified(surface: *vxfw.Surface, ctx: vxfw.DrawContext, state: *diff_viewer.State, line: diff_viewer.Line, idx: usize, row: u16, highlighted: bool, active: ?usize, p: *const tui_style.Palette) void {
    // Faint green/red wash for whole added/removed lines; selection gray wins
    // while the line is in a comment selection.
    const row_bg: ?vaxis.Style = if (highlighted)
        p.selected
    else switch (line.kind) {
        .added => p.diff_added_row,
        .removed => p.diff_removed_row,
        else => null,
    };
    if (row_bg) |bg| panel.fillRow(surface, row, bg);

    const fg = switch (line.kind) {
        .added => p.tool,
        .removed => p.tool_failed,
        else => p.thinking_body,
    };
    const style = bgMerged(fg, row_bg);

    const number = if (line.kind == .removed) line.old_no else line.new_no;
    if (number) |value| {
        const num = std.fmt.allocPrint(ctx.arena, "{d: >4}", .{value}) catch "    ";
        panel.lineStyledAt(surface, row, num, ctx, 0, bgMerged(p.diff_gutter, row_bg)) catch {};
    }

    const sign: []const u8 = switch (line.kind) {
        .added => "+",
        .removed => "-",
        .modified => "~",
        else => " ",
    };
    panel.lineStyledAt(surface, row, sign, ctx, 4, style) catch {};

    if (state.bracketChar(idx)) |glyph| {
        // Yellow when the active (cursor-selected) comment covers this line, so
        // the user can see what Ctrl+E / Ctrl+D will act on; orange otherwise.
        const base_bracket = if (activeCovers(state, active, idx)) p.diff_bracket_active else p.diff_bracket;
        panel.lineStyledAt(surface, row, glyph, ctx, diff_bracket_col, bgMerged(base_bracket, row_bg)) catch {};
    }

    // A modification renders both sides on one line: common text neutral, the
    // deleted middle red and the inserted middle green (each with its own faint
    // wash) — computed lazily for visible rows only, so it stays cheap.
    if (line.kind == .modified) {
        const d = diff_viewer.inlineDiff(line.old_text, line.new_text);
        const neutral = bgMerged(p.thinking_body, row_bg);
        var remaining_skip = state.h_scroll;
        var col = diff_content_col;
        col = writeDiffSegmentScrolled(surface, ctx, row, col, d.prefix, neutral, &remaining_skip, surface.size.width);
        col = writeDiffSegmentScrolled(surface, ctx, row, col, d.old_mid, p.diff_inline_del, &remaining_skip, surface.size.width);
        col = writeDiffSegmentScrolled(surface, ctx, row, col, d.new_mid, p.diff_inline_add, &remaining_skip, surface.size.width);
        _ = writeDiffSegmentScrolled(surface, ctx, row, col, d.suffix, neutral, &remaining_skip, surface.size.width);
        return;
    }

    const expanded = expandTabs(ctx.arena, line.text) catch line.text;
    const content = sliceFromDisplayCol(expanded, state.h_scroll);
    panel.lineStyledAt(surface, row, content, ctx, diff_content_col, style) catch {};
}

// ---------------------------------------------------------------------------
// Side-by-side rendering (#744)
// ---------------------------------------------------------------------------

/// One styled run of a side-by-side half body.
const DiffSegment = struct {
    text: []const u8,
    style: vaxis.Style,
};

/// Body content of a side-by-side half: nothing (filler), plain text, or
/// pre-styled inline-diff segments.
const DiffHalfBody = union(enum) {
    blank,
    text: []const u8,
    segments: []const DiffSegment,
};

/// Geometry + content of one half of a side-by-side content row. Columns are
/// `origin + [0..sbs_text_col)` for the gutter cells and `origin +
/// [sbs_text_col..width)` for the body.
const DiffHalf = struct {
    origin: u16,
    /// Cells available to this half (an odd spare column goes to the right half).
    width: u16,
    number: ?u32 = null,
    sign: []const u8 = "",
    /// Foreground for the sign cell and plain-text bodies.
    fg: vaxis.Style = .{},
    wash: ?vaxis.Style = null,
    body: DiffHalfBody = .blank,
};

/// Side-by-side content row: the old side renders in the left half, the new
/// side in the right half, and the half without content for this row kind
/// renders as blank filler (`removed` → blank right, `added` → blank left).
/// Headers and meta lines never reach here — `drawDiffRow` draws them
/// full-width in both modes.
fn drawDiffRowHalves(surface: *vxfw.Surface, ctx: vxfw.DrawContext, state: *diff_viewer.State, line: diff_viewer.Line, idx: usize, row: u16, highlighted: bool, active: ?usize, p: *const tui_style.Palette) void {
    const w = surface.size.width;
    const half_w: u16 = @divFloor(w, 2);
    // Selection gray spans the full row; otherwise each half carries its own
    // side's wash and the blank half stays unwashed.
    if (highlighted) panel.fillRow(surface, row, p.selected);
    const sel_bg: ?vaxis.Style = if (highlighted) p.selected else null;

    const bracket = state.bracketChar(idx);
    const bracket_style = bgMerged(if (activeCovers(state, active, idx)) p.diff_bracket_active else p.diff_bracket, sel_bg);

    switch (line.kind) {
        .context => {
            drawDiffHalf(surface, ctx, row, .{
                .origin = 0,
                .width = half_w,
                .number = line.old_no,
                .sign = " ",
                .fg = p.thinking_body,
                .wash = sel_bg,
                .body = .{ .text = line.text },
            }, state.h_scroll, bracket, bracket_style, p);
            drawDiffHalf(surface, ctx, row, .{
                .origin = half_w,
                .width = w -| half_w,
                .number = line.new_no,
                .sign = " ",
                .fg = p.thinking_body,
                .wash = sel_bg,
                .body = .{ .text = line.text },
            }, state.h_scroll, bracket, bracket_style, p);
        },
        .removed => {
            drawDiffHalf(surface, ctx, row, .{
                .origin = 0,
                .width = half_w,
                .number = line.old_no,
                .sign = "-",
                .fg = p.tool_failed,
                .wash = sel_bg orelse p.diff_removed_row,
                .body = .{ .text = line.text },
            }, state.h_scroll, bracket, bracket_style, p);
            drawDiffHalf(surface, ctx, row, .{ .origin = half_w, .width = w -| half_w }, state.h_scroll, bracket, bracket_style, p);
        },
        .added => {
            drawDiffHalf(surface, ctx, row, .{ .origin = 0, .width = half_w }, state.h_scroll, bracket, bracket_style, p);
            drawDiffHalf(surface, ctx, row, .{
                .origin = half_w,
                .width = w -| half_w,
                .number = line.new_no,
                .sign = "+",
                .fg = p.tool,
                .wash = sel_bg orelse p.diff_added_row,
                .body = .{ .text = line.text },
            }, state.h_scroll, bracket, bracket_style, p);
        },
        .modified => {
            const d = diff_viewer.inlineDiff(line.old_text, line.new_text);
            const neutral = bgMerged(p.thinking_body, sel_bg);
            const left_segments = [3]DiffSegment{
                .{ .text = d.prefix, .style = neutral },
                .{ .text = d.old_mid, .style = bgMerged(p.diff_inline_del, sel_bg) },
                .{ .text = d.suffix, .style = neutral },
            };
            const right_segments = [3]DiffSegment{
                .{ .text = d.prefix, .style = neutral },
                .{ .text = d.new_mid, .style = bgMerged(p.diff_inline_add, sel_bg) },
                .{ .text = d.suffix, .style = neutral },
            };
            drawDiffHalf(surface, ctx, row, .{
                .origin = 0,
                .width = half_w,
                .number = line.old_no,
                .sign = "-",
                .fg = p.tool_failed,
                .wash = sel_bg,
                .body = .{ .segments = &left_segments },
            }, state.h_scroll, bracket, bracket_style, p);
            drawDiffHalf(surface, ctx, row, .{
                .origin = half_w,
                .width = w -| half_w,
                .number = line.new_no,
                .sign = "+",
                .fg = p.tool,
                .wash = sel_bg,
                .body = .{ .segments = &right_segments },
            }, state.h_scroll, bracket, bracket_style, p);
        },
        .file_header, .hunk_header, .meta => {
            // drawDiffRow dispatches these full-width before reaching here.
            unreachable;
        },
    }
}

/// Render one half of a side-by-side content row: wash, 3-column gutter number,
/// sign, comment bracket, then the body — plain text sliced by `h_scroll` and
/// capped to the half, or inline-diff segments clipped at the half boundary so
/// neither half bleeds into the other.
fn drawDiffHalf(
    surface: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    row: u16,
    half: DiffHalf,
    h_scroll: u16,
    bracket: ?[]const u8,
    bracket_style: vaxis.Style,
    p: *const tui_style.Palette,
) void {
    if (row >= surface.size.height or half.origin >= surface.size.width) return;
    if (half.wash) |bg| {
        var col: u16 = half.origin;
        const end: u16 = @min(half.origin +| half.width, surface.size.width);
        while (col < end) : (col += 1) {
            surface.writeCell(col, row, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = bg });
        }
    }
    if (half.number) |value| {
        // The gutter is exactly 3 columns; clamp so a 4+ digit line number
        // cannot spill into the sign/bracket/body cells (#763).
        const shown: u32 = @min(value, @as(u32, 999));
        const num = std.fmt.allocPrint(ctx.arena, "{d: >3}", .{shown}) catch "   ";
        panel.lineStyledAt(surface, row, num, ctx, half.origin, bgMerged(p.diff_gutter, half.wash)) catch {};
    }
    if (half.sign.len > 0) {
        panel.lineStyledAt(surface, row, half.sign, ctx, half.origin +| sbs_sign_col, bgMerged(half.fg, half.wash)) catch {};
    }
    if (bracket) |glyph| {
        panel.lineStyledAt(surface, row, glyph, ctx, half.origin +| sbs_bracket_col, bracket_style) catch {};
    }

    const text_col: u16 = half.origin +| sbs_text_col;
    if (text_col >= surface.size.width) return;
    switch (half.body) {
        .blank => {},
        .text => |raw| {
            const expanded = expandTabs(ctx.arena, raw) catch raw;
            const body_width: u16 = half.width -| sbs_text_col;
            const content = sliceFromDisplayColRange(expanded, h_scroll, body_width);
            panel.lineStyledAt(surface, row, content, ctx, text_col, bgMerged(half.fg, half.wash)) catch {};
        },
        .segments => |segments| {
            const max_col: u16 = @min(half.origin +| half.width, surface.size.width);
            var remaining_skip = h_scroll;
            var col = text_col;
            for (segments) |segment| {
                col = writeDiffSegmentScrolled(surface, ctx, row, col, segment.text, segment.style, &remaining_skip, max_col);
            }
        },
    }
}

/// The subslice of `text` covering display columns `[start_col, start_col +
/// width)`. Extends `sliceFromDisplayCol` with an end bound so side-by-side
/// halves never render past their own boundary; a grapheme straddling either
/// bound is dropped.
fn sliceFromDisplayColRange(text: []const u8, start_col: u16, width: u16) []const u8 {
    if (text.len == 0 or width == 0) return "";
    const end_col: u32 = @as(u32, start_col) + width;
    var col: u32 = 0;
    var byte_idx: usize = 0;
    var start_idx: ?usize = null;
    var end_idx: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const w: u32 = @intCast(text_fit.measure(bytes));
        if (start_idx == null) {
            // Skip up to `start_col`; a straddling grapheme is dropped, matching
            // `sliceFromDisplayCol`.
            if (col < start_col) {
                col += w;
                byte_idx += bytes.len;
                continue;
            }
            start_idx = byte_idx;
        }
        if (col + w > end_col) break;
        col += w;
        byte_idx += bytes.len;
        end_idx = byte_idx;
    }
    const from = start_idx orelse return "";
    if (end_idx <= from) return "";
    return text[from..end_idx];
}

fn sliceFromDisplayCol(text: []const u8, start_col: u16) []const u8 {
    if (start_col == 0 or text.len == 0) return text;
    var col: u16 = 0;
    var byte_idx: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        if (col >= start_col) break;
        const bytes = grapheme.bytes(text);
        const w = text_fit.measure(bytes);
        col +|= w;
        byte_idx += bytes.len;
    }
    return text[byte_idx..];
}

/// Render a hunk header (`@@ -a,b +c,d @@`) with the `-` (deletion) range in red
/// and the `+` (addition) range in green; the `@@` markers stay dim. An empty
/// side (`-0,0` on a new file, `+0,0` on a deleted one) is dropped — a red
/// `-0,0` reads like a bug.
fn drawHunkHeader(surface: *vxfw.Surface, ctx: vxfw.DrawContext, text: []const u8, row: u16, highlighted: bool, p: *const tui_style.Palette) void {
    const bg: ?vaxis.Style = if (highlighted) p.selected else null;
    var col: u16 = 1;
    var wrote = false;
    var it = std.mem.splitScalar(u8, text, ' ');
    while (it.next()) |token| {
        if (token.len == 0) continue;
        if (std.mem.eql(u8, token, "-0,0") or std.mem.eql(u8, token, "+0,0")) continue;
        if (wrote) col = writeDiffSegment(surface, ctx, row, col, " ", bgMerged(p.diff_hunk, bg));
        wrote = true;
        const seg_style = switch (token[0]) {
            '-' => p.tool_failed,
            '+' => p.tool,
            else => p.diff_hunk,
        };
        col = writeDiffSegment(surface, ctx, row, col, token, bgMerged(seg_style, bg));
    }
}

/// Copy `style` with `source`'s background merged in (when present).
fn bgMerged(style: vaxis.Style, source: ?vaxis.Style) vaxis.Style {
    var merged = style;
    if (source) |s| merged.bg = s.bg;
    return merged;
}

/// Write one styled segment of an inline-diff line starting at `col`, expanding
/// tabs, and return the next free column. Stops at the surface edge.
fn writeDiffSegment(surface: *vxfw.Surface, ctx: vxfw.DrawContext, row: u16, col: u16, text: []const u8, style: vaxis.Style) u16 {
    var zero: u16 = 0;
    return writeDiffSegmentScrolled(surface, ctx, row, col, text, style, &zero, surface.size.width);
}

/// Write one styled segment starting at `col`, skipping `remaining_skip`
/// display columns of h-scroll, expanding tabs, and returning the next free
/// column. Stops before `max_col` (exclusive) — the surface edge in unified
/// mode, a half boundary in side-by-side mode — so a half never bleeds into
/// its neighbor.
fn writeDiffSegmentScrolled(
    surface: *vxfw.Surface,
    ctx: vxfw.DrawContext,
    row: u16,
    col: u16,
    text: []const u8,
    style: vaxis.Style,
    remaining_skip: *u16,
    max_col: u16,
) u16 {
    if (text.len == 0) return col;
    const expanded = expandTabs(ctx.arena, text) catch text;
    var c = col;
    var iter = ctx.graphemeIterator(expanded);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(expanded);
        const width: u8 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (remaining_skip.* > 0) {
            remaining_skip.* -|= width;
            continue;
        }
        if (c + width > max_col) return c;
        surface.writeCell(c, row, .{ .char = .{ .grapheme = bytes, .width = width }, .style = style });
        c += width;
    }
    return c;
}

/// True when the active comment exists and covers `idx`.
fn activeCovers(state: *diff_viewer.State, active: ?usize, idx: usize) bool {
    const active_index = active orelse return false;
    const comment = state.comments.items[active_index];
    return idx >= comment.row_start and idx <= comment.row_end;
}

/// Inline preview row beneath a commented range: the bracket's `└` foot plus a
/// 💬 and the comment text. The active comment renders yellow with a 💬 marker.
/// The row spans the full width in both modes; in side-by-side the foot shifts
/// left to stay aligned with the halves' comment-bracket column.
fn drawCommentPreview(surface: *vxfw.Surface, ctx: vxfw.DrawContext, state: *diff_viewer.State, comment_index: usize, row: u16, active: bool, p: *const tui_style.Palette, side_by_side: bool) void {
    const comment = state.comments.items[comment_index];
    const bracket_style = if (active) p.diff_bracket_active else p.diff_bracket;
    const bracket_col: u16 = if (side_by_side) sbs_bracket_col else diff_bracket_col;
    const text_col: u16 = if (side_by_side) sbs_text_col else diff_content_col;
    panel.lineStyledAt(surface, row, "└", ctx, bracket_col, bracket_style) catch {};
    const marker: []const u8 = if (active) "  💬 " else "💬 ";
    const text = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ marker, comment.text }) catch comment.text;
    const text_style = if (active) p.diff_comment_active else p.diff_comment;
    panel.lineStyledAt(surface, row, text, ctx, text_col, text_style) catch {};
}

fn mergedDiffStyle(style: vaxis.Style, highlighted: bool, p: *const tui_style.Palette) vaxis.Style {
    return tui_style.onSelectionBg(style, highlighted, p);
}

/// Expand tabs to four spaces so diff content lines up in the fixed-width body.
/// Returns the input unchanged when it has no tabs.
fn expandTabs(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return text;
    var list: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (c == '\t') {
            try list.appendSlice(arena, "    ");
        } else {
            try list.append(arena, c);
        }
    }
    return list.items;
}

pub const DiffCommentEditor = struct {
    state: *diff_viewer.State,
    comment_input: *vxfw.TextField,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *DiffCommentEditor) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *DiffCommentEditor = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const state = self.state;
        const comment_input = self.comment_input;
        const label = state.rangeLabel(ctx.arena, state.comment_anchor) catch "comment";
        const max_w = ctx.max.width orelse ctx.min.width;
        const inner_w: u16 = max_w -| 2;
        var input_box: vxfw.SizedBox = .{ .child = comment_input.widget(), .size = .{ .width = inner_w, .height = 1 } };
        var border: vxfw.Border = .{
            .child = input_box.widget(),
            .style = p.border_label,
            .labels = &.{.{ .text = label, .alignment = .top_left }},
        };
        const border_surface = try border.widget().draw(ctx);

        const hint_text_str = "^S save · Esc cancel";
        var hint_text: vxfw.Text = .{
            .text = hint_text_str,
            .softwrap = false,
            .overflow = .ellipsis,
            .width_basis = .longest_line,
            .style = p.thinking_body,
        };
        const hint_surf = try hint_text.widget().draw(ctx.withConstraints(.{ .width = 0, .height = 1 }, .{ .width = max_w -| 2, .height = 1 }));

        var child_count: usize = 1;
        if (hint_surf.size.width > 0) child_count += 1;
        const children = try ctx.arena.alloc(vxfw.SubSurface, child_count);
        children[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = border_surface,
            .z_index = 0,
        };
        if (hint_surf.size.width > 0) {
            const hint_origin_col = (max_w -| 2) -| hint_surf.size.width;
            children[1] = .{
                .origin = .{ .row = 0, .col = hint_origin_col },
                .surface = hint_surf,
                .z_index = 1,
            };
        }

        return vxfw.Surface{
            .size = border_surface.size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

/// Centered file-search popup: a bordered box with a real search text field
/// (`palette_input`) on top and the filtered file list below — same shape as the
/// resume/command pickers, rather than stuffing the query into the border label.
pub const DiffSearchWidget = struct {
    state: *diff_viewer.State,
    palette_input: *vxfw.TextField,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *DiffSearchWidget) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *DiffSearchWidget = @ptrCast(@alignCast(ptr));
        var list: DiffSearchList = .{ .state = self.state, .palette = self.palette };
        var chrome: overlay.SearchableOverlayChrome = .{
            .label = "Jump to file",
            .width = ctx.max.width orelse 80,
            .height = ctx.max.height orelse 24,
            .full_panel = false,
            .palette_input = self.palette_input,
            .fill_background = true,
            .palette = self.palette,
            .content = list.widget(),
        };
        return chrome.widget().draw(ctx);
    }
};

const DiffSearchList = struct {
    state: *diff_viewer.State,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    fn widget(self: *DiffSearchList) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *DiffSearchList = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const state = self.state;
        const iw: u16 = ctx.max.width orelse 0;
        const ih: u16 = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = iw, .height = ih });
        if (iw == 0 or ih == 0) return surface;

        // Filtered file list (drawn straight onto the base buffer).
        const matches = state.search_matches.items;
        const files = state.files.items;
        if (matches.len == 0) {
            panel.lineAt(&surface, 0, "No matching files", ctx, false, 0, p) catch {};
            return surface;
        }
        const count: u32 = @intCast(matches.len);
        const viewport = panel.ViewportWindow.compute(state.search_sel, count, ih);
        var r: u16 = 0;
        while (r < viewport.visible_height and viewport.start_index + r < count) : (r += 1) {
            const index = viewport.start_index + r;
            const selected = index == state.search_sel;
            const text = std.fmt.allocPrint(ctx.arena, "  {s}", .{files[matches[index]].path}) catch files[matches[index]].path;
            panel.lineAt(&surface, r, text, ctx, selected, 0, p) catch {};
        }
        return surface;
    }
};

test "expandTabs expands tabs to four spaces and passes plain text through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const plain = "no tabs here";
    try std.testing.expectEqualStrings(plain, try expandTabs(arena.allocator(), plain));

    const expanded = try expandTabs(arena.allocator(), "\tindented\ttail");
    try std.testing.expectEqualStrings("    indented    tail", expanded);
}

test "DiffBodyWidget wraps long lines when wrap is enabled and h_scrolls modified rows" {
    const gpa = std.testing.allocator;
    var state: diff_viewer.State = .{};
    defer state.deinit(gpa);

    try state.lines.append(gpa, .{
        .kind = .modified,
        .text = "abcdefghij1234567890",
        .old_text = "abcdefghijOLD",
        .new_text = "abcdefghijNEW",
    });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 16, .height = 4 },
        .max = .{ .width = 16, .height = 4 },
        .cell_size = .{ .width = 1, .height = 1 },
    };

    // With wrap=false and h_scroll=10, .modified skips "abcdefghij" and renders "OLDNEW".
    state.h_scroll = 10;
    var body: DiffBodyWidget = .{ .state = &state };
    const surf_hscroll = try body.widget().draw(ctx);
    try std.testing.expectEqualStrings("O", surf_hscroll.readCell(diff_content_col, 0).char.grapheme);

    // With wrap=true, 16-col width (10 content cols) wraps 16 chars across 2 rows:
    // row 0 = "abcdefghij", row 1 = "OLDNEW".
    state.toggleWrap();
    try std.testing.expect(state.wrap);
    try std.testing.expectEqual(@as(u16, 0), state.h_scroll);
    const surf_wrap = try body.widget().draw(ctx);
    try std.testing.expectEqualStrings("a", surf_wrap.readCell(diff_content_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("O", surf_wrap.readCell(diff_content_col, 1).char.grapheme);
    try std.testing.expectEqualStrings("N", surf_wrap.readCell(diff_content_col + 3, 1).char.grapheme);
}

const sbs_test_width: u16 = 40;
const sbs_test_half: u16 = 20;

fn sbsTestContext(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{ .width = sbs_test_width, .height = 3 },
        .max = .{ .width = sbs_test_width, .height = 3 },
        .cell_size = .{ .width = 1, .height = 1 },
    };
}

test "DiffBodyWidget side-by-side renders old and new halves of a modified row" {
    const gpa = std.testing.allocator;
    var state: diff_viewer.State = .{};
    defer state.deinit(gpa);

    try state.lines.append(gpa, .{
        .kind = .modified,
        .text = "const b = 3;",
        .old_text = "const b = 2;",
        .new_text = "const b = 3;",
        .old_no = 2,
        .new_no = 2,
    });
    state.view = .side_by_side;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var body: DiffBodyWidget = .{ .state = &state };
    const surf = try body.widget().draw(sbsTestContext(arena.allocator()));

    // Left half: 3-col old number, '-' sign, old text ("const b = 2;") with the
    // deleted middle highlighted; right half: '+' sign, new text with the
    // inserted middle highlighted.
    try std.testing.expectEqualStrings("2", surf.readCell(2, 0).char.grapheme);
    try std.testing.expectEqualStrings("-", surf.readCell(sbs_sign_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("c", surf.readCell(sbs_text_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("2", surf.readCell(sbs_text_col + 10, 0).char.grapheme);
    try std.testing.expectEqualStrings(";", surf.readCell(sbs_text_col + 11, 0).char.grapheme);
    // The cursor sits on row 0, so the inline-diff styles merge with the
    // selection background rather than the palette defaults.
    const p = tui_style.default_palette;
    try std.testing.expectEqual(bgMerged(p.diff_inline_del, p.selected), surf.readCell(sbs_text_col + 10, 0).style);

    const right: u16 = sbs_test_half + sbs_text_col;
    try std.testing.expectEqualStrings("2", surf.readCell(sbs_test_half + 2, 0).char.grapheme);
    try std.testing.expectEqualStrings("+", surf.readCell(sbs_test_half + sbs_sign_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("c", surf.readCell(right, 0).char.grapheme);
    try std.testing.expectEqualStrings("3", surf.readCell(right + 10, 0).char.grapheme);
    try std.testing.expectEqualStrings(";", surf.readCell(right + 11, 0).char.grapheme);
    try std.testing.expectEqual(bgMerged(p.diff_inline_add, p.selected), surf.readCell(right + 10, 0).style);

    // h-scroll applies per half: skipping the 10-col common prefix leaves "2;"
    // on the left and "3;" on the right, both starting at their half's text col.
    state.h_scroll = 10;
    const surf_h = try body.widget().draw(sbsTestContext(arena.allocator()));
    try std.testing.expectEqualStrings("2", surf_h.readCell(sbs_text_col, 0).char.grapheme);
    try std.testing.expectEqualStrings(";", surf_h.readCell(sbs_text_col + 1, 0).char.grapheme);
    try std.testing.expectEqualStrings("3", surf_h.readCell(right, 0).char.grapheme);
    try std.testing.expectEqualStrings(";", surf_h.readCell(right + 1, 0).char.grapheme);

    // Wrap never applies in side-by-side: the row stays single-row even with
    // wrap enabled (nothing renders on row 1).
    state.wrap = true;
    state.h_scroll = 0;
    const surf_nowrap = try body.widget().draw(sbsTestContext(arena.allocator()));
    try std.testing.expectEqualStrings("c", surf_nowrap.readCell(sbs_text_col, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surf_nowrap.readCell(sbs_text_col, 1).char.grapheme);
}

test "DiffBodyWidget side-by-side renders removed with blank filler on the right" {
    const gpa = std.testing.allocator;
    var state: diff_viewer.State = .{};
    defer state.deinit(gpa);

    // A context row first keeps the cursor's selection wash on row 0 so the
    // removed/added rows below render with their own palette washes.
    try state.lines.append(gpa, .{ .kind = .context, .text = "keep", .old_no = 6, .new_no = 6 });
    try state.lines.append(gpa, .{ .kind = .removed, .text = "old line", .old_no = 7 });
    try state.lines.append(gpa, .{ .kind = .added, .text = "new line", .new_no = 9 });
    state.view = .side_by_side;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var body: DiffBodyWidget = .{ .state = &state };
    const p = tui_style.default_palette;
    const surf = try body.widget().draw(sbsTestContext(arena.allocator()));

    // The cursor row's selection gray spans both halves (blank tail cell of the
    // right half).
    try std.testing.expectEqual(
        p.selected,
        surf.readCell(sbs_test_half + sbs_text_col + 10, 0).style,
    );

    // Removed row (row 1): old number + '-' + text on the left with the removed
    // wash; the right half is untouched filler (default space cells).
    try std.testing.expectEqualStrings("7", surf.readCell(2, 1).char.grapheme);
    try std.testing.expectEqualStrings("-", surf.readCell(sbs_sign_col, 1).char.grapheme);
    try std.testing.expectEqualStrings("o", surf.readCell(sbs_text_col, 1).char.grapheme);
    try std.testing.expectEqual(
        bgMerged(p.diff_gutter, p.diff_removed_row),
        surf.readCell(0, 1).style,
    );
    try std.testing.expectEqualStrings(" ", surf.readCell(sbs_test_half + sbs_text_col, 1).char.grapheme);
    try std.testing.expectEqual(
        @as(vaxis.Style, .{}),
        surf.readCell(sbs_test_half + sbs_text_col, 1).style,
    );

    // Added row (row 2): the left half is the blank filler; '+' + text on the
    // right with the added wash.
    try std.testing.expectEqualStrings(" ", surf.readCell(sbs_sign_col, 2).char.grapheme);
    try std.testing.expectEqualStrings(" ", surf.readCell(sbs_text_col, 2).char.grapheme);
    try std.testing.expectEqualStrings("9", surf.readCell(sbs_test_half + 2, 2).char.grapheme);
    try std.testing.expectEqualStrings("+", surf.readCell(sbs_test_half + sbs_sign_col, 2).char.grapheme);
    try std.testing.expectEqualStrings("n", surf.readCell(sbs_test_half + sbs_text_col, 2).char.grapheme);
    try std.testing.expectEqual(
        bgMerged(p.diff_gutter, p.diff_added_row),
        surf.readCell(sbs_test_half, 2).style,
    );
}

test "DiffBodyWidget auto picks unified below the threshold and side-by-side above it" {
    const gpa = std.testing.allocator;
    var state: diff_viewer.State = .{};
    defer state.deinit(gpa);

    try state.lines.append(gpa, .{
        .kind = .modified,
        .text = "const b = 3;",
        .old_text = "const b = 2;",
        .new_text = "const b = 3;",
        .old_no = 2,
        .new_no = 2,
    });
    // view stays .auto.

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var body: DiffBodyWidget = .{ .state = &state };

    // Below the threshold (content width 34 < 120) auto renders the unified
    // layout unchanged: 4-col number, '~' sign at col 4, and the modified
    // line's prefix + old mid + new mid + suffix laid out consecutively.
    const narrow_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = sbs_test_width, .height = 1 },
        .max = .{ .width = sbs_test_width, .height = 1 },
        .cell_size = .{ .width = 1, .height = 1 },
    };
    const unified = try body.widget().draw(narrow_ctx);
    try std.testing.expectEqualStrings("2", unified.readCell(3, 0).char.grapheme);
    try std.testing.expectEqualStrings("~", unified.readCell(4, 0).char.grapheme);
    try std.testing.expectEqualStrings("c", unified.readCell(diff_content_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("2", unified.readCell(diff_content_col + 10, 0).char.grapheme);
    try std.testing.expectEqualStrings("3", unified.readCell(diff_content_col + 11, 0).char.grapheme);

    // Above the threshold (content width 124 >= 120) auto switches to the
    // side-by-side layout: '-' at the left half's sign column.
    const wide_width: u16 = 130;
    const wide_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = wide_width, .height = 1 },
        .max = .{ .width = wide_width, .height = 1 },
        .cell_size = .{ .width = 1, .height = 1 },
    };
    const split = try body.widget().draw(wide_ctx);
    try std.testing.expectEqualStrings("-", split.readCell(sbs_sign_col, 0).char.grapheme);
    try std.testing.expectEqualStrings("+", split.readCell(wide_width / 2 + sbs_sign_col, 0).char.grapheme);
}
