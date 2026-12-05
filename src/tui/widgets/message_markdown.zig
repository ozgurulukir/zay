//! Agent-message markdown rendering (split from `message.zig`, issue #742):
//! renders cached `terminal_markdown` rows onto the card surface with
//! search/selection overlays and maps markdown styles onto the palette.

const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const message_mod = @import("message.zig");
const message_draw = @import("message_draw.zig");
const terminal_markdown = @import("terminal_markdown");
const tui_metrics = @import("../metrics.zig");
const tui_style = @import("../style.zig");

const log = std.log.scoped(.message_widget);

const MessageWidget = message_mod.MessageWidget;

/// Agent bodies at or below this size keep their fully rendered markdown cached
/// across frames (see `transcript_mod.RenderCache`). Larger bodies fall back to a
/// per-frame, viewport-bounded render so a giant message never materializes its
/// whole row list into a long-lived cache — preserving the draw-time OOM guard.
/// Defined in `tui_metrics` (SSOT) so the row-counting path gates on the same
/// threshold as the render path here.
const render_cache_max_bytes = tui_metrics.render_cache_max_bytes;

pub fn drawMarkdown(
    self: *MessageWidget,
    surface: *vxfw.Surface,
    selected: bool,
    row: *u16,
    ctx: vxfw.DrawContext,
) void {
    const p = self.palette;
    const text = self.message.agent.body;
    const content_width = @max(tui_metrics.effectiveContentWidth(surface.size.width, self.presentation.max_content_width), 1);

    const rows: []const terminal_markdown.Row = rows: {
        if (text.len > render_cache_max_bytes) {
            break :rows (terminal_markdown.renderLimited(ctx.arena, text, content_width, surface.size.height) catch |err| {
                log.debug("large markdown render failed; using plain text fallback error={s} body_bytes={d} width={d}", .{
                    @errorName(err),
                    text.len,
                    content_width,
                });
                message_draw.drawWrapped(surface, text, p.body, selected, row, ctx, 0, null, p, self.presentation.max_content_width);
                return;
            }).rows;
        }

        break :rows self.message.renderIncPtr().rowsArena(ctx.arena, text, content_width) catch |err| {
            log.debug("incremental markdown render failed; using plain text fallback error={s} body_bytes={d} width={d}", .{
                @errorName(err),
                text.len,
                content_width,
            });
            message_draw.drawWrapped(surface, text, p.body, selected, row, ctx, 0, null, p, self.presentation.max_content_width);
            return;
        };
    };

    // Search-hit ranges over the body (issue #484). Markdown spans borrow the
    // body bytes, so a span's absolute offset is `span.text.ptr - body.ptr`;
    // owned-text spans (stacked table keys) fall outside the body bounds and
    // simply never highlight.
    const match_spans: ?[]message_draw.StyleSpan = message_draw.overlaySpans(ctx.arena, text, self.search_query, self.active_search_range, self.selection_range, self.message.scanCachePtr().cachedPathTokens(ctx.arena, text), p);
    var code_block_index: u32 = 0;
    for (rows) |markdown_row| {
        if (row.* >= surface.size.height) return;
        var start_col = markdown_row.indent;
        for (markdown_row.spans) |span| {
            const span_addr = @intFromPtr(span.text.ptr);
            const text_addr = @intFromPtr(text.ptr);
            const span_offset = span_addr -| text_addr;
            const borrowed = span_addr >= text_addr and span_offset < text.len and span_offset + span.text.len <= text.len;
            // Link hover (issue #739): links are already underlined at rest
            // (`.link` maps to `ul_style = .single`), so the hover affordance
            // recolors the span to the selection accent. The per-URI hash
            // matches `writeTextWithLink`'s `id=` param, so hover and click
            // resolve the same region.
            var span_style = markdownStyle(span.style, p);
            if (span.link_url.len > 0 and self.hover_link_hash != 0 and std.hash.Wyhash.hash(0, span.link_url) == self.hover_link_hash) {
                span_style.fg = p.selected_item.fg;
            }
            var rel_buf: [message_draw.max_search_spans + 1]message_draw.StyleSpan = undefined;
            var rel_count: usize = 0;
            if (match_spans) |all| {
                if (borrowed) {
                    for (all) |range| {
                        const lo = @max(range.start, span_offset);
                        const hi = @min(range.end, span_offset + span.text.len);
                        if (lo < hi and rel_count < rel_buf.len) {
                            rel_buf[rel_count] = .{ .start = lo - span_offset, .end = hi - span_offset, .style = range.style };
                            rel_count += 1;
                        }
                    }
                }
            }
            message_draw.writeTextWithLink(surface, span.text, span_style, selected, row.*, ctx, start_col, span.link_url, rel_buf[0..rel_count], p);
            start_col +|= @intCast(@min(ctx.stringWidth(span.text), std.math.maxInt(u16)));
        }
        // Per-block copy chip (issue #737): while the pointer rests on a code
        // fence's header rule, a ` ⧉ copy` chip overwrites the rule's tail.
        // The overwrite never adds rows (row-count parity with countRows
        // holds) and never contributes bytes to mouse selection (the rule
        // spans are not borrowed body bytes, so hit-testing resolves past
        // them).
        const is_header = terminal_markdown.isCodeHeaderRow(markdown_row);
        if (is_header) {
            if (self.hover_code_block != null and self.hover_code_block.? == code_block_index) {
                drawCopyChip(surface, row.*, ctx, p);
            }
            code_block_index += 1;
        }
        row.* += 1;
    }
}

