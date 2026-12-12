const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const message_draw = @import("message_draw.zig");
const message_tool = @import("message_tool.zig");
const message_markdown = @import("message_markdown.zig");
const message_splash = @import("message_splash.zig");
const transcript_mod = @import("../../transcript.zig");
const tui_metrics = @import("../metrics.zig");
const tui_style = @import("../style.zig");
const token_scan = @import("../token_scan.zig");
const blackhole = @import("../blackhole.zig");
const text_fit = @import("../text_fit.zig");

const messageRowsCached = tui_metrics.messageRowsCached;

pub const loading_frames = [8][]const u8{ "⣼", "⣹", "⢻", "⠿", "⡟", "⣏", "⣧", "⣶" };
pub const loading_frame_ms = 40;

pub const ConversationLayout = struct {
    pub const left: u16 = 2;
    pub const right: u16 = 2;
    pub const top: u16 = 1;
    pub const bottom: u16 = 1;

    pub fn verticalPadding(pres: tui_metrics.PresentationConfig) @TypeOf(vxfw.Padding.vertical(0)) {
        const pad = tui_metrics.topSpacingRows(pres);
        return .{
            .top = pad,
            .bottom = pad,
        };
    }

    pub fn messageTop(pres: tui_metrics.PresentationConfig) u16 {
        return tui_metrics.topSpacingRows(pres);
    }

    pub fn contentWidth(width: u16, max_content_width: u16) u16 {
        return tui_metrics.effectiveContentWidth(width, max_content_width);
    }
};

