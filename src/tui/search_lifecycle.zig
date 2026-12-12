//! Transcript search lifecycle: open/close, match-list rebuild, and Enter-jump.
//! Free functions taking `*App`, extracted into their own module so `tui.zig`
//! stays lean. The overlay widget + pure scan live in `widgets/search.zig`.

const std = @import("std");

const tui = @import("../tui.zig");
const mouse_selection = @import("mouse_selection.zig");
const panel = @import("widgets/panel.zig");
const search_widget = @import("widgets/search.zig");
const ConversationLayout = @import("widgets/message.zig").ConversationLayout;
const terminal_markdown = @import("terminal_markdown");
const tui_metrics = @import("metrics.zig");
const transcript_nav = @import("transcript_nav.zig");

const App = tui.App;

/// Open the transcript-search overlay. The palette input owns the query; a
/// leading `/` in it routes to the command menu (see `shouldOpenCommandMenuForSlash`).
pub fn openSearch(app: *App) !void {
    app.pickers.search.reset(app.gpa, false);
    app.setMode(.search);
    try rebuildMatches(app, "");
}

pub fn closeSearch(app: *App) void {
    app.pickers.search.reset(app.gpa, false);
    app.setMode(.normal);
}

/// Jump to the selected match: pin the transcript selection, disable
/// auto-scroll (the next draw's `syncCursor` scrolls the list to it), and leave
/// search mode. Mirrors the at-mention Enter-jump pattern.
pub fn acceptSearchSelection(app: *App) !void {
    const state = &app.pickers.search;
    if (state.selection >= state.matches.items.len) return;
    const match = state.matches.items[state.selection];
    state.active_hit = 0;
    for (state.hits.items, 0..) |hit, hi| {
        if (hit.message_index == match.message_index and hit.start == match.start) {
            state.active_hit = hi;
            break;
        }
    }
    if (app.thread.transcript.sliceIndex(match.message_index)) |slice| {
        app.thread.transcript.select(@intCast(slice));
        app.setThreadAutoScroll(false);
        scrollMatchIntoView(app, match);
    }
    // Keep the query and hit list alive so the transcript keeps highlighting
    // and cycling hits after the jump (#484/#502).
    app.pickers.search.reset(app.gpa, true);
    app.setMode(.normal);
}

/// Move the active search hit forward or backward across messages, wrapping
/// at both ends of the document (#502).
pub fn cycleSearchMatch(app: *App, forward: bool) bool {
    const hit = app.pickers.search.cycleHit(forward) orelse return false;
    if (app.thread.transcript.sliceIndex(hit.message_index)) |slice| {
        app.thread.transcript.select(@intCast(slice));
        app.setThreadAutoScroll(false);
        scrollMatchIntoView(app, .{
            .message_index = hit.message_index,
            .role = "",
            .snippet = "",
            .start = hit.start,
            .end = hit.end,
        });
    }
    return true;
}

/// Scroll the selected message so the matched row is inside the viewport.
/// Rows above the hit are counted with the same counters the row cache uses
/// (markdown countRows for agent bodies, the byte-based textRows for plain
/// kinds) at the live transcript width, then clamped to the message height.
fn scrollMatchIntoView(app: *App, match: search_widget.Match) void {
    const slice = app.thread.transcript.sliceIndex(match.message_index) orelse return;
    const message = &app.thread.transcript.messages.items[slice];
    const body: []const u8 = switch (message.*) {
        .user => |m| m.body,
        .agent => |m| m.body,
        .skill => |m| m.body,
        .notice => |m| m.body,
        .success => |m| m.body,
        .info => |m| m.body,
        .thinking => |m| m.body,
        else => return,
    };
    if (match.start > body.len) return;
    // Use the same border-inset viewport that hit-testing uses, so split-mode
    // row counting at the drawn width matches where the match is actually
    // highlighted (#779). Falls back to the thread's render width before the
    // first frame has computed geometry.
    const vp_w = if (mouse_selection.transcriptViewport(app)) |vp| vp.view_width else app.thread.transcript_view_width;
    const view_width = if (vp_w > 0) vp_w else app.thread.transcript_view_width;
    const width = ConversationLayout.contentWidth(view_width, app.presentation.max_content_width);
    var rows_before: u16 = switch (message.*) {
        .agent => terminal_markdown.countRows(std.heap.page_allocator, body[0..match.start], width),
        else => tui_metrics.textRows(body[0..match.start], width),
    };
    // One title row above the body (see messageRowsCached's +1).
    rows_before += 1;
    const total_rows = tui_metrics.messageRowsCached(message, width, app.presentation);
    const offset = @min(rows_before, total_rows -| 1);
    transcript_nav.setSelectedMessageOffset(app, @intCast(slice), offset);
}

