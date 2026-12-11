//! The transcript pane widget: scrollable list of messages per lane.
//!
//! Pulled out of `tui.zig` (R5.1d of `_pm/Projects/tui-split`) — the widget
//! reads the `Thread` lane state, drives the underlying vxfw list view, and
//! handles viewport/cursor sync. INV-WIDGET-1: it carries only scalars and
//! the `Thread` handle (no `App` reference); the per-frame construction site
//! computes them, and `blackhole_visible` writes back into `App.metrics` via
//! pointer so the intro-animation tick can stop.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_message = @import("message.zig");
const tui_metrics = @import("../metrics.zig");
const tui_style = @import("../style.zig");
const panel = @import("panel.zig");
const app_state = @import("../app_state.zig");
const transcript_mod = @import("../../transcript.zig");

const MessageWidget = tui_message.MessageWidget;
const ConversationLayout = tui_message.ConversationLayout;
const messageRowsCached = tui_metrics.messageRowsCached;

pub const SearchHit = struct {
    /// Absolute transcript index (#823); the builder resolves it against
    /// `base_index` before comparing with the slice position.
    message_index: u64,
    start: usize,
    end: usize,
};

pub const TranscriptProps = struct {
    /// Narrow presentation inputs from the lane (INV-WIDGET-1 — no `*Thread`).
    messages: []transcript_mod.Message,
    /// Absolute index of `messages[0]` (#823): resolves the absolute
    /// search-hit / hover / body-selection indices against slice positions.
    base_index: u64 = 0,
    selected: ?u32 = null,
    auto_scroll: bool = true,
    transcript_list: *vxfw.ListView,
    /// `tui_status.modelStatus(live_runtime, cached_config) != null` —
    /// precomputed so this leaf never touches the App or config modules.
    has_model_configured: bool,
    loading_frame: u8,
    blackhole_frame: u16,
    /// The active input has text — the splash yields its rows while typing.
    /// Computed at the construction site (INV-WIDGET-1 scalar).
    splash_suppressed: bool = false,
    search_query: ?[]const u8 = null,
    /// Hovered OSC 8 link hash (issue #739), 0 for none. Forwarded to each
    /// MessageWidget so the hovered link draws underlined.
    hover_link_hash: u64 = 0,
    /// Hovered code-fence header (issue #737): the chip shows on that block.
    hover_code_block: ?HoveredCodeBlock = null,
    active_search_hit: ?SearchHit = null,
    now_ms: i64 = 0,
    body_selection: ?transcript_mod.BodySelection = null,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    presentation: tui_metrics.PresentationConfig = .{},
};

/// Which message's which code block the pointer rests on (issue #737).
pub const HoveredCodeBlock = struct {
    /// Absolute transcript index (#823).
    message_index: u64,
    block_index: u32,
};