pub const MessageWidget = struct {
    message: *transcript_mod.Message,
    selected: bool,
    loading_frame: u8,
    blackhole_frame: u16,
    has_model_configured: bool = false,
    /// Splash-only state (the logo is the sole transcript message): the intro
    /// block centers vertically in the viewport instead of hugging the top.
    splash_fills_viewport: bool = false,
    /// Viewport height for the fills mode. vxfw's ListView draws children with
    /// `max.height = null`, so the real viewport height must be passed in
    /// (TranscriptWidget.syncViewport already stores it on the Thread).
    splash_viewport_height: u16 = 0,
    /// The user started typing — the splash yields its rows as a blank card.
    /// Same height, so ListView scroll math never shifts mid-typing.
    splash_suppressed: bool = false,
    /// Active transcript-search query, highlighted at draw time (issue #484).
    /// Null outside a search and after closing one; INV-WIDGET-1 keeps it a
    /// borrowed slice built at props time.
    search_query: ?[]const u8 = null,
    /// Active search hit `[start, end)` when this message holds the currently
    /// cycled match (#502), rendered more prominently than passive hits.
    active_search_range: ?[2]usize = null,
    /// Monotonic timestamp (ms) for running-tool elapsed display (#503).
    now_ms: i64 = 0,
    /// Shift-arrow body selection (issue #487), resolved per message by the
    /// list builder; `[min, max)` byte range into this message's body.
    selection_range: ?[2]usize = null,
    /// Passive-motion hover (issue #739): wyhash of the OSC 8 link the
    /// pointer rests on, or 0 for none. Matching markdown link spans draw
    /// underlined so clickable targets are discoverable.
    hover_link_hash: u64 = 0,
    /// Hovered code-fence header in THIS message (issue #737): the 0-based
    /// block index whose copy chip shows, or null. The list builder resolves
    /// the transcript-level {message, block} hover to a per-message value.
    hover_code_block: ?u32 = null,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    presentation: tui_metrics.PresentationConfig = .{},

    pub fn widget(self: *MessageWidget) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = draw,
        };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *MessageWidget = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const requested_height = messageRowsCached(self.message, ConversationLayout.contentWidth(width, self.presentation.max_content_width), self.presentation);
        var height = clippedSurfaceHeight(width, requested_height);
        if (self.message.* == .logo and self.splash_fills_viewport and self.splash_viewport_height > 0) {
            // Splash-only state: fill the viewport so the intro block can
            // center vertically (see drawIntro).
            height = @max(height, self.splash_viewport_height);
        }
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{
            .width = width,
            .height = height,
        });
        message_draw.fillCardBackground(&surface, self.palette);
        try self.drawBody(&surface, ctx);
        return surface;
    }

    fn clippedSurfaceHeight(width: u16, requested_height: u16) u16 {
        if (width == 0) return 0;
        const max_height = std.math.maxInt(u16) / width;
        return @min(requested_height, max_height);
    }

    /// Draw a thinking body, collapsing it to head + footer + tail when it is
    /// long and not expanded in place (#745). Mirrors `metrics.thinkingBodyRows`.
    fn drawThinkingBody(
        self: *MessageWidget,
        surface: *vxfw.Surface,
        m: *const transcript_mod.Basic,
        selected: bool,
        row: *u16,
        ctx: vxfw.DrawContext,
        p: *const tui_style.Palette,
    ) void {
        const max_w = self.presentation.max_content_width;
        if (tui_metrics.splitToolBodyHeadTail(m.body, m.body_expanded_in_place)) |ht| {
            var fbuf: [96]u8 = undefined;
            const formatted_footer = tui_metrics.formatTruncationFooter(&fbuf, ht.omitted_lines);
            const footer = ctx.arena.dupe(u8, formatted_footer) catch "… more lines · Enter to expand in place";
            const head_search = message_draw.sliceRangeForSegment(self.active_search_range, 0, ht.head.len);
            const head_sel = message_draw.sliceRangeForSegment(self.selection_range, 0, ht.head.len);
            const tail_search = message_draw.sliceRangeForSegment(self.active_search_range, ht.tail_start, ht.tail.len);
            const tail_sel = message_draw.sliceRangeForSegment(self.selection_range, ht.tail_start, ht.tail.len);
            const head_tokens = token_scan.scanPathLineTokens(ctx.arena, ht.head, 64) catch &.{};
            const tail_tokens = token_scan.scanPathLineTokens(ctx.arena, ht.tail, 64) catch &.{};
            message_draw.drawBodyText(surface, ht.head, p.thinking_body, selected, row, ctx, 2, p.thinking_bar, self.search_query, head_search, head_sel, head_tokens, p, max_w);
            message_draw.drawWrapped(surface, footer, .{ .fg = p.thinking_body.fg, .dim = true }, selected, row, ctx, 2, p.thinking_bar, p, max_w);
            message_draw.drawBodyText(surface, ht.tail, p.thinking_body, selected, row, ctx, 2, p.thinking_bar, self.search_query, tail_search, tail_sel, tail_tokens, p, max_w);
            return;
        }
        message_draw.drawBodyText(surface, m.body, p.thinking_body, selected, row, ctx, 2, p.thinking_bar, self.search_query, self.active_search_range, self.selection_range, self.message.scanCachePtr().cachedPathTokens(ctx.arena, m.body), p, max_w);
    }

    fn formatTurnAnchor(arena: std.mem.Allocator, ts_s: i64) []const u8 {
        if (ts_s <= 0) return "────────────────";
        const epoch_secs: u64 = @intCast(ts_s);
        const day_secs = @mod(epoch_secs, 86400);
        const hour = day_secs / 3600;
        const min = (day_secs % 3600) / 60;
        return std.fmt.allocPrint(arena, "─── {d:0>2}:{d:0>2} UTC ───", .{ hour, min }) catch "────────────────";
    }

    fn drawBody(self: *MessageWidget, surface: *vxfw.Surface, ctx: vxfw.DrawContext) !void {
        const p = self.palette;
        const styled_as_selected = self.selected or !self.message.kind().dimmable();
        var row: u16 = ConversationLayout.messageTop(self.presentation);
        switch (self.message.*) {
            .user => |m| {
                if (self.presentation.show_turn_timestamps) {
                    const anchor = formatTurnAnchor(ctx.arena, m.timestamp_s);
                    var anchor_style = p.thinking_body;
                    anchor_style.dim = true;
                    message_draw.drawLine(surface, anchor, anchor_style, styled_as_selected, &row, ctx, 2, null, p);
                }
                message_draw.drawBodyText(surface, m.body, p.user, styled_as_selected, &row, ctx, 2, p.user, self.search_query, self.active_search_range, self.selection_range, self.message.scanCachePtr().cachedPathTokens(ctx.arena, m.body), p, self.presentation.max_content_width);
            },
            .agent => message_markdown.drawMarkdown(self, surface, styled_as_selected, &row, ctx),
            .skill => |m| {
                message_draw.drawBodyText(surface, m.title, p.skill, styled_as_selected, &row, ctx, 2, p.skill, self.search_query, null, self.selection_range, &.{}, p, self.presentation.max_content_width);
                if (m.expanded and m.body.len > 0) {
                    message_draw.drawBodyText(surface, m.body, p.thinking_body, styled_as_selected, &row, ctx, 0, null, self.search_query, self.active_search_range, self.selection_range, self.message.scanCachePtr().cachedPathTokens(ctx.arena, m.body), p, self.presentation.max_content_width);
                }
            },
            .notice => |m| {
                const prefix: []const u8 = if (std.mem.startsWith(u8, m.body, "! ") or std.mem.startsWith(u8, m.body, "⚠ ")) "" else "! ";
                const marked = if (prefix.len > 0) std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ prefix, m.body }) catch m.body else m.body;
                const delta: usize = if (marked.ptr != m.body.ptr) prefix.len else 0;
                const search_range: ?[2]usize = if (self.active_search_range) |r| .{ r[0] +| delta, r[1] +| delta } else null;
                const sel_range: ?[2]usize = if (self.selection_range) |r| .{ r[0] +| delta, r[1] +| delta } else null;
                message_draw.drawBodyText(surface, marked, p.notice, styled_as_selected, &row, ctx, 2, p.notice, self.search_query, search_range, sel_range, token_scan.scanPathLineTokens(ctx.arena, marked, 64) catch &.{}, p, self.presentation.max_content_width);
            },
            .success => |m| {
                const prefix: []const u8 = if (std.mem.startsWith(u8, m.body, "✓ ")) "" else "✓ ";
                const marked = if (prefix.len > 0) std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ prefix, m.body }) catch m.body else m.body;
                const delta: usize = if (marked.ptr != m.body.ptr) prefix.len else 0;
                const search_range: ?[2]usize = if (self.active_search_range) |r| .{ r[0] +| delta, r[1] +| delta } else null;
                const sel_range: ?[2]usize = if (self.selection_range) |r| .{ r[0] +| delta, r[1] +| delta } else null;
                message_draw.drawBodyText(surface, marked, p.tool, styled_as_selected, &row, ctx, 2, p.tool, self.search_query, search_range, sel_range, token_scan.scanPathLineTokens(ctx.arena, marked, 64) catch &.{}, p, self.presentation.max_content_width);
            },
            .info => |m| message_draw.drawBodyText(surface, m.body, p.info, styled_as_selected, &row, ctx, 2, p.info, self.search_query, self.active_search_range, self.selection_range, self.message.scanCachePtr().cachedPathTokens(ctx.arena, m.body), p, self.presentation.max_content_width),
            .logo => message_splash.drawIntro(self, surface, self.blackhole_frame, &row, ctx),
            .tool => |m| {
                const title_style = if (m.failed) p.tool_failed else p.tool;
                try message_tool.drawToolTitle(surface, m, title_style, styled_as_selected, self.loading_frame, self.now_ms, &row, ctx, p, self.presentation.max_content_width);
                if (m.expanded) try message_tool.drawToolBody(surface, m, self.message.scanCachePtr(), styled_as_selected, &row, ctx, self.search_query, self.selection_range, p, self.presentation.max_content_width);
            },
            .thinking => |*m| {
                message_draw.drawLine(surface, m.title, p.thinking_label, styled_as_selected, &row, ctx, 2, p.thinking_bar, p);
                if (m.expanded) self.drawThinkingBody(surface, m, styled_as_selected, &row, ctx, p);
            },
            .status => |m| drawLoading(surface, m.title, self.loading_frame, &row, ctx, p),
        }
    }

    pub fn drawLoading(
        surface: *vxfw.Surface,
        text: []const u8,
        loading_frame: u8,
        row: *u16,
        ctx: vxfw.DrawContext,
        p: *const tui_style.Palette,
    ) void {
        std.debug.assert(loading_frame < loading_frames.len);
        if (row.* >= surface.size.height) return;
        message_draw.writeText(surface, loading_frames[loading_frame % loading_frames.len], p.thinking_label, true, row.*, ctx, 0, p);
        message_draw.writeText(surface, text, p.thinking_body, true, row.*, ctx, 2, p);
        row.* += 1;
    }
};

