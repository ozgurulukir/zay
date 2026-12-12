//! Transcript search overlay widget: the match list shown under the shared
//! palette search row while `Mode.search` is active.
//!
//! The state (`State`) and the pure scan live here; the mode lifecycle
//! (open/close/jump) lives in `search_lifecycle.zig`, mirroring the
//! resume-picker (`widgets/resume_picker.zig` + `session_switcher.zig`) split.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const panel = @import("panel.zig");
const tui_style = @import("../style.zig");
const transcript_mod = @import("../../transcript.zig");

/// One transcript match. `snippet` is owned (duped at rebuild time): the
/// overlay does NOT pause streaming — a turn keeps projecting deltas onto the
/// transcript while search is open, and `appendOwned`'s realloc can move (and
/// free) the very body a borrowed snippet pointed into. `role` is a static
/// literal from `searchable` and stays borrowed.
pub const Match = struct {
    /// Absolute transcript index (`base_index` + slice index, #823): matches
    /// are long-lived across streaming appends that may evict front rows.
    message_index: u64,
    role: []const u8,
    snippet: []const u8,
    /// Byte range of the first query hit inside the message body (issue #484
    /// highlight + scroll-to-match). Zero-width when unavailable.
    start: usize = 0,
    end: usize = 0,
};

pub const Hit = struct {
    message_index: u64,
    start: usize,
    end: usize,
};

pub const max_hits: usize = 512;

pub const State = struct {
    matches: std.ArrayList(Match) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    active_hit: usize = 0,
    selection: u32 = 0,
    scroll: panel.ListScrollState = .{},
    /// True when the palette filter is empty (the overlay shows a usage hint
    /// rather than a "No matching messages" row).
    filter_empty: bool = true,
    /// The active query, kept alive after accept so the transcript draw path
    /// can highlight the matched text until the next open/clear (issue #484).
    /// Owned.
    query: ?[]u8 = null,

    /// Drop the retained post-accept highlight (query + hits) when a new
    /// turn starts, so stale highlights do not paint the whole transcript
    /// indefinitely. Implemented as a full `reset(_, false)`: it also
    /// clears the match list, which is already spent by then (the accept
    /// jump consumed it; n/N cycling never re-reads `matches`).
    pub fn clearRetained(self: *State, gpa: std.mem.Allocator) void {
        self.reset(gpa, false);
    }

    /// Clear the match list. `keep_query` preserves the highlight query and
    /// hit-cycling state across the accept jump; a fresh open or close clears it.
    pub fn reset(self: *State, gpa: std.mem.Allocator, keep_query: bool) void {
        self.freeSnippets(gpa);
        self.matches.clearRetainingCapacity();
        self.selection = 0;
        self.scroll = .{};
        self.filter_empty = true;
        if (!keep_query) {
            self.hits.clearRetainingCapacity();
            self.active_hit = 0;
            if (self.query) |q| gpa.free(q);
            self.query = null;
        }
    }

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        self.freeSnippets(gpa);
        self.matches.deinit(gpa);
        self.hits.deinit(gpa);
        if (self.query) |q| gpa.free(q);
        self.* = undefined;
    }

    pub fn cycleHit(self: *State, forward: bool) ?Hit {
        const len = self.hits.items.len;
        if (len == 0) return null;
        if (forward) {
            self.active_hit = (self.active_hit + 1) % len;
        } else {
            self.active_hit = if (self.active_hit == 0) len - 1 else self.active_hit - 1;
        }
        return self.hits.items[self.active_hit];
    }

    pub fn activeHit(self: *const State) ?Hit {
        if (self.active_hit >= self.hits.items.len) return null;
        return self.hits.items[self.active_hit];
    }

    pub fn hitCounterText(self: *const State, buf: []u8) ?[]const u8 {
        if (self.hits.items.len == 0) return null;
        const current = @min(self.active_hit + 1, self.hits.items.len);
        return std.fmt.bufPrint(buf, "{d}/{d}", .{ current, self.hits.items.len }) catch null;
    }

    fn freeSnippets(self: *State, gpa: std.mem.Allocator) void {
        for (self.matches.items) |*match| {
            gpa.free(match.snippet);
            match.snippet = "";
        }
    }
};

/// The role label + display title/body a message contributes to search.
/// `.logo`/`.status` carry no searchable content.
pub const Searchable = struct {
    role: []const u8,
    title: []const u8,
    body: []const u8,
};

pub fn searchable(message: transcript_mod.Message) ?Searchable {
    return switch (message) {
        .user => |m| .{ .role = "user", .title = m.title, .body = m.body },
        .agent => |m| .{ .role = "agent", .title = m.title, .body = m.body },
        .notice => |m| .{ .role = "notice", .title = m.title, .body = m.body },
        .success => |m| .{ .role = "success", .title = m.title, .body = m.body },
        .info => |m| .{ .role = "info", .title = m.title, .body = m.body },
        .tool => |t| .{ .role = "tool", .title = t.title, .body = t.body },
        .skill => |m| .{ .role = "skill", .title = m.title, .body = m.body },
        .thinking => |m| .{ .role = "thinking", .title = m.title, .body = m.body },
        .logo, .status => null,
    };
}