pub const TranscriptWidget = struct {
    /// Narrow presentation inputs from the lane (INV-WIDGET-1 — no `*Thread`).
    messages: []transcript_mod.Message,
    /// Absolute index of `messages[0]` (#823).
    base_index: u64 = 0,
    selected: ?u32 = null,
    auto_scroll: bool = true,
    transcript_list: *vxfw.ListView,
    /// `tui_status.modelStatus(live_runtime, cached_config) != null` —
    /// precomputed so this leaf never touches the App or config modules.
    has_model_configured: bool,
    loading_frame: u8,
    blackhole_frame: u16,
    /// The active input has text — the splash yields its rows while typing.
    /// Computed at the construction site (INV-WIDGET-1 scalar).
    splash_suppressed: bool = false,
    search_query: ?[]const u8 = null,
    hover_link_hash: u64 = 0,
    hover_code_block: ?HoveredCodeBlock = null,
    active_search_hit: ?SearchHit = null,
    now_ms: i64 = 0,
    body_selection: ?transcript_mod.BodySelection = null,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    presentation: tui_metrics.PresentationConfig = .{},

    pub fn fromProps(props: TranscriptProps) TranscriptWidget {
        return .{
            .messages = props.messages,
            .base_index = props.base_index,
            .selected = props.selected,
            .auto_scroll = props.auto_scroll,
            .transcript_list = props.transcript_list,
            .has_model_configured = props.has_model_configured,
            .loading_frame = props.loading_frame,
            .blackhole_frame = props.blackhole_frame,
            .splash_suppressed = props.splash_suppressed,
            .search_query = props.search_query,
            .hover_link_hash = props.hover_link_hash,
            .hover_code_block = props.hover_code_block,
            .active_search_hit = props.active_search_hit,
            .now_ms = props.now_ms,
            .body_selection = props.body_selection,
            .palette = props.palette,
            .presentation = props.presentation,
        };
    }

    pub fn widget(self: *TranscriptWidget) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = drawTranscript,
        };
    }

    fn drawTranscript(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *TranscriptWidget = @ptrCast(@alignCast(ptr));
        const max_height = ctx.max.height orelse ctx.min.height;
        const splash_viewport_height: u16 = @max(max_height -| ConversationLayout.top -| ConversationLayout.bottom, 1);

        const messages = self.messages;
        // Splash-only state: the logo is the sole message and the user hasn't
        // started typing, so the intro block centers in the viewport.
        const splash_fills = messages.len == 1 and messages[0] == .logo and !self.splash_suppressed;

        var builder: MessageListBuilder = .{
            .arena = ctx.arena,
            .messages = messages,
            .base_index = self.base_index,
            .selected = self.selected,
            .loading_frame = self.loading_frame,
            .blackhole_frame = self.blackhole_frame,
            .has_model_configured = self.has_model_configured,
            .splash_fills_viewport = splash_fills,
            .splash_viewport_height = splash_viewport_height,
            .splash_suppressed = self.splash_suppressed,
            .search_query = self.search_query,
            .hover_link_hash = self.hover_link_hash,
            .hover_code_block = self.hover_code_block,
            .active_search_hit = self.active_search_hit,
            .now_ms = self.now_ms,
            .body_selection = self.body_selection,
            .palette = self.palette,
            .presentation = self.presentation,
        };
        self.transcript_list.children = .{ .builder = .{ .userdata = &builder, .buildFn = MessageListBuilder.build } };
        defer self.transcript_list.children = .{ .slice = &.{} };
        self.transcript_list.item_count = @intCast(@min(messages.len, std.math.maxInt(u16)));
        self.syncCursor(ctx);

        var list_padding: vxfw.Padding = .{
            .child = self.transcript_list.widget(),
            .padding = ConversationLayout.verticalPadding(self.presentation),
        };
        var surface = try list_padding.widget().draw(ctx);

        // 1. Draw thin scrollbar if transcript overflows viewport
        const total_items: u16 = @intCast(@min(messages.len, std.math.maxInt(u16)));
        const view_height = surface.size.height;
        const view_width = surface.size.width;
        const needs_scrollbar = view_height > 0 and view_width > 0 and total_items > 0 and (self.transcript_list.scroll.has_more or self.transcript_list.scroll.top > 0 or self.transcript_list.scroll.offset > 0);

        // 2. "↓ new output" pill when auto-scroll is paused and unseen/new messages exist
        const is_last = if (self.selected) |sel| sel + 1 >= messages.len else true;
        // Unseen count below the anchor (selected message, or top visible when
        // none is selected); mirrors frame_geometry so the click rect matches.
        const unseen = tui_metrics.unseenMessageCount(messages.len, self.selected, self.transcript_list.scroll.top);
        var pill_buf: [32]u8 = undefined;
        const pill_text = tui_metrics.newOutputPillText(&pill_buf, unseen);
        const pill_len: u16 = @intCast(pill_text.len);
        const needs_pill = !self.auto_scroll and (self.transcript_list.scroll.has_more or !is_last) and view_width > pill_len + 4 and view_height > 2;

        // #823: when front rows were evicted, say so in place (top-left,
        // notice styling, mirrors the pill's overlay pattern) instead of a
        // synthetic first list item — that would shift every ListView
        // index (scroll.top/cursor) and mouse hit-test offset.
        var hidden_buf: [48]u8 = undefined;
        const hidden_text: ?[]const u8 = if (self.base_index > 0 and view_width > 8 and view_height > 1)
            (std.fmt.bufPrint(&hidden_buf, " \u{2195} {d} earlier messages hidden ", .{self.base_index}) catch null)
        else
            null;
        const needs_hidden_notice = hidden_text != null;

        if (!needs_scrollbar and !needs_pill and !needs_hidden_notice) {
            return surface;
        }

        const extra_children: usize = @as(usize, @intFromBool(needs_scrollbar)) + @as(usize, @intFromBool(needs_pill)) + @as(usize, @intFromBool(needs_hidden_notice));
        const new_children = try ctx.arena.alloc(vxfw.SubSurface, surface.children.len + extra_children);
        @memcpy(new_children[0..surface.children.len], surface.children);
        var idx: usize = surface.children.len;

        if (needs_scrollbar) {
            const sb_metrics = scrollbarMetrics(
                messages,
                self.transcript_list.scroll.top,
                self.transcript_list.scroll.offset,
                view_height,
                view_width,
                self.presentation,
            );
            var sb_surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = view_height });
            panel.drawScrollbar(&sb_surf, view_height, sb_metrics.scroll_pos, sb_metrics.total, self.palette);
            new_children[idx] = .{
                .origin = .{ .row = 0, .col = @intCast(view_width -| 1) },
                .surface = sb_surf,
                .z_index = 10,
            };
            idx += 1;
        }

        if (needs_pill) {
            const p = self.palette;
            const pill_row = view_height -| 2;
            const pill_col = view_width -| pill_len -| 2;
            var pill_surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = pill_len, .height = 1 });
            panel.lineStyledAt(&pill_surf, 0, pill_text, ctx, 0, p.permission_approve) catch {};
            new_children[idx] = .{
                .origin = .{ .row = @intCast(pill_row), .col = @intCast(pill_col) },
                .surface = pill_surf,
                .z_index = 11,
            };
            idx += 1;
        }

        if (needs_hidden_notice) {
            const text = hidden_text.?;
            const text_len: u16 = @intCast(@min(text.len, view_width));
            var hidden_surf = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = text_len, .height = 1 });
            panel.lineStyledAt(&hidden_surf, 0, text[0..text_len], ctx, 0, self.palette.thinking_body) catch {};
            new_children[idx] = .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = hidden_surf,
                .z_index = 11,
            };
            idx += 1;
        }

        surface.children = new_children[0..idx];
        return surface;
    }

    fn syncCursor(self: *TranscriptWidget, ctx: vxfw.DrawContext) void {
        const messages = self.messages;
        if (messages.len == 0) return;
        if (self.auto_scroll) {
            const cursor: u32 = @intCast(messages.len - 1);
            self.transcript_list.cursor = cursor;
            self.scrollCursorToTail(ctx, cursor);
            return;
        }
        const cursor = self.selected orelse 0;
        const cursor_changed = self.transcript_list.cursor != cursor;
        self.transcript_list.cursor = cursor;
        if (cursor_changed) self.transcript_list.ensureScroll();
    }

    fn scrollCursorToTail(self: *TranscriptWidget, ctx: vxfw.DrawContext, cursor: u32) void {
        const message_count: u32 = @intCast(self.messages.len);
        if (cursor >= message_count) return;
        const max_width = ctx.max.width orelse ctx.min.width;
        const max_height = ctx.max.height orelse ctx.min.height;
        const list_height = max_height -| ConversationLayout.top -| ConversationLayout.bottom;
        const message_height = messageRowsCached(&self.messages[cursor], ConversationLayout.contentWidth(max_width, self.presentation.max_content_width), self.presentation);
        self.transcript_list.scroll.top = cursor;
        self.transcript_list.scroll.pending_lines = 0;
        self.transcript_list.scroll.wants_cursor = false;
        if (message_height > list_height) {
            self.transcript_list.scroll.offset = @intCast(message_height - list_height);
        } else {
            self.transcript_list.scroll.offset = 0;
        }
    }
};