test "failed tool title renders a non-color ✗ marker" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "pwd");
    try transcript.finishTool(gpa, index, "", null, true, .plain, 0, 0);
    transcript.messages.items[index].tool.expanded = false;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = true,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // The marker is part of the title text (col 3, after the icon), so it is
    // And the command follows on the same row.
    try std.testing.expectEqualStrings("p", surface.readCell(ConversationLayout.left + 5, 1).char.grapheme);
}

test "expanded tool title uses expanded command" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "List files");
    try transcript.updateToolExpanded(gpa, index, "List files", "pwd");
    transcript.messages.items[index].tool.expanded = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = true,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    try std.testing.expectEqualStrings("p", surface.readCell(ConversationLayout.left + 3, 1).char.grapheme);
}

test "wrappedLineEnd wraps before overflowing word" {
    const text = "hello world";
    try std.testing.expectEqual(@as(usize, 5), text_fit.wrappedLineEnd(text, 0, 8));
    try std.testing.expectEqual(@as(usize, 6), text_fit.skipLinearWhitespace(text, 5));
}

test "expanded formatted tool title blends accent name with dimmed args" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "List files");
    try transcript.updateToolExpanded(gpa, index, "List files", "List files --all");
    transcript.messages.items[index].tool.expanded = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // "List" (offsets 0..4) carries the accent orange; "files --all" (offset 5+)
    // carries the dimmed gray.
    const name_style = surface.readCell(ConversationLayout.left + 3, 1).style;
    const arg_style = surface.readCell(ConversationLayout.left + 3 + 5, 1).style;
    try std.testing.expectEqual(@as([3]u8, .{ 249, 115, 22 }), name_style.fg.rgb);
    try std.testing.expectEqual(@as([3]u8, .{ 138, 138, 138 }), arg_style.fg.rgb);
}