/// Rebuild the match list from the current transcript for `filter`, in document
/// order (oldest → newest). Empty filter clears the list (the overlay shows a
/// usage hint). O(total bytes) per keystroke, which is fine at transcript
/// scale; if a session ever grows past ~10k messages, move this scan behind the
/// same background-job pattern as `model_loader_job.zig` — noted, not built
/// (YAGNI).
///
/// Retained-window contract (#833, decided): this scan — and therefore
/// Ctrl+F search — covers only the retained transcript slice
/// (`transcript.messages`). Rows evicted by the retained-row cap are
/// unreachable here by design, matching #823's "display history is allowed
/// to forget" model: agent history and session persistence keep the full
/// record, and `rebuildTranscriptRows` can rebuild the display from it.
/// Matches carry absolute indices (`base_index` + slice), so a hit on an
/// evicted row would be a safe no-op jump anyway; we simply never mint
/// one. Full-history search would mean searching agent history on demand
/// and materializing/restoring the row — deferred unless the product call
/// flips; raising `tui.maxRetainedMessages` (including `0` = unbounded)
/// widens this scan's window.
pub fn rebuildMatches(app: *App, filter: []const u8) !void {
    const state = &app.pickers.search;
    // `reset` frees the previous rebuild's owned snippets before clearing.
    state.reset(app.gpa, false);
    state.filter_empty = filter.len == 0;
    // Own the query so the transcript draw path can highlight hits after the
    // accept jump (a realloc of the palette input's buffer would dangle a
    // borrow).
    if (state.query) |q| app.gpa.free(q);
    state.query = if (filter.len > 0) try app.gpa.dupe(u8, filter) else null;
    if (filter.len == 0) return;

    const messages = app.thread.transcript.messages.items;
    const base_index = app.thread.transcript.base_index;
    for (messages, 0..) |message, index| {
        const absolute_index = base_index + @as(u64, @intCast(index));
        const src = search_widget.searchable(message) orelse continue;
        const body_match = firstMatchingLine(src.body, filter);
        if (panel.containsIgnoreCase(src.title, filter) or body_match != null) {
            // Collect all body hits in document order for n/N cycling (#502).
            var per_msg: usize = 0;
            var pos: usize = 0;
            while (pos + filter.len <= src.body.len and state.hits.items.len < search_widget.max_hits and per_msg < 32) {
                if (std.ascii.eqlIgnoreCase(src.body[pos .. pos + filter.len], filter)) {
                    try state.hits.append(app.gpa, .{
                        .message_index = absolute_index,
                        .start = pos,
                        .end = pos + filter.len,
                    });
                    per_msg += 1;
                    pos += filter.len;
                } else {
                    pos += 1;
                }
            }
            // Byte range of the first hit inside the body (highlight +
            // scroll-to-match); zero when only the title matched.
            const range: ByteRange = if (body_match != null) firstMatchRange(src.body, filter) else .{ .start = 0, .end = 0 };
            // Dup the snippet: the transcript keeps streaming while the overlay
            // is open, and a realloc of the source body would dangle a borrow.
            const snippet = try app.gpa.dupe(u8, body_match orelse src.title);
            errdefer app.gpa.free(snippet);
            try state.matches.append(app.gpa, .{
                .message_index = absolute_index,
                .role = src.role,
                .snippet = snippet,
                .start = range.start,
                .end = range.end,
            });
        }
    }
}

/// Byte range `[start, end)` of the first case-insensitive `filter` hit in
/// `text`. Returns zeroes when there is no hit.
const ByteRange = struct { start: usize, end: usize };

