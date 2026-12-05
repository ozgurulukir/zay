//! Tool-call message rendering (split from `message.zig`, issue #742): tool
//! titles, tool bodies (plain/shell/diff/json parts), and the diff row painter
//! shared by tool bodies. No `App` references (INV-WIDGET-1).

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const message_mod = @import("message.zig");
const message_draw = @import("message_draw.zig");
const transcript_mod = @import("../../transcript.zig");
const parts_mod = @import("../../tools/parts.zig");
const tui_metrics = @import("../metrics.zig");
const tui_style = @import("../style.zig");
const token_scan = @import("../token_scan.zig");
const text_fit = @import("../text_fit.zig");

pub fn drawToolTitle(
    surface: *vxfw.Surface,
    message: transcript_mod.ToolView,
    style: vaxis.Style,
    selected: bool,
    loading_frame: u8,
    now_ms: i64,
    row: *u16,
    ctx: vxfw.DrawContext,
    p: *const tui_style.Palette,
    max_content_width: u16,
) !void {
    std.debug.assert(loading_frame < message_mod.loading_frames.len);
    // m6: prefer the precomputed formatted expanded title; fall back to the
    // raw expanded title, then the plain title, when it isn't set.
    const chosen = if (message.expanded)
        message.expanded_title_formatted orelse message.expanded_title orelse message.title
    else
        message.title;
    // Duration/exit suffix (issue #488): appended identically in the row
    // counter (metrics.toolTitleRowsForView) so wrap math matches.
    // Arena-allocated because `surface` cells borrow slices from `command`
    // until `vx.render` finishes after `drawToolTitle` returns.
    const suffix_buf = try ctx.arena.alloc(u8, 256);
    const command = message.titledWithSuffixAt(suffix_buf, toolCommandTitle(chosen), now_ms);
    const prefix = if (message.running) message_mod.loading_frames[loading_frame % message_mod.loading_frames.len] else toolIcon(command);
    const failed = !message.running and message.failed;
    const has_formatted = message.expanded and message.expanded_title_formatted != null;

    if (has_formatted) {
        const indent: u16 = 3;
        // name = first whitespace-delimited word; the rest is dimmed args.
        // A failed tool gets the "✗ " marker prepended (m5); its byte length
        // shifts the name/args spans so the accent mapping stays aligned.
        const marker_len: usize = if (failed) markerByteLen() else 0;
        const display_text = if (failed)
            try std.fmt.allocPrint(ctx.arena, "✗ {s}", .{command})
        else
            command;
        try drawStyledCommandTitle(surface, command, display_text, marker_len, prefix, style, selected, row, ctx, indent, p, max_content_width);
        return;
    }

    if (failed) {
        const marked = try std.fmt.allocPrint(ctx.arena, "✗ {s}", .{command});
        drawToolTitleWrapped(surface, prefix, marked, style, selected, row, ctx, p, max_content_width);
        return;
    }
    drawToolTitleWrapped(surface, prefix, command, style, selected, row, ctx, p, max_content_width);
}

/// Render a formatted command title with an accent name + dimmed args
/// (and an optional failed marker) through the shared styled wrapper.
fn drawStyledCommandTitle(
    surface: *vxfw.Surface,
    command: []const u8,
    display_text: []const u8,
    marker_len: usize,
    prefix: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    indent: u16,
    p: *const tui_style.Palette,
    max_content_width: u16,
) !void {
    const name_end = std.mem.indexOfScalar(u8, command, ' ') orelse command.len;
    const base = marker_len;
    var spans: [3]message_draw.StyleSpan = undefined;
    var n: usize = 0;
    if (marker_len > 0) {
        // The marker is byte `[0, marker_len)` in `display_text`.
        spans[n] = .{ .start = 0, .end = marker_len, .style = p.tool_failed };
        n += 1;
    }
    spans[n] = .{ .start = base, .end = base + name_end, .style = p.border_label };
    n += 1;
    if (name_end < command.len) {
        spans[n] = .{ .start = base + name_end, .end = base + command.len, .style = p.thinking_body };
        n += 1;
    }
    message_draw.drawWrappedStyled(surface, display_text, spans[0..n], style, prefix, null, selected, row, ctx, indent, p, max_content_width);
}

/// Byte length of the `✗ ` failure marker ("✗" is 3 UTF-8 bytes + 1 space).
fn markerByteLen() usize {
    return 4;
}

fn drawToolTitleWrapped(
    surface: *vxfw.Surface,
    prefix: []const u8,
    command: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    std.debug.assert(prefix.len > 0);
    const indent: u16 = 3;
    const content_width = tui_metrics.effectiveContentWidth(surface.size.width, max_content_width);
    const width = @max(content_width -| indent, 1);
    if (command.len == 0) {
        drawToolTitleLine(surface, prefix, "", style, selected, row, ctx, p);
        return;
    }

    var start: usize = 0;
    while (start < command.len) {
        const end = text_fit.wrappedLineEnd(command, start, width);
        const line_prefix = if (start == 0) prefix else "";
        drawToolTitleLine(surface, line_prefix, command[start..end], style, selected, row, ctx, p);
        start = text_fit.skipLinearWhitespace(command, end);
    }
}