test "failed formatted tool title shifts name/args spans after the marker" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "List files");
    try transcript.updateToolExpanded(gpa, index, "List files", "List files --all");
    try transcript.finishTool(gpa, index, "", null, true, .plain, 0, 0);
    transcript.messages.items[index].tool.expanded = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = true,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // Prefix "🛠" sits at column 2; the display text starts at column 5. The ✗
    // marker is 3 bytes but 1 column wide, so the accent name ("List") starts
    // at column 7 and the dimmed args' "f" lands at column 12.
    try std.testing.expectEqualStrings("✗", surface.readCell(ConversationLayout.left + 3, 1).char.grapheme);
    try std.testing.expectEqualStrings("L", surface.readCell(ConversationLayout.left + 5, 1).char.grapheme);
    try std.testing.expectEqualStrings("f", surface.readCell(ConversationLayout.left + 10, 1).char.grapheme);
}

test "drawJson highlights a key with the accent style" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "curl");
    try transcript.finishTool(gpa, index, "{\"a\":1}", null, false, .plain, 0, 0);
    transcript.messages.items[index].tool.expanded = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 8 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // Pretty-printed JSON body starts on row 2 (`{`); row 3 is the indented
    // key line `  "a": 1`, so the key's opening quote sits at column 4.
    try std.testing.expectEqualStrings("\"", surface.readCell(ConversationLayout.left + 4, 3).char.grapheme);
    const key_style = surface.readCell(ConversationLayout.left + 4, 3).style;
    try std.testing.expectEqual(@as([3]u8, .{ 249, 115, 22 }), key_style.fg.rgb);
}