pub const Content = struct {
    state: *const State,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    /// Hovered match index (issue #739), from the router's hover state.
    hover_row: ?u32 = null,

    pub fn widget(self: *Content) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Content = @ptrCast(@alignCast(ptr));
        const p = self.palette;
        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), .{ .width = width, .height = height }, &.{});
        if (width == 0 or height == 0) return surface;

        const matches = self.state.matches.items;
        const rows = MatchRows{ .matches = matches, .palette = p };
        // Viewport math lives in the shared skeleton: only the visible rows are
        // drawn, so a pathological match count can never blow up the overlay.
        _ = try panel.drawFlatPickerList(MatchRows, &rows, &surface, ctx, .{
            .total_matches = @intCast(matches.len),
            .selection = self.state.selection,
            .scroll_top = self.state.scroll.scroll_top,
            .hover_match = self.hover_row,
            // Empty query: hint at the workflow. Non-empty query with no hits:
            // the "No matching messages" row (same house pattern as the command
            // palette's "No matching commands").
            .empty_message = if (self.state.filter_empty)
                "  Type to search this transcript · Enter jumps · Esc closes"
            else
                "  No matching messages",
            .empty_style = p.thinking_body,
            .show_scrollbar = false,
        }, p);
        return surface;
    }
};

/// Row renderer handed to `panel.drawFlatPickerList`: `"<index> <role>"` label
/// plus the owned snippet on wide surfaces.
const MatchRows = struct {
    matches: []const Match,
    palette: *const tui_style.Palette,

    pub fn drawRow(self: *const MatchRows, surface: *vxfw.Surface, ctx: vxfw.DrawContext, match_idx: u32, screen_row: u16, selected: bool, hovered: bool) !void {
        const m = self.matches[match_idx];
        const p = self.palette;
        var label_buf: [64]u8 = undefined;
        // A pathologically long role overflows the fixed buffer; keep the
        // index and drop the role rather than panicking or rendering an
        // uninitialized buffer.
        const label = std.fmt.bufPrint(&label_buf, "{d} {s}  ", .{ m.message_index, m.role }) catch
            std.fmt.bufPrint(&label_buf, "{d}  ", .{m.message_index}) catch "…";
        if (selected) {
            try panel.commandLine(surface, screen_row, label, ctx, true, p);
        } else {
            // Unselected rows go through lineStyledAt so hover (issue #739)
            // can underline the row without touching the selection fill.
            var base = p.thinking_body;
            if (hovered) base.ul_style = .single;
            try panel.lineStyledAt(surface, screen_row, label, ctx, panel.panel_margin_x, base);
        }
        if (m.snippet.len > 0 and surface.size.width > 24) {
            const desc_style = if (selected) p.selected_item else p.thinking_body;
            _ = panel.writeBorderTextEndingAt(surface, ctx, screen_row, surface.size.width -| 2, m.snippet, desc_style);
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

test "search content shows a no-matches row for a non-empty query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state: State = .{ .filter_empty = false };
    var content: Content = .{ .state = &state };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try content.widget().draw(ctx);
    var buf: [128]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, panel.readRow(&surface, 0, &buf), "No matching messages") != null);
}

test "search content shows a usage hint when the filter is empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state: State = .{ .filter_empty = true };
    var content: Content = .{ .state = &state };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 60, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try content.widget().draw(ctx);
    var buf: [128]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, panel.readRow(&surface, 0, &buf), "Type to search") != null);
}

test "State.cycleHit wraps at both ends and formats n/m counter" {
    const gpa = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(gpa);

    try state.hits.append(gpa, .{ .message_index = 0, .start = 1, .end = 4 });
    try state.hits.append(gpa, .{ .message_index = 2, .start = 5, .end = 8 });
    try state.hits.append(gpa, .{ .message_index = 2, .start = 10, .end = 13 });

    var cbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1/3", state.hitCounterText(&cbuf).?);

    const h1 = state.cycleHit(true).?;
    try std.testing.expectEqual(@as(u64, 2), h1.message_index);
    try std.testing.expectEqualStrings("2/3", state.hitCounterText(&cbuf).?);

    const h2 = state.cycleHit(true).?;
    try std.testing.expectEqual(@as(usize, 10), h2.start);
    const h_wrap_fwd = state.cycleHit(true).?;
    try std.testing.expectEqual(@as(u64, 0), h_wrap_fwd.message_index);

    const h_wrap_back = state.cycleHit(false).?;
    try std.testing.expectEqual(@as(usize, 10), h_wrap_back.start);
}

test "search content handles long role without panicking" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var state: State = .{ .filter_empty = false };
    defer state.deinit(gpa);
    try state.matches.append(gpa, .{
        .message_index = 1,
        .role = "r" ** 80,
        .snippet = try gpa.dupe(u8, "match"),
    });
    var content: Content = .{ .state = &state };
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 5 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const surface = try content.widget().draw(ctx);
    try std.testing.expect(surface.size.height > 0);
}
