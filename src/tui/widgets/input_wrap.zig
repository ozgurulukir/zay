//! Word-wrap math for the command input box (split from `widgets/input.zig`,
//! issue #742). Pure cursor/row computation and the wrapped draw loop shared
//! by `CommandInputText` and `InputWidget`; no widget state lives here.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const text_fit = @import("../text_fit.zig");

pub const VerticalMove = enum { up, down };

/// Byte offset where the given visual (wrapped) row begins. Mirrors the
/// wrapping rules in `wrappedPosition`/`drawInputWrapped` so navigation lands
/// the cursor exactly where the text is drawn. Returns `text.len` when the row
/// is past the end.
pub fn visualRowStart(text: []const u8, target_row: u16, width: u16) usize {
    if (target_row == 0 or width == 0) return 0;
    var row: u16 = 0;
    var col: u16 = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\n') {
            row += 1;
            index += 1;
            if (row == target_row) return index;
            col = 0;
            continue;
        }

        const spaces_start = index;
        while (index < text.len and wrapSpace(text[index])) index += 1;
        const spaces = text[spaces_start..index];
        const word_start = index;
        while (index < text.len and text[index] != '\n' and !wrapSpace(text[index])) index += 1;
        const word = text[word_start..index];
        if (word.len == 0) {
            if (advanceRowStart(spaces, spaces_start, &row, &col, width, target_row)) |off| return off;
            continue;
        }

        const spaces_width = gw(spaces);
        const word_width = gw(word);
        if (col > 0) {
            if (col +| spaces_width +| word_width > width) {
                row +|= 1;
                col = 0;
                if (row == target_row) return word_start;
            } else {
                col = @min(width, col +| spaces_width);
            }
        }
        if (advanceRowStart(word, word_start, &row, &col, width, target_row)) |off| return off;
    }
    return text.len;
}

/// Walks a run grapheme-by-grapheme, soft-wrapping like the renderer. Returns
/// the absolute byte offset of the grapheme that opens `target_row`, or null if
/// the run does not reach it. `base` is the run's offset within the full text.
pub fn advanceRowStart(text: []const u8, base: usize, row: *u16, col: *u16, width: u16, target_row: u16) ?usize {
    var iter = vaxis.unicode.graphemeIterator(text);
    var local: usize = 0;
    while (iter.next()) |grapheme| {
        const cell_width = gw(grapheme.bytes(text));
        if (cell_width == 0) {
            local += grapheme.len;
            continue;
        }
        if (col.* +| cell_width > width) {
            row.* +|= 1;
            col.* = 0;
            if (row.* == target_row) return base + local;
        }
        col.* = @min(width, col.* +| cell_width);
        local += grapheme.len;
    }
    return null;
}

/// Byte offset within a single visual row `[row_start, row_end)` whose column is
/// the largest not exceeding `desired_col` — i.e. where a vertical move lands.
pub fn byteAtVisualColumn(text: []const u8, row_start: usize, row_end: usize, desired_col: u16) usize {
    const slice = text[row_start..row_end];
    var iter = vaxis.unicode.graphemeIterator(slice);
    var offset: usize = row_start;
    var col: u16 = 0;
    while (iter.next()) |grapheme| {
        const cell_width = gw(grapheme.bytes(slice));
        if (col + cell_width > desired_col) break;
        col += cell_width;
        offset += grapheme.len;
    }
    return offset;
}

pub fn firstVisibleLine(cursor_line: u16, total: u16, visible: u16) u16 {
    if (visible == 0 or total <= visible) return 0;
    if (cursor_line < visible) return 0;
    return @min(cursor_line - visible + 1, total - visible);
}

pub const WrappedTextPosition = struct {
    row: u16,
    col: u16,
};

/// Memoized wrap result for one frame. The input buffer is not mutated between
/// the geometry, layout, and draw passes of a single frame, so all of them can
/// share one `wrappedPosition` scan instead of re-segmenting the whole buffer
/// 6-7 times (the multi-hundred-KB paste case from #655).
pub const WrapCache = struct {
    text: []const u8,
    width: u16,
    cursor: usize,
    pos: WrappedTextPosition,
    rows: u16,
};

pub const WrappedInputDraw = struct {
    first_visible: u16,
    height: u16,
    width: u16,
};

/// Cell width of a string under the unicode width method — routed through the
/// shared `text_fit.measure` so the input editor and the transcript renderer
/// share one measurement path (issue #741).
pub fn gw(s: []const u8) u16 {
    return text_fit.measure(s);
}