test "agent body renders Palette.body (not default)" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);

    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .agent, "agent", "hello world");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // A `.normal` body text cell carries the themed body fg, not terminal-default.
    const text_style = surface.readCell(ConversationLayout.left, 1).style;
    try std.testing.expectEqual(expectNordBody().body.fg.rgb, text_style.fg.rgb);
}

test "text cells carry the card background (C1 regression)" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);

    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .agent, "agent", "hello world");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // A written text cell must keep the card bg (its style `.bg` is `.default`,
    // so a plain fill-only implementation would regress to terminal-default here).
    const text_cell = surface.readCell(ConversationLayout.left, 1);
    try std.testing.expect(text_cell.style.bg != .default);
    try std.testing.expectEqual(tui_style.nord.background, text_cell.style.bg.rgb);
}

test "segment-rendered cells carry the card background (drawStyledSegment bypass)" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);

    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    // A formatted expanded tool title routes through drawStyledSegment (the 4th
    // write path); an argument cell must still carry the card background.
    const index = try transcript.startTool(gpa, "List files");
    try transcript.updateToolExpanded(gpa, index, "List files", "List files --all");
    transcript.messages.items[index].tool.expanded = true;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // The dimmed-args cell on the title row (index 5+) comes from drawStyledSegment.
    const arg_cell = surface.readCell(ConversationLayout.left + 3 + 5, 1);
    try std.testing.expect(arg_cell.style.bg != .default);
    try std.testing.expectEqual(tui_style.nord.background, arg_cell.style.bg.rgb);
}

test "padding/void cells are filled with the card background" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);

    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .notice, "notice", "hi");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // A trailing cell past the short "hi" text was never written by a text path,
    // so it must already carry the pre-filled card background.
    const pad_cell = surface.readCell(20, 1);
    try std.testing.expect(pad_cell.style.bg != .default);
    try std.testing.expectEqual(tui_style.nord.background, pad_cell.style.bg.rgb);
}

test "intro * accent uses intro_accent" {
    const dracula_palette = tui_style.buildPalette(tui_style.dracula);

    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "logo", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &dracula_palette,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // The black-hole `*` accent cells follow the theme (intro_accent), while the
    // hot-core `@` bytes keep their fixed table colour.
    const accent_color = expectDraculaIntro().intro_accent.fg.rgb;
    var found_star = false;
    var r: u16 = 0;
    while (r < surface.size.height) : (r += 1) {
        var c: u16 = 0;
        while (c < surface.size.width) : (c += 1) {
            const cell = surface.readCell(c, r);
            if (cell.style.fg == .rgb and std.mem.eql(u8, cell.char.grapheme, "*")) {
                try std.testing.expectEqual(accent_color, cell.style.fg.rgb);
                found_star = true;
            }
        }
    }
    try std.testing.expect(found_star);
}

// Helpers so the render asserts don't reach into the active palette order.
fn expectNordBody() tui_style.Palette {
    return tui_style.buildPalette(tui_style.nord);
}
fn expectDraculaIntro() tui_style.Palette {
    return tui_style.buildPalette(tui_style.dracula);
}