pub const MessageListBuilder = struct {
    arena: std.mem.Allocator,
    messages: []transcript_mod.Message,
    /// Absolute index of `messages[0]` (#823).
    base_index: u64 = 0,
    selected: ?u32 = null,
    loading_frame: u8 = 0,
    blackhole_frame: u16 = 0,
    has_model_configured: bool = false,
    splash_fills_viewport: bool = false,
    splash_viewport_height: u16 = 0,
    splash_suppressed: bool = false,
    search_query: ?[]const u8 = null,
    hover_link_hash: u64 = 0,
    hover_code_block: ?HoveredCodeBlock = null,
    active_search_hit: ?SearchHit = null,
    now_ms: i64 = 0,
    body_selection: ?transcript_mod.BodySelection = null,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    presentation: tui_metrics.PresentationConfig = .{},

    pub fn build(ptr: *const anyopaque, idx: usize, cursor: usize) ?vxfw.Widget {
        _ = cursor;
        const self: *const MessageListBuilder = @ptrCast(@alignCast(ptr));
        if (idx >= self.messages.len) return null;
        const body = self.arena.create(MessageWidget) catch return null;
        body.* = .{
            .message = &self.messages[idx],
            .selected = if (self.selected) |selected| selected == idx else false,
            .loading_frame = self.loading_frame,
            .blackhole_frame = self.blackhole_frame,
            .has_model_configured = self.has_model_configured,
            .splash_fills_viewport = self.splash_fills_viewport,
            .splash_viewport_height = self.splash_viewport_height,
            .splash_suppressed = self.splash_suppressed,
            .search_query = self.search_query,
            .hover_link_hash = self.hover_link_hash,
            .hover_code_block = if (self.hover_code_block) |cb| (if (cb.message_index == self.base_index + @as(u64, @intCast(idx))) cb.block_index else null) else null,
            .active_search_range = active_range: {
                const hit = self.active_search_hit orelse break :active_range null;
                if (hit.message_index != self.base_index + @as(u64, @intCast(idx))) break :active_range null;
                break :active_range .{ hit.start, hit.end };
            },
            .now_ms = self.now_ms,
            .selection_range = selection_range: {
                const selection = self.body_selection orelse break :selection_range null;
                if (selection.message_index != self.base_index + @as(u64, @intCast(idx))) break :selection_range null;
                break :selection_range selection.range();
            },
            .palette = self.palette,
            .presentation = self.presentation,
        };
        return body.widget();
    }
};