/// Display width of the header copy chip; `mouse_selection.codeBlockChipAt`
/// mirrors this for its click test.
const chip_width: u16 = 7; // " ⧉ copy"

fn drawCopyChip(surface: *vxfw.Surface, row: u16, ctx: vxfw.DrawContext, p: *const tui_style.Palette) void {
    const chip = " ⧉ copy";
    const col_limit = surface.size.width -| message_mod.ConversationLayout.right;
    var col = col_limit -| chip_width;
    var iter = ctx.graphemeIterator(chip);
    while (iter.next()) |grapheme| {
        if (col >= col_limit) break;
        const bytes = grapheme.bytes(chip);
        const width: u16 = @intCast(ctx.stringWidth(bytes));
        if (width == 0) continue;
        message_draw.writeCellOnCard(surface, col, row, .{
            .char = .{ .grapheme = bytes, .width = @intCast(width) },
            .style = .{ .fg = p.selected_item.fg },
        });
        col += width;
    }
}

fn markdownStyle(style: terminal_markdown.Style, p: *const tui_style.Palette) vaxis.Style {
    return switch (style) {
        .normal => p.body,
        .heading => p.markdown_heading,
        .heading_h2 => p.markdown_heading_h2,
        .heading_h3 => p.markdown_heading_h3,
        .quote => p.thinking_body,
        .list_marker => p.body,
        .task_marker => p.markdown_task_marker,
        .rule => p.markdown_rule,
        .table_border => p.thinking_body,
        .code_border => p.markdown_code_border,
        .code => p.markdown_code,
        // Copy body fg, keep the attribute. No `.bg` is set: like every palette
        // style it stays bg-less, and `writeCellOnCard` supplies the card bg at
        // write time. A bare `.bold`/`.italic` would otherwise drop
        // `.normal ==> p.body`'s fg and read as terminal-default.
        .strong => .{ .bold = true, .fg = p.body.fg },
        .emphasis => .{ .italic = true, .fg = p.body.fg },
        .strong_emphasis => .{ .bold = true, .italic = true, .fg = p.body.fg },
        .strikethrough => .{ .strikethrough = true, .fg = p.body.fg },
        .link => .{ .fg = p.model_status.fg, .ul_style = .single },
        .code_keyword => .{ .fg = p.skill.fg, .bold = true },
        .code_string => .{ .fg = p.tool.fg },
        .code_comment => .{ .fg = p.thinking_body.fg, .italic = true },
        .code_number => .{ .fg = p.user.fg },
        .code_type => p.markdown_code_type,
        .code_function => p.markdown_code_function,
        .code_constant => p.markdown_code_constant,
        .code_added => p.tool,
        .code_removed => p.tool_failed,
    };
}