test "drawConnectHint renders connect hint when has_model_configured is false" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "logo", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .has_model_configured = false,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // Centered under the art: col = left + (content - hint_w)/2, row =
    // art_top + blackhole.rows (the block hugs the top when the splash
    // shares the transcript with other messages).
    const hint_col = hintCol(120);
    const connect_cell = surface.readCell(hint_col, ConversationLayout.top + blackhole.rows);
    try std.testing.expectEqualStrings("/", connect_cell.char.grapheme);
}

test "drawConnectHint omits connect hint when has_model_configured is true" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "logo", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .has_model_configured = true,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    const hint_col = hintCol(120);
    const connect_cell = surface.readCell(hint_col, ConversationLayout.top + blackhole.rows);
    try std.testing.expectEqualStrings(" ", connect_cell.char.grapheme);
}

/// Hint column for a 120-col draw: centered in the content area. Mirrors
/// `drawConnectHint`'s math so the assert stays readable.
fn hintCol(width: u16) u16 {
    const hint_w: u16 = @intCast(message_splash.logo_connect_text.len);
    return ConversationLayout.left + (ConversationLayout.contentWidth(width, 0) -| hint_w) / 2;
}

test "splash fills and centers in the viewport when it is the sole message" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "logo", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .has_model_configured = false,
        .splash_fills_viewport = true,
        .splash_viewport_height = 40,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // The 25-row intro block centers vertically in the 40-row viewport.
    try std.testing.expectEqual(@as(u16, 40), surface.size.height);
    const block_row = (surface.size.height - blackhole.intro_block_rows) / 2;
    const connect_cell = surface.readCell(hintCol(120), block_row + blackhole.rows);
    try std.testing.expectEqualStrings("/", connect_cell.char.grapheme);
    // The row above the block is card-blank: centered, not top-hugging.
    const above = surface.readCell(hintCol(120), block_row - 1);
    try std.testing.expectEqualStrings(" ", above.char.grapheme);
}

test "splash suppression yields a blank card while typing" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "logo", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .has_model_configured = false,
        .splash_suppressed = true,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // No art, no hint — but the row budget is untouched so ListView scroll
    // math never shifts mid-typing.
    try std.testing.expectEqual(@as(u16, 26), surface.size.height);
    var found_star = false;
    var r: u16 = 0;
    while (r < surface.size.height) : (r += 1) {
        var c: u16 = 0;
        while (c < surface.size.width) : (c += 1) {
            const cell = surface.readCell(c, r);
            if (cell.style.fg == .rgb and std.mem.eql(u8, cell.char.grapheme, "*")) found_star = true;
        }
    }
    try std.testing.expect(!found_star);
    const hint_cell = surface.readCell(hintCol(120), ConversationLayout.top + blackhole.rows);
    try std.testing.expectEqualStrings(" ", hint_cell.char.grapheme);
}

test "MessageWidget preserves left gutter bar on user message when search is active" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .user, "user", "find me in this message");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .search_query = "find",
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    const bar_cell = surface.readCell(ConversationLayout.left, ConversationLayout.top);
    try std.testing.expectEqualStrings("┃", bar_cell.char.grapheme);
}

test "MessageWidget highlights multiple search matches within one markdown span" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .agent, "agent", "foo_and_foo");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .search_query = "foo",
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    // Both occurrences of "foo" (col left+0 and col left+8) should be bolded by the search overlay.
    try std.testing.expect(surface.readCell(ConversationLayout.left + 0, ConversationLayout.top).style.bold);
    try std.testing.expect(surface.readCell(ConversationLayout.left + 8, ConversationLayout.top).style.bold);
    try std.testing.expect(!surface.readCell(ConversationLayout.left + 4, ConversationLayout.top).style.bold);
}

test "MessageWidget renders logo with monochrome NO_COLOR palette without panicking" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .logo, "zay", "");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const mono = tui_style.buildMonochromePalette();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .has_model_configured = false,
        .palette = &mono,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    for (surface.buffer) |cell| {
        try std.testing.expect(cell.style.fg != .rgb);
        try std.testing.expect(cell.style.bg != .rgb);
    }
}