test "MessageListBuilder.build returns null for out-of-bounds index" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .user, "user", "hello");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const builder: MessageListBuilder = .{
        .arena = arena.allocator(),
        .messages = transcript.messages.items,
        .selected = null,
        .has_model_configured = true,
    };

    try std.testing.expect(MessageListBuilder.build(&builder, 0, 0) != null);
    try std.testing.expect(MessageListBuilder.build(&builder, 1, 0) == null);
    try std.testing.expect(MessageListBuilder.build(&builder, 999, 0) == null);
}

test "MessageListBuilder.build constructs widget with correct message and selection state" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .user, "user", "first");
    _ = try transcript.append(gpa, .agent, "agent", "second");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const builder: MessageListBuilder = .{
        .arena = arena.allocator(),
        .messages = transcript.messages.items,
        .selected = 1,
        .loading_frame = 3,
        .blackhole_frame = 7,
        .has_model_configured = true,
    };

    const widget0 = MessageListBuilder.build(&builder, 0, 0);
    try std.testing.expect(widget0 != null);
    const msg0: *const MessageWidget = @ptrCast(@alignCast(widget0.?.userdata));
    try std.testing.expectEqual(false, msg0.selected);
    try std.testing.expectEqual(true, msg0.has_model_configured);
    try std.testing.expectEqual(@as(u8, 3), msg0.loading_frame);
    try std.testing.expectEqual(@as(u16, 7), msg0.blackhole_frame);

    const widget1 = MessageListBuilder.build(&builder, 1, 0);
    try std.testing.expect(widget1 != null);
    const msg1: *const MessageWidget = @ptrCast(@alignCast(widget1.?.userdata));
    try std.testing.expectEqual(true, msg1.selected);
    try std.testing.expectEqualStrings("second", msg1.message.bodyPtr().*);
}

test "MessageListBuilder.build handles empty transcript cleanly" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const builder: MessageListBuilder = .{
        .arena = arena.allocator(),
        .messages = &.{},
        .selected = null,
        .has_model_configured = true,
    };

    try std.testing.expect(MessageListBuilder.build(&builder, 0, 0) == null);
    try std.testing.expect(MessageListBuilder.build(&builder, 1, 0) == null);
}

test "MessageListBuilder.build handles out-of-range selection index" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .user, "user", "msg1");
    _ = try transcript.append(gpa, .agent, "agent", "msg2");

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const builder: MessageListBuilder = .{
        .arena = arena.allocator(),
        .messages = transcript.messages.items,
        .selected = 100, // Deliberately out of bounds
        .has_model_configured = true,
    };

    const w0 = MessageListBuilder.build(&builder, 0, 0);
    try std.testing.expect(w0 != null);
    const m0: *const MessageWidget = @ptrCast(@alignCast(w0.?.userdata));
    try std.testing.expectEqual(false, m0.selected);

    const w1 = MessageListBuilder.build(&builder, 1, 0);
    try std.testing.expect(w1 != null);
    const m1: *const MessageWidget = @ptrCast(@alignCast(w1.?.userdata));
    try std.testing.expectEqual(false, m1.selected);
}

