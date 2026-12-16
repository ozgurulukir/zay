//! Transcript navigation: scrolling, auto-scroll, long-message paging.
//! Free functions taking `*App` — extracted from `tui.zig`.

const tui = @import("../tui.zig");
const tui_message = @import("widgets/message.zig");
const tui_metrics = @import("metrics.zig");
const ConversationLayout = tui_message.ConversationLayout;
const messageRowsCached = tui_metrics.messageRowsCached;

const App = tui.App;

pub const TranscriptNavigation = enum { previous, next };

const long_message_scroll_step_rows: u16 = 3;

pub fn scrollStepRows(height: u16) u16 {
    if (height == 0) return 1;
    return @min(height, long_message_scroll_step_rows);
}

pub fn selectionIsLastMessage(app: *const App) bool {
    const selected = app.thread.transcript.selected orelse return false;
    if (app.thread.transcript.messages.items.len == 0) return false;
    return selected == app.thread.transcript.messages.items.len - 1;
}

pub fn jumpTranscriptToBottom(app: *App) void {
    app.clearBlockNav();
    app.thread.transcript.selectLast();
    app.thread.auto_scroll = true;
    app.thread.transcript_list.scroll.pending_lines = 0;
    app.thread.transcript_list.scroll.wants_cursor = false;
}

pub fn jumpTranscriptToTop(app: *App) void {
    app.nav.block_nav = true;
    if (app.thread.transcript.messages.items.len > 0) {
        app.thread.transcript.selectFirst();
        app.thread.auto_scroll = false;
        const top = app.thread.transcript.selected orelse 0;
        setSelectedMessageOffset(app, top, 0);
    }
}

fn viewportSize(app: *const App) struct { width: u16, height: u16 } {
    if (app.frame_geometry.terminal_width > 0) {
        const vp = app.frame_geometry.focusedTranscriptViewport(app.focused_worker_index);
        return .{
            .width = if (vp.width > 0) vp.width else app.thread.transcript_view_width,
            .height = if (vp.height > 0) vp.height else app.thread.transcript_view_height,
        };
    }
    return .{
        .width = app.thread.transcript_view_width,
        .height = app.thread.transcript_view_height,
    };
}

pub fn pageTranscript(app: *App, direction: TranscriptNavigation) bool {
    app.nav.block_nav = true;
    app.thread.auto_scroll = false;
    const vp = viewportSize(app);
    const height = vp.height;
    const page_step: u16 = @max(1, height / 2);

    const selected = app.thread.transcript.selected orelse {
        switch (direction) {
            .previous => app.thread.transcript.selectLast(),
            .next => app.thread.transcript.selectFirst(),
        }
        return false;
    };

    if (selected < app.thread.transcript.messages.items.len) {
        const rows = messageRowsCached(&app.thread.transcript.messages.items[selected], ConversationLayout.contentWidth(vp.width, app.presentation.max_content_width), app.presentation);
        if (rows > height) {
            const rows_hidden = rows - height;
            const offset = selectedMessageOffset(app, selected);
            switch (direction) {
                .next => {
                    if (offset < rows_hidden) {
                        setSelectedMessageOffset(app, selected, @min(rows_hidden, offset + page_step));
                        return true;
                    }
                },
                .previous => {
                    if (offset > 0) {
                        setSelectedMessageOffset(app, selected, offset - @min(offset, page_step));
                        return true;
                    }
                },
            }
        }
    }

    switch (direction) {
        .previous => app.thread.transcript.moveSelection(.previous),
        .next => app.thread.transcript.moveSelection(.next),
    }
    if (app.thread.transcript.selected != selected) {
        anchorSelectedLongMessage(app, direction);
    }
    return false;
}

pub fn updateMouseAutoScroll(app: *App) void {
    app.thread.auto_scroll = !app.thread.transcript_list.scroll.has_more and
        selectionIsLastMessage(app) and
        !selectedMessageIsLong(app);
}

pub fn navigateTranscript(app: *App, direction: TranscriptNavigation) bool {
    app.thread.auto_scroll = false;
    if (scrollSelectedLongMessage(app, direction)) return true;

    const selected_before = app.thread.transcript.selected;
    switch (direction) {
        .previous => app.thread.transcript.moveSelection(.previous),
        .next => app.thread.transcript.moveSelection(.next),
    }
    if (app.thread.transcript.selected != selected_before) anchorSelectedLongMessage(app, direction);
    return false;
}

