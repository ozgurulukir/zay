//! Interactive Slash Command Palette list widget.
//!
//! Renders filtered slash commands with scrollable ViewportWindow math,
//! category labels, and descriptions.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const panel = @import("panel.zig");
const tui_style = @import("../style.zig");
const config_mod = @import("../../config/config.zig");

pub const Entry = struct {
    name: []const u8,
    description: []const u8 = "",
    category: []const u8 = "",
};

pub const Content = struct {
    entries: []const Entry,
    filter: []const u8,
    selection: u32,
    scroll_top: u32 = 0,
    /// Hovered match index (issue #739), from the router's hover state.
    hover_row: ?u32 = null,
    highlight_enabled: bool = true,
    highlight_style: config_mod.FuzzyHighlightStyle = .accent,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *Content) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Content = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse 0;
        const height = ctx.max.height orelse 0;
        var surface = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), .{ .width = width, .height = height }, &.{});
        if (width == 0 or height == 0) return surface;
        panel.fillBackground(&surface, self.palette);

        try self.drawEntries(&surface, ctx);
        return surface;
    }

    fn drawEntries(self: *const Content, surface: *vxfw.Surface, ctx: vxfw.DrawContext) !void {
        const p = self.palette;
        const height = surface.size.height;
        if (height == 0) return;

        var matching_entries: std.ArrayList(ScoredEntry) = .empty;
        defer matching_entries.deinit(ctx.arena);
        try collectAndSortEntries(ctx.arena, self.entries, self.filter, &matching_entries);

        const rows = MatchRows{
            .entries = self.entries,
            .matches = matching_entries.items,
            .filter = self.filter,
            .highlight_enabled = self.highlight_enabled,
            .highlight_style = self.highlight_style,
            .palette = p,
        };
        _ = try panel.drawFlatPickerList(MatchRows, &rows, surface, ctx, .{
            .total_matches = @intCast(matching_entries.items.len),
            .selection = self.selection,
            .scroll_top = self.scroll_top,
            .hover_match = self.hover_row,
            .empty_message = "  No matching commands",
        }, p);
    }
};

/// Row renderer handed to `panel.drawFlatPickerList`: maps a sorted match
/// index back to its entry and draws the fuzzy-highlighted palette row.
const MatchRows = struct {
    entries: []const Entry,
    matches: []const ScoredEntry,
    filter: []const u8,
    highlight_enabled: bool,
    highlight_style: config_mod.FuzzyHighlightStyle,
    palette: *const tui_style.Palette,

    pub fn drawRow(self: *const MatchRows, surface: *vxfw.Surface, ctx: vxfw.DrawContext, match_idx: u32, screen_row: u16, selected: bool, hovered: bool) !void {
        const entry = self.entries[self.matches[match_idx].idx];
        try panel.drawFuzzyListRow(surface, screen_row, ctx, .{
            .prefix = "  /",
            .text = entry.name,
            .query = self.filter,
            .selected = selected,
            .hover = hovered,
            .start_col = 1,
            .trailing_mark = if (entry.description.len > 0 and surface.size.width > 24) entry.description else null,
            .highlight_enabled = self.highlight_enabled,
            .highlight_style = self.highlight_style,
            .palette = self.palette,
        });
    }
};

const ScoredEntry = struct {
    idx: usize,
    score: f64,

    fn lessThan(_: void, a: ScoredEntry, b: ScoredEntry) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.idx < b.idx;
    }
};

fn collectAndSortEntries(
    arena: std.mem.Allocator,
    entries: []const Entry,
    filter: []const u8,
    out: *std.ArrayList(ScoredEntry),
) !void {
    for (entries, 0..) |entry, idx| {
        if (panel.scoreCandidate(filter, entry.name, entry.description)) |score| {
            try out.append(arena, .{ .idx = idx, .score = score });
        }
    }
    std.mem.sort(ScoredEntry, out.items, {}, ScoredEntry.lessThan);
}

/// Resolve the index into `entries` for `selection` under `filter`, sharing
/// the exact scoring and tie-breaking order used by `Content.drawEntries`.
pub fn selectedEntryIndex(entries: []const Entry, filter: []const u8, selection: u32) ?usize {
    var buf: [256]ScoredEntry = undefined;
    var count: usize = 0;
    for (entries, 0..) |entry, idx| {
        if (panel.scoreCandidate(filter, entry.name, entry.description)) |score| {
            if (count < buf.len) {
                buf[count] = .{ .idx = idx, .score = score };
                count += 1;
            }
        }
    }
    if (count == 0) return null;
    const ranked = buf[0..count];
    std.mem.sort(ScoredEntry, ranked, {}, ScoredEntry.lessThan);
    if (selection < ranked.len) return ranked[selection].idx;
    if (ranked.len == 1) return ranked[0].idx;
    return null;
}

pub fn matchesCommandFilter(name: []const u8, description: []const u8, filter: []const u8) bool {
    if (filter.len == 0) return true;
    return panel.scoreCandidate(filter, name, description) != null;
}

test "matchesCommandFilter matches slash prefix, descriptions and fuzzy subsequences" {
    try std.testing.expect(matchesCommandFilter("settings", "View and edit settings", "set"));
    try std.testing.expect(matchesCommandFilter("help", "Show help guide", "guide"));
    try std.testing.expect(matchesCommandFilter("Settings", "View and edit settings", "stg"));
    try std.testing.expect(!matchesCommandFilter("clear", "Clear transcript", "xyz"));
}