pub fn wrappedTextRows(ctx: vxfw.DrawContext, text: []const u8, width: u16) u16 {
    _ = ctx;
    // Saturate: `wrappedPosition` clamps `row` at `maxInt(u16)`, so the
    // non-saturating `+ 1` would panic on buffers that reach the clamp.
    return wrappedPosition(text, text.len, width).row +| 1;
}

pub fn wrappedTextPositionAt(ctx: vxfw.DrawContext, text: []const u8, cursor: usize, width: u16) WrappedTextPosition {
    _ = ctx;
    return wrappedPosition(text, cursor, width);
}

/// Maps a byte offset to its visual (row, col) under word-wrapping at `width`.
/// Context-free so cursor navigation can reuse the renderer's exact layout.
pub fn wrappedPosition(text: []const u8, cursor: usize, width: u16) WrappedTextPosition {
    if (width == 0) return .{ .row = 0, .col = 0 };

    var row: u16 = 0;
    var col: u16 = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (cursor <= index) return .{ .row = row, .col = col };
        if (text[index] == '\n') {
            row +|= 1;
            col = 0;
            index += 1;
            continue;
        }

        const spaces_start = index;
        while (index < text.len and wrapSpace(text[index])) index += 1;
        if (cursor <= index) return advancePosition(text[spaces_start..cursor], row, col, width);

        const spaces = text[spaces_start..index];
        const word_start = index;
        while (index < text.len and text[index] != '\n' and !wrapSpace(text[index])) index += 1;
        const word = text[word_start..index];
        if (word.len == 0) {
            const pos = advancePosition(spaces, row, col, width);
            row = pos.row;
            col = pos.col;
            continue;
        }

        const spaces_width = gw(spaces);
        const word_width = gw(word);
        if (col > 0) {
            if (col +| spaces_width +| word_width > width) {
                row +|= 1;
                col = 0;
            } else {
                col = @min(width, col +| spaces_width);
            }
        }
        if (cursor <= index) return advancePosition(text[word_start..cursor], row, col, width);

        const pos = advancePosition(word, row, col, width);
        row = pos.row;
        col = pos.col;
    }
    return .{ .row = row, .col = col };
}

pub fn advancePosition(text: []const u8, row_start: u16, col_start: u16, width: u16) WrappedTextPosition {
    var row = row_start;
    var col = col_start;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const cell_width = gw(grapheme.bytes(text));
        if (cell_width == 0) continue;
        if (col +| cell_width > width) {
            row +|= 1;
            col = 0;
        }
        col = @min(width, col +| cell_width);
    }
    return .{ .row = row, .col = col };
}

pub fn drawInputWrapped(surface: *vxfw.Surface, ctx: vxfw.DrawContext, text: []const u8, draw: WrappedInputDraw) void {
    if (draw.width == 0) return;

    var row: u16 = 0;
    var col: u16 = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\n') {
            row +|= 1;
            col = 0;
            index += 1;
            continue;
        }

        const spaces_start = index;
        while (index < text.len and wrapSpace(text[index])) index += 1;
        const spaces = text[spaces_start..index];

        const word_start = index;
        while (index < text.len and text[index] != '\n' and !wrapSpace(text[index])) index += 1;
        const word = text[word_start..index];
        if (word.len == 0) {
            drawRunWrapped(surface, ctx, spaces, draw, &row, &col);
            continue;
        }

        const spaces_width: u16 = @intCast(@min(ctx.stringWidth(spaces), std.math.maxInt(u16)));
        const word_width: u16 = @intCast(@min(ctx.stringWidth(word), std.math.maxInt(u16)));
        if (col > 0) {
            if (col +| spaces_width +| word_width > draw.width) {
                row +|= 1;
                col = 0;
            } else {
                drawRunWrapped(surface, ctx, spaces, draw, &row, &col);
            }
        }
        drawRunWrapped(surface, ctx, word, draw, &row, &col);
    }
}

pub fn drawRunWrapped(surface: *vxfw.Surface, ctx: vxfw.DrawContext, text: []const u8, draw: WrappedInputDraw, row: *u16, col: *u16) void {
    var iter = ctx.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const cell_width: u16 = @intCast(@min(ctx.stringWidth(bytes), std.math.maxInt(u16)));
        if (cell_width == 0) continue;
        if (col.* +| cell_width > draw.width) {
            row.* +|= 1;
            col.* = 0;
        }
        if (row.* >= draw.first_visible) {
            const visible_row = row.* - draw.first_visible;
            if (visible_row >= draw.height) break;
            surface.writeCell(col.*, visible_row, .{ .char = .{ .grapheme = bytes, .width = @intCast(cell_width) } });
        }
        col.* = @min(draw.width, col.* + cell_width);
    }
}

fn wrapSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}