fn scrollSelectedLongMessage(app: *App, direction: TranscriptNavigation) bool {
    const selected = app.thread.transcript.selected orelse return false;
    if (selected >= app.thread.transcript.messages.items.len) return false;
    const vp = viewportSize(app);
    const rows = messageRowsCached(&app.thread.transcript.messages.items[selected], ConversationLayout.contentWidth(vp.width, app.presentation.max_content_width), app.presentation);
    const height = vp.height;
    if (rows <= height) return false;
    const rows_hidden = rows - height;
    const step = scrollStepRows(height);

    switch (direction) {
        .next => {
            const offset = selectedMessageOffset(app, selected);
            if (offset >= rows_hidden) return false;
            setSelectedMessageOffset(app, selected, @min(rows_hidden, offset + step));
            return true;
        },
        .previous => {
            const offset = selectedMessageOffset(app, selected);
            if (offset == 0) return false;
            setSelectedMessageOffset(app, selected, offset - @min(offset, step));
            return true;
        },
    }
}

pub fn selectedMessageIsLong(app: *const App) bool {
    const selected = app.thread.transcript.selected orelse return false;
    if (selected >= app.thread.transcript.messages.items.len) return false;
    const vp = viewportSize(app);
    const rows = messageRowsCached(&app.thread.transcript.messages.items[selected], ConversationLayout.contentWidth(vp.width, app.presentation.max_content_width), app.presentation);
    return rows > vp.height;
}

pub fn selectedMessageCanScrollDown(app: *const App) bool {
    const selected = app.thread.transcript.selected orelse return false;
    if (selected >= app.thread.transcript.messages.items.len) return false;
    const vp = viewportSize(app);
    const rows = messageRowsCached(&app.thread.transcript.messages.items[selected], ConversationLayout.contentWidth(vp.width, app.presentation.max_content_width), app.presentation);
    const height = vp.height;
    if (rows <= height) return false;
    return selectedMessageOffset(app, selected) < rows - height;
}

fn anchorSelectedLongMessage(app: *App, direction: TranscriptNavigation) void {
    const selected = app.thread.transcript.selected orelse return;
    if (selected >= app.thread.transcript.messages.items.len) return;
    const vp = viewportSize(app);
    const rows = messageRowsCached(&app.thread.transcript.messages.items[selected], ConversationLayout.contentWidth(vp.width, app.presentation.max_content_width), app.presentation);
    const height = vp.height;
    if (rows <= height) return;
    const offset = switch (direction) {
        .next => 0,
        .previous => rows - height,
    };
    setSelectedMessageOffset(app, selected, offset);
}

fn selectedMessageOffset(app: *const App, selected: u32) u16 {
    if (app.thread.transcript_list.scroll.top == selected) return @intCast(@max(app.thread.transcript_list.scroll.offset, 0));
    return 0;
}

pub fn setSelectedMessageOffset(app: *App, selected: u32, offset: u16) void {
    app.thread.transcript_list.cursor = selected;
    app.thread.transcript_list.scroll.top = selected;
    app.thread.transcript_list.scroll.offset = @intCast(offset);
    app.thread.transcript_list.scroll.pending_lines = 0;
    app.thread.transcript_list.scroll.wants_cursor = false;
}

test "pageTranscript steps by FrameGeometry transcript_height / 2" {
    const std = @import("std");
    const agent_mod = @import("../agent.zig");
    const frame_geometry = @import("frame_geometry.zig");
    const vxfw = @import("vaxis").vxfw;
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    var long_body: std.ArrayListUnmanaged(u8) = .empty;
    defer long_body.deinit(gpa);
    for (0..80) |_| {
        try long_body.appendSlice(gpa, "line of text for paging\n");
    }
    _ = try app.thread.transcript.append(gpa, .user, "you", long_body.items);
    app.thread.transcript.selected = 0;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 120, .height = 40 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    app.frame_geometry = frame_geometry.computeFrameGeometry(&app, ctx, 120, 40, "");

    const expected_step = @max(@as(u16, 1), app.frame_geometry.layout.transcript_height / 2);
    try std.testing.expect(expected_step > 1);
    try std.testing.expect(pageTranscript(&app, .next));
    try std.testing.expectEqual(@as(i32, expected_step), app.thread.transcript_list.scroll.offset);
}