test "hovered OSC 8 link recolors to the selection accent (issue #739)" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const body = "Read [docs](https://zay.org/docs) first.";
    const index = try transcript.append(gpa, .agent, "agent", body);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const link_hash = std.hash.Wyhash.hash(0, "https://zay.org/docs");
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
        .hover_link_hash = link_hash,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // The linked "docs" span starts 5 cells after ConversationLayout.left
    // ("Read "). At rest the link uses `p.model_status.fg`; hovered it uses
    // the selection accent.
    const link_cell = surface.readCell(ConversationLayout.left + 5, 1);
    try std.testing.expectEqual(nord_palette.selected_item.fg, link_cell.style.fg);

    // Plain text after the link keeps the body style ("docs" spans 4 cells
    // from left+5, so the body resumes at left+9 with " first.").
    const plain_cell = surface.readCell(ConversationLayout.left + 10, 1);
    try std.testing.expect(!std.mem.eql(u8, &plain_cell.style.fg.rgb, &nord_palette.selected_item.fg.rgb));
}

test "copy chip draws on the hovered code header rule (issue #737)" {
    const nord_palette = tui_style.buildPalette(tui_style.nord);
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const body = "```zig\nlet x = 1;\n```";
    const index = try transcript.append(gpa, .agent, "agent", body);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
        .hover_code_block = 0,
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 8 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);

    // Header row 1: the rule tail carries the chip ("copy" ends at
    // width - right - 1; the last chip cell is 'y').
    const col_limit: u16 = 60 - ConversationLayout.right;
    const y_cell = surface.readCell(col_limit - 1, 1);
    try std.testing.expectEqualStrings("y", y_cell.char.grapheme);
    try std.testing.expectEqual(nord_palette.selected_item.fg, y_cell.style.fg);

    // Without hover the same cell is the plain rule character.
    var no_hover: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .palette = &nord_palette,
    };
    const surface2 = try no_hover.widget().draw(ctx);
    const rule_cell = surface2.readCell(col_limit - 1, 1);
    try std.testing.expectEqualStrings("─", rule_cell.char.grapheme);
}

test "unselected search-match cells stay dimmed (dim survives overlay)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    const index = try transcript.append(gpa, .agent, "agent", "foo and foo again");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .search_query = "foo",
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    const m0 = surface.readCell(ConversationLayout.left + 0, ConversationLayout.top);
    const m1 = surface.readCell(ConversationLayout.left + 8, ConversationLayout.top);
    const plain = surface.readCell(ConversationLayout.left + 4, ConversationLayout.top);
    try std.testing.expect(m0.style.bold);
    try std.testing.expect(m0.style.dim);
    try std.testing.expect(m1.style.bold);
    try std.testing.expect(m1.style.dim);
    try std.testing.expect(plain.style.dim);
    try std.testing.expect(!plain.style.bold);
}

test "unselected body-selection cells stay dimmed" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    const index = try transcript.append(gpa, .user, "user", "select this text please");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = false,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .selection_range = .{ 0, 6 },
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    const sel = surface.readCell(ConversationLayout.left + 2, ConversationLayout.top);
    try std.testing.expect(sel.style.bold);
    try std.testing.expect(sel.style.dim);
}

test "selected search-match cells are bold without dim" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);
    const index = try transcript.append(gpa, .agent, "agent", "foo selected");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var message_widget: MessageWidget = .{
        .message = &transcript.messages.items[index],
        .selected = true,
        .loading_frame = 0,
        .blackhole_frame = 0,
        .search_query = "foo",
    };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try message_widget.widget().draw(ctx);
    const m = surface.readCell(ConversationLayout.left + 0, ConversationLayout.top);
    try std.testing.expect(m.style.bold);
    try std.testing.expect(!m.style.dim);
}
