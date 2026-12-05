//! Splash-screen rendering (split from `message.zig`, issue #742): the
//! intro black-hole art, connect hint, and their viewport centering.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const message_mod = @import("message.zig");
const message_draw = @import("message_draw.zig");
const blackhole = @import("../blackhole.zig");
const tui_style = @import("../style.zig");

const MessageWidget = message_mod.MessageWidget;
const ConversationLayout = message_mod.ConversationLayout;

pub const logo_connect_text = "/connect to begin building";

pub fn drawIntro(self: *MessageWidget, surface: *vxfw.Surface, frame_index: u16, row: *u16, ctx: vxfw.DrawContext) void {
    const row_start = row.*;
    if (self.splash_suppressed) {
        // Typing yields the splash: same row budget, blank card.
        row.* = row_start + blackhole.intro_block_rows;
        return;
    }
    // Splash-only state centers the block in the viewport; otherwise it
    // hugs the top like every other message.
    const block_row = if (self.splash_fills_viewport)
        (surface.size.height -| blackhole.intro_block_rows) / 2
    else
        row_start;
    drawBlackhole(self, surface, frame_index, block_row);
    drawConnectHint(self, surface, block_row + blackhole.rows, ctx);
    row.* = row_start + blackhole.intro_block_rows;
}

pub fn drawBlackhole(self: *MessageWidget, surface: *vxfw.Surface, frame_index: u16, row_start: u16) void {
    const data = blackhole.frame(frame_index);
    var row = row_start;
    var iter = std.mem.splitScalar(u8, data, '\n');
    while (iter.next()) |line| : (row += 1) {
        writeBlackholeLine(self, surface, line, row);
    }
}

pub fn drawConnectHint(self: *MessageWidget, surface: *vxfw.Surface, row: u16, ctx: vxfw.DrawContext) void {
    if (self.has_model_configured) return;
    const hint_width: u16 = @intCast(ctx.stringWidth(logo_connect_text));
    const content_width = ConversationLayout.contentWidth(surface.size.width, self.presentation.max_content_width);
    const col_start = ConversationLayout.left + (content_width -| hint_width) / 2;
    if (col_start >= surface.size.width -| ConversationLayout.right) return;
    writeLogoLine(self, surface, logo_connect_text, row, col_start, ctx);
}

// Frames are single-width ASCII, so we walk bytes directly (no grapheme
// segmentation) and slice glyph bytes out of the static frame data — those
// slices outlive the render, so the cells need no allocation. Void bytes
// are skipped entirely, leaving the terminal background as empty space.
pub fn writeBlackholeLine(self: *MessageWidget, surface: *vxfw.Surface, line: []const u8, row: u16) void {
    if (row >= surface.size.height) return;
    const p = self.palette;
    var col = ConversationLayout.left + (ConversationLayout.contentWidth(surface.size.width, self.presentation.max_content_width) -| blackhole.cols) / 2;
    const col_limit = surface.size.width -| ConversationLayout.right;
    for (line, 0..) |byte, i| {
        if (col >= col_limit) return;
        // The hot `*` accent follows the theme; the rest of the brightness
        // ramp stays artistically fixed so the accretion-disk shape is kept.
        // Under NO_COLOR (`intro_accent.fg != .rgb`), render monochrome
        // attributes without touching `.fg.rgb` or raw RGB literals.
        switch (p.intro_accent.fg) {
            .rgb => |accent_rgb| {
                const rgb: ?blackhole.Rgb = if (byte == '*') accent_rgb else blackhole.colorAt(byte);
                if (rgb) |rgb_val| {
                    message_draw.writeCellOnCard(surface, col, row, .{
                        .char = .{ .grapheme = line[i .. i + 1], .width = 1 },
                        .style = .{ .fg = .{ .rgb = rgb_val } },
                    });
                }
            },
            else => {
                if (byte == '*' or blackhole.colorAt(byte) != null) {
                    message_draw.writeCellOnCard(surface, col, row, .{
                        .char = .{ .grapheme = line[i .. i + 1], .width = 1 },
                        .style = if (byte == '*') p.intro_accent else p.muted,
                    });
                }
            },
        }
        col += 1;
    }
}

pub fn writeLogoLine(self: *MessageWidget, surface: *vxfw.Surface, line: []const u8, row: u16, col_start: u16, ctx: vxfw.DrawContext) void {
    if (row >= surface.size.height) return;
    const p = self.palette;
    var col = col_start;
    const col_limit = surface.size.width -| ConversationLayout.right;
    var iter = ctx.graphemeIterator(line);
    while (iter.next()) |grapheme| {
        if (col >= col_limit) return;
        const bytes = grapheme.bytes(line);
        const width: u16 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        if (col + width > col_limit) return;
        message_draw.writeCellOnCard(surface, col, row, .{
            .char = .{ .grapheme = bytes, .width = @intCast(width) },
            .style = p.intro_accent,
        });
        col += width;
    }
}