fn firstMatchRange(text: []const u8, filter: []const u8) ByteRange {
    if (filter.len == 0 or filter.len > text.len) return .{ .start = 0, .end = 0 };
    var i: usize = 0;
    while (i + filter.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + filter.len], filter)) {
            return .{ .start = i, .end = i + filter.len };
        }
    }
    return .{ .start = 0, .end = 0 };
}

/// The first line of `text` containing `filter`, or null. Split on `\n`; each
/// line is searched case-insensitively.
fn firstMatchingLine(text: []const u8, filter: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (panel.containsIgnoreCase(line, filter)) return line;
    }
    return null;
}

test "rebuildMatches records byte ranges and keeps the query after accept" {
    const gpa = std.testing.allocator;
    // This test exercises the pure pieces: range finding + state ownership
    // (the full accept path needs a scripted-turn App fixture, covered by the
    // router tests).
    try std.testing.expectEqual(ByteRange{ .start = 4, .end = 10 }, firstMatchRange("abc needle def", "NEEDLE"));
    try std.testing.expectEqual(ByteRange{ .start = 0, .end = 0 }, firstMatchRange("abc", ""));
    try std.testing.expectEqual(ByteRange{ .start = 0, .end = 0 }, firstMatchRange("short", "much longer query"));

    var state: search_widget.State = .{};
    defer state.deinit(gpa);
    state.query = try gpa.dupe(u8, "needle");
    // keep_query=true must preserve it across a reset (the accept path).
    state.reset(gpa, true);
    try std.testing.expect(state.query != null);
    state.reset(gpa, false);
    try std.testing.expect(state.query == null);
}

test "search matches are absolute after eviction; evicted jump is a safe no-op (#823)" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.thread.transcript.max_messages = 8;
    _ = try app.thread.transcript.append(gpa, .user, "you", "needle first");
    for (1..8) |i| {
        var buf: [24]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "row{d}", .{i});
        _ = try app.thread.transcript.append(gpa, .agent, "agent", body);
    }
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "needle last");
    try std.testing.expectEqual(@as(u64, 3), app.thread.transcript.base_index);

    try rebuildMatches(&app, "needle");
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.matches.items.len);
    // Absolute: slice 5 (retained len 6) + base 3 = 8, the row the user sees
    // labeled with its ever-increasing message number.
    try std.testing.expectEqual(@as(u64, 8), app.pickers.search.matches.items[0].message_index);
    try std.testing.expectEqual(@as(u64, 8), app.pickers.search.hits.items[0].message_index);

    // Navigating to a retained match selects its slice position.
    try app.acceptSearchSelection();
    try std.testing.expectEqual(@as(?u32, 5), app.thread.transcript.selected);

    // A stale (evicted) match address navigates nowhere but never panics:
    // restore a synthetic evicted hit and cycle through it.
    try app.pickers.search.hits.append(gpa, .{ .message_index = 0, .start = 0, .end = 6 });
    app.pickers.search.active_hit = app.pickers.search.hits.items.len - 1;
    _ = cycleSearchMatch(&app, true);
    try std.testing.expectEqual(@as(?u32, 5), app.thread.transcript.selected);
}

test "search covers only the retained window after eviction (#833 contract)" {
    const agent_mod = @import("../agent.zig");
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    // Two needles, far apart: the first must be evicted by the cap, the
    // second retained. The retained-only contract (#833) says the scan
    // mints a match for the second only — the evicted row is unreachable
    // by design (agent history keeps the full record regardless).
    app.thread.transcript.max_messages = 8;
    _ = try app.thread.transcript.append(gpa, .user, "you", "needle evicted soon");
    for (0..12) |i| {
        var buf: [24]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "filler{d}", .{i});
        _ = try app.thread.transcript.append(gpa, .agent, "agent", body);
    }
    _ = try app.thread.transcript.append(gpa, .agent, "agent", "needle retained");
    try std.testing.expect(app.thread.transcript.base_index > 0);

    try rebuildMatches(&app, "needle");
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.matches.items.len);
    try std.testing.expect(std.mem.indexOf(u8, app.pickers.search.matches.items[0].snippet, "retained") != null);
    try std.testing.expectEqual(@as(usize, 1), app.pickers.search.hits.items.len);
}