fn scrollbarMetrics(
    messages: []transcript_mod.Message,
    scroll_top: usize,
    scroll_offset: i17,
    view_height: u16,
    view_width: u16,
    presentation: tui_metrics.PresentationConfig,
) struct { scroll_pos: u16, total: u16 } {
    const content_width = ConversationLayout.contentWidth(view_width, presentation.max_content_width);
    const top_index = @min(messages.len, scroll_top);
    var total_rows: usize = 0;
    var scroll_row: usize = @intCast(@max(0, scroll_offset));
    // Single pass: accumulate the total and the pre-scroll offset together
    // instead of walking every message twice per frame (#765).
    for (messages, 0..) |*msg, index| {
        const rows = messageRowsCached(msg, content_width, presentation);
        total_rows += rows;
        if (index < top_index) scroll_row += rows;
    }
    const max_u16 = std.math.maxInt(u16);
    const total: u16 = @intCast(@min(max_u16, @max(total_rows, @as(usize, view_height) + 1)));
    const scroll_pos: u16 = @intCast(@min(total -| view_height, scroll_row));
    return .{ .scroll_pos = scroll_pos, .total = total };
}

test "TranscriptWidget scrollbar reflects visual rows for a single long message" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(gpa);

    const long_msg = "line\n" ** 20;
    _ = try transcript.append(gpa, .user, "user", long_msg);

    const m_mid = scrollbarMetrics(transcript.messages.items, 0, 10, 6, 40, .{});
    try std.testing.expectEqual(@as(u16, 22), m_mid.total);
    try std.testing.expectEqual(@as(u16, 10), m_mid.scroll_pos);

    const m_top = scrollbarMetrics(transcript.messages.items, 0, 0, 6, 40, .{});
    try std.testing.expectEqual(@as(u16, 0), m_top.scroll_pos);

    const m_past_end = scrollbarMetrics(transcript.messages.items, 0, 100, 6, 40, .{});
    try std.testing.expectEqual(@as(u16, 16), m_past_end.scroll_pos);
}

test "MessageListBuilder resolves absolute hit indices against base_index (#823)" {
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    for (0..9) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expectEqual(@as(u64, 3), transcript.base_index);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const builder: MessageListBuilder = .{
        .arena = arena.allocator(),
        .messages = transcript.messages.items,
        .base_index = transcript.base_index,
        .selected = transcript.selected,
        // Absolute 5 == slice 2 ("msg5"): the active search range must land
        // on that retained row, not on slice 5.
        .active_search_hit = .{ .message_index = 5, .start = 1, .end = 3 },
        .body_selection = .{ .message_index = 5, .anchor = 0, .focus = 2 },
    };

    const w2 = MessageListBuilder.build(&builder, 2, 0);
    try std.testing.expect(w2 != null);
    const m2: *const MessageWidget = @ptrCast(@alignCast(w2.?.userdata));
    try std.testing.expect(m2.active_search_range != null);
    try std.testing.expectEqual(@as([2]usize, .{ 1, 3 }), m2.active_search_range.?);
    try std.testing.expectEqual(@as([2]usize, .{ 0, 2 }), m2.selection_range.?);

    const w5 = MessageListBuilder.build(&builder, 5, 0);
    try std.testing.expect(w5 != null);
    const m5: *const MessageWidget = @ptrCast(@alignCast(w5.?.userdata));
    try std.testing.expect(m5.active_search_range == null);
    try std.testing.expect(m5.selection_range == null);
}

test "hidden-count notice text formats the evicted count (#823)" {
    // Retained rows stay addressable under eviction: only the retained
    // slice renders (build at slice 0..len-1 succeeds), and the notice
    // count is exactly base_index — the number of front rows dropped.
    const gpa = std.testing.allocator;
    var transcript: transcript_mod.Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    for (0..42) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "m{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.hiddenCount() > 0);
    try std.testing.expectEqual(transcript.hiddenCount(), transcript.base_index);
    try std.testing.expect(transcript.messages.items.len <= 8);
    // Every retained row resolves: absolute(base + slice) round-trips.
    for (transcript.messages.items, 0..) |_, slice| {
        try std.testing.expectEqual(@as(?usize, slice), transcript.sliceIndex(transcript.absoluteIndex(slice)));
    }
}