fn drawToolTitleLine(
    surface: *vxfw.Surface,
    prefix: []const u8,
    command: []const u8,
    style: vaxis.Style,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    p: *const tui_style.Palette,
) void {
    if (row.* >= surface.size.height) return;
    if (prefix.len > 0) message_draw.writeText(surface, prefix, p.thinking_label, selected, row.*, ctx, 0, p);
    message_draw.writeText(surface, command, style, selected, row.*, ctx, 3, p);
    row.* += 1;
}

fn toolCommandTitle(title: []const u8) []const u8 {
    const prefix = "🛠  ";
    if (std.mem.startsWith(u8, title, prefix)) return title[prefix.len..];
    return title;
}

fn toolIcon(command: []const u8) []const u8 {
    if (containsWord(command, "write") or containsWord(command, "edit") or containsWord(command, "replace")) return "📝";
    if (containsWord(command, "read") or containsWord(command, "view")) return "👀";
    if (containsWord(command, "search") or containsWord(command, "grep") or containsWord(command, "find")) return "🔍";
    if (containsWord(command, "bash") or containsWord(command, "run") or containsWord(command, "exec")) return "⚡";
    return "🔧";
}

/// Case-insensitive whole-word search: the match must be bounded by
/// non-alphanumeric characters (or string edges) on both sides.
fn containsWord(haystack: []const u8, word: []const u8) bool {
    if (word.len > haystack.len) return false;
    var i: usize = 0;
    while (i <= haystack.len - word.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(haystack[i .. i + word.len], word)) continue;
        if (i > 0 and std.ascii.isAlphanumeric(haystack[i - 1])) continue;
        const end = i + word.len;
        if (end < haystack.len and std.ascii.isAlphanumeric(haystack[end])) continue;
        return true;
    }
    return false;
}

pub fn drawToolBody(
    surface: *vxfw.Surface,
    message: transcript_mod.ToolView,
    scan_cache: *const transcript_mod.ScanCache,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    query: ?[]const u8,
    selection: ?[2]usize,
    p: *const tui_style.Palette,
    max_content_width: u16,
) !void {
    if (message.group_items.len > 0) {
        var buf: [256]u8 = undefined;
        for (message.group_items) |item| {
            const item_text = try ctx.arena.dupe(u8, tui_metrics.formatGroupItemRow(&buf, item));
            const item_style = if (item.failed) p.tool_failed else p.thinking_body;
            message_draw.drawBodyText(surface, item_text, item_style, selected, row, ctx, 0, null, query, null, selection, &.{}, p, max_content_width);
        }
        return;
    }
    if (message.parts.len > 0) {
        for (message.parts) |part| {
            switch (part.kind) {
                .text => drawToolTextSegment(surface, part.text, null, message.render, message.body_expanded_in_place, selected, row, ctx, query, selection, p, max_content_width),
                .diff => try drawWrappedDiff(surface, part.text, selected, row, ctx, p, max_content_width),
                .json => drawJson(surface, part, selected, row, ctx, p, max_content_width),
            }
        }
    } else if (message.body.len > 0) {
        switch (message.render) {
            .plain, .shell => drawToolTextSegment(surface, message.body, scan_cache, message.render, message.body_expanded_in_place, selected, row, ctx, query, selection, p, max_content_width),
            .diff => try drawWrappedDiff(surface, message.body, selected, row, ctx, p, max_content_width),
        }
    }
    if (message.stderr) |stderr| {
        message_draw.drawBodyText(surface, stderr, p.tool_failed, selected, row, ctx, 0, null, query, null, selection, &.{}, p, max_content_width);
    }
}

fn drawToolTextSegment(
    surface: *vxfw.Surface,
    text: []const u8,
    scan_cache: ?*const transcript_mod.ScanCache,
    render: transcript_mod.Render,
    expanded_in_place: bool,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    query: ?[]const u8,
    selection: ?[2]usize,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    if (tui_metrics.splitToolBodyHeadTail(text, expanded_in_place)) |ht| {
        var fbuf: [96]u8 = undefined;
        const formatted_footer = tui_metrics.formatTruncationFooter(&fbuf, ht.omitted_lines);
        const footer = ctx.arena.dupe(u8, formatted_footer) catch "… more lines · Enter to expand in place";
        drawToolStyledText(surface, ht.head, null, render, selected, row, ctx, query, selection, p, max_content_width);
        message_draw.drawWrapped(surface, footer, .{ .fg = p.thinking_body.fg, .dim = true }, selected, row, ctx, 0, null, p, max_content_width);
        drawToolStyledText(surface, ht.tail, null, render, selected, row, ctx, query, selection, p, max_content_width);
        return;
    }
    drawToolStyledText(surface, text, scan_cache, render, selected, row, ctx, query, selection, p, max_content_width);
}

fn drawToolStyledText(
    surface: *vxfw.Surface,
    text: []const u8,
    scan_cache: ?*const transcript_mod.ScanCache,
    render: transcript_mod.Render,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    query: ?[]const u8,
    selection: ?[2]usize,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    const path_tokens = if (scan_cache) |sc| sc.cachedPathTokens(ctx.arena, text) else (token_scan.scanPathLineTokens(ctx.arena, text, 64) catch &.{});
    if (render != .shell) {
        message_draw.drawBodyText(surface, text, p.thinking_body, selected, row, ctx, 0, null, query, null, selection, path_tokens, p, max_content_width);
        return;
    }
    const tokens = if (scan_cache) |sc| sc.cachedShellDiagnostics(ctx.arena, text) else (token_scan.scanShellDiagnostics(ctx.arena, text, 64) catch &.{});
    const overlays = message_draw.overlaySpans(ctx.arena, text, query, null, selection, path_tokens, p) orelse &.{};
    if (tokens.len == 0 and overlays.len == 0) {
        message_draw.drawWrapped(surface, text, p.thinking_body, selected, row, ctx, 0, null, p, max_content_width);
        return;
    }
    const spans = ctx.arena.alloc(message_draw.StyleSpan, tokens.len + overlays.len) catch {
        message_draw.drawWrapped(surface, text, p.thinking_body, selected, row, ctx, 0, null, p, max_content_width);
        return;
    };
    var idx: usize = 0;
    for (tokens) |tok| {
        const tok_style: vaxis.Style = switch (tok.kind) {
            .err => .{ .fg = p.tool_failed.fg, .bold = true },
            .warn => .{ .fg = p.notice.fg, .bold = true },
            .path_line => .{ .fg = p.model_status.fg, .bold = true, .ul_style = .single },
        };
        spans[idx] = .{ .start = tok.start, .end = tok.end, .style = tok_style };
        idx += 1;
    }
    for (overlays) |ov| {
        spans[idx] = ov;
        idx += 1;
    }
    message_draw.drawWrappedStyled(surface, text, spans[0..idx], p.thinking_body, "", null, selected, row, ctx, 0, p, max_content_width);
}

/// Map a JSON token kind to a vaxis style using the existing palette.
fn jsonTokenStyle(kind: parts_mod.JsonTokenKind, p: *const tui_style.Palette) vaxis.Style {
    return switch (kind) {
        .key => p.border_label,
        .string => p.markdown_code,
        .number => p.user,
        .boolean => p.skill,
        .null => p.thinking_label,
        .punctuation => p.thinking_body,
    };
}

/// Render a `.json` part with per-token syntax highlighting through the shared
/// styled wrapper. Non-token bytes (whitespace, indentation) read as the muted
/// default body style.
pub fn drawJson(
    surface: *vxfw.Surface,
    part: parts_mod.Part,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    p: *const tui_style.Palette,
    max_content_width: u16,
) void {
    const styles = ctx.arena.alloc(message_draw.StyleSpan, part.spans.len) catch return;
    for (part.spans, 0..) |span, i| {
        styles[i] = .{ .start = span.start, .end = span.end, .style = jsonTokenStyle(span.kind, p) };
    }
    message_draw.drawWrappedStyled(surface, part.text, styles, p.thinking_body, "", null, selected, row, ctx, 0, p, max_content_width);
}

pub fn drawWrappedDiff(
    surface: *vxfw.Surface,
    text: []const u8,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
    p: *const tui_style.Palette,
    max_content_width: u16,
) !void {
    const content_width = tui_metrics.effectiveContentWidth(surface.size.width, max_content_width);
    const width = @max(content_width, 1);
    if (text.len == 0) {
        message_draw.drawLine(surface, "", p.thinking_body, selected, row, ctx, 0, null, p);
        return;
    }

    var line_start: usize = 0;
    while (line_start <= text.len) {
        const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line = text[line_start..line_end];
        const style = diffLineStyle(line, p);
        const expanded = expandDiffTabs(ctx.arena, line) catch line;
        message_draw.drawWrappedHardLine(surface, expanded, style, selected, row, ctx, 0, null, width, p);
        if (line_end == text.len) break;
        line_start = line_end + 1;
    }
}

fn expandDiffTabs(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, line, '\t') == null) return line;
    return std.mem.replaceOwned(u8, arena, line, "\t", "    ");
}

fn diffLineStyle(line: []const u8, p: *const tui_style.Palette) vaxis.Style {
    if (line.len == 0) return p.thinking_body;
    if (std.mem.startsWith(u8, line, "@@")) return p.diff_hunk;
    if (std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ ")) {
        return p.diff_file_header;
    }
    return switch (line[0]) {
        '+' => p.tool,
        '-' => p.tool_failed,
        else => p.thinking_body,
    };
}
