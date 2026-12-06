//! The status bar widget: right-aligned telemetry segments (velocity, meter,
//! model status).
//!
//! Composed from vxfw layout widgets (`FlexRow`, `Text`, `SizedBox`) so the
//! bar degrades gracefully on narrow terminals: velocity drops first, meter
//! second, model status always visible (ellipsis-truncated if it alone exceeds
//! width).

const std = @import("std");

const text_fit = @import("../text_fit.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const tui_style = @import("../style.zig");

const Palette = tui_style.Palette;

/// What a click on a segment opens (issue #746). `none` segments are
/// informational; the router dispatches the rest to their pickers.
pub const StatusBarTarget = enum { none, model, lanes };

/// A single status bar segment descriptor.
pub const Segment = struct {
    text: []const u8,
    style: vaxis.Style,
    width: u16,
    gap_before: u16 = 1,
    target: StatusBarTarget = .none,
};

/// Priority ranking for extensible status bar segments.
/// When terminal width shrinks, lower priority segments drop first.
pub const SegmentPriority = enum(u8) {
    critical = 0, // Must always remain visible (e.g. status/model indicator, truncated if needed)
    high = 1, // High importance (e.g. context meter, lane indicator)
    medium = 2, // Medium importance (e.g. token velocity, git branch, background jobs)
    low = 3, // Low importance (e.g. session title, cwd path, secondary hints)
};

pub const BarSegment = struct {
    id: []const u8 = "",
    text: []const u8,
    /// Compact fallback tried before the segment is dropped on narrow widths
    /// (issue #746). Null segments drop as before.
    compact_text: ?[]const u8 = null,
    style: vaxis.Style = .{},
    priority: SegmentPriority = .medium,
    gap_before: u16 = 1,
    target: StatusBarTarget = .none,
};

/// The result of `layoutStatusBar` or `layoutSegments`: which segments survive
/// and their combined width.
pub const Layout = struct {
    segments: []const Segment,
    total_width: u16,
};

/// One clickable segment rect, recorded at draw time (issue #746). `row` is
/// the absolute screen row of the bar (the input top border); columns are in
/// the same coordinate space the lanes chip uses.
pub const SegmentRect = struct {
    target: StatusBarTarget,
    row: u16,
    col_start: u16,
    col_end: u16,

    pub fn containsCol(self: SegmentRect, col: i16) bool {
        if (col < 0) return false;
        const c: u16 = @intCast(col);
        return c >= self.col_start and c < self.col_end;
    }
};

/// Click-target rectangles for one frame. The widget writes these through a
/// pointer at draw time (the `blackhole_visible` write-back pattern): layout
/// depends on per-frame segment text, so pre-draw geometry cannot know it.
pub const StatusBarHits = struct {
    pub const max_segments: usize = 8;
    rects: [max_segments]SegmentRect = undefined,
    count: usize = 0,

    pub fn targetAt(self: *const StatusBarHits, row: u16, col: i16) ?StatusBarTarget {
        for (self.rects[0..self.count]) |rect| {
            if (rect.row == row and rect.containsCol(col)) return rect.target;
        }
        return null;
    }
};

/// Generalized priority-based status bar segment layout.
/// Progressively drops lower-priority segments when available columns are constrained.
const LayoutAttempt = enum { full, compact };

/// The text a segment renders in a given attempt, or null when it renders
/// nothing at all.
///
/// This is THE text-selection predicate: `measure.needed`, `countActive`, and
/// the fill loop in `layoutSegments` must agree exactly, because the fill loop
/// writes into a buffer that `countActive` sized. When they drifted apart the
/// buffer was left with undefined tail entries (#765). Centralizing it here
/// makes a future edit to the compact rule impossible to apply to only one of
/// the three call sites (#791).
fn selectSegmentText(cand: BarSegment, attempt: LayoutAttempt) ?[]const u8 {
    const text = switch (attempt) {
        .full => cand.text,
        .compact => if (cand.priority == .critical) cand.text else (cand.compact_text orelse cand.text),
    };
    return if (text.len == 0) null else text;
}

/// The rendered cell width of a selected segment, or 0 when it is skipped
/// because it measures empty.
fn segmentWidth(cand: BarSegment, attempt: LayoutAttempt) u16 {
    const text = selectSegmentText(cand, attempt) orelse return 0;
    return @intCast(@min(text_fit.measure(text), std.math.maxInt(u16)));
}

pub fn layoutSegments(
    arena: std.mem.Allocator,
    available_width: u16,
    candidates: []const BarSegment,
) Layout {
    if (available_width == 0 or candidates.len == 0) {
        return .{ .segments = &.{}, .total_width = 0 };
    }

    const measure = struct {
        fn needed(cands: []const BarSegment, ceiling: u8, attempt: LayoutAttempt) u16 {
            var active_count: usize = 0;
            var total: u16 = 0;
            for (cands) |cand| {
                if (@intFromEnum(cand.priority) > ceiling) continue;
                const w = segmentWidth(cand, attempt);
                if (w == 0) continue;
                const gap: u16 = if (active_count > 0) cand.gap_before else 0;
                total +|= gap +| w;
                active_count += 1;
            }
            return total;
        }
    };

    var priority_ceiling: u8 = @intFromEnum(SegmentPriority.low);
    while (true) {
        // Compact fallback (issue #746): at each priority level, try the full
        // forms first, then the compact forms, and only then drop the level.
        var attempt: LayoutAttempt = .full;
        while (true) {
            const needed_width = measure.needed(candidates, priority_ceiling, attempt);
            if (needed_width <= available_width) {
                const active_count = countActive(candidates, priority_ceiling, attempt);
                if (active_count == 0) return .{ .segments = &.{}, .total_width = 0 };
                const segs = arena.alloc(Segment, active_count) catch return .{ .segments = &.{}, .total_width = 0 };
                var idx: usize = 0;
                var drawn_width: u16 = 0;
                for (candidates) |cand| {
                    if (@intFromEnum(cand.priority) > priority_ceiling) continue;
                    const text = selectSegmentText(cand, attempt) orelse continue;
                    const w = segmentWidth(cand, attempt);
                    // Same predicate as `countActive`/`measure.needed`: a
                    // non-empty but zero-width segment must be skipped here too,
                    // or `idx` overruns the `active_count`-sized buffer in
                    // ReleaseFast (the assert this replaces was compiled out).
                    if (w == 0) continue;
                    const gap: u16 = if (idx > 0) cand.gap_before else 0;
                    segs[idx] = .{ .text = text, .style = cand.style, .width = w, .gap_before = gap, .target = cand.target };
                    drawn_width +|= gap +| w;
                    idx += 1;
                }
                return .{ .segments = segs, .total_width = drawn_width };
            }
            if (attempt == .full) {
                attempt = .compact;
                continue;
            }
            break;
        }

        if (priority_ceiling > 0) {
            priority_ceiling -= 1;
        } else {
            // Even critical segments alone exceed available_width:
            // Truncate the first critical segment to available_width
            for (candidates) |cand| {
                if (cand.text.len == 0) continue;
                if (cand.priority == .critical) {
                    const segs = arena.alloc(Segment, 1) catch return .{ .segments = &.{}, .total_width = 0 };
                    segs[0] = .{ .text = cand.text, .style = cand.style, .width = available_width };
                    return .{ .segments = segs, .total_width = available_width };
                }
            }
            return .{ .segments = &.{}, .total_width = 0 };
        }
    }
}

fn countActive(candidates: []const BarSegment, ceiling: u8, attempt: LayoutAttempt) usize {
    var active_count: usize = 0;
    for (candidates) |cand| {
        if (@intFromEnum(cand.priority) > ceiling) continue;
        // `segmentWidth` is the same predicate `measure.needed` and the fill
        // loop use, so the buffer this sizes can never be over- or under-filled.
        if (segmentWidth(cand, attempt) == 0) continue;
        active_count += 1;
    }
    return active_count;
}

/// Transparent 1x1 spacer widget: lets the border `─` show through the gap
/// between the left block and the meter.
const spacer_dummy: u8 = 0;
const spacer_widget = vxfw.Widget{
    .userdata = @ptrCast(@constCast(&spacer_dummy)),
    .drawFn = drawSpacer,
};

fn drawSpacer(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    return vxfw.Surface{
        .size = .{ .width = 1, .height = 1 },
        .widget = spacer_widget,
        .buffer = &.{},
        .children = &.{},
    };
}

/// Compute which status bar segments survive within `available_width`.
///
/// Priority: status always (ellipsized if alone and too wide); add meter if it
/// fits; add velocity if it fits after that. The left block (velocity+status or
/// just one of them) is separated from the meter by a 1-cell gap.
///
/// Pure: no I/O.
pub fn layoutStatusBar(
    arena: std.mem.Allocator,
    available_width: u16,
    velocity_text: []const u8,
    meter_text: []const u8,
    meter_style: vaxis.Style,
    status_text: []const u8,
    status_style: vaxis.Style,
) Layout {
    if (available_width == 0) {
        return .{ .segments = &.{}, .total_width = 0 };
    }

    const status_width: u16 = @intCast(@min(text_fit.measure(status_text), std.math.maxInt(u16)));
    const meter_width: u16 = @intCast(@min(text_fit.measure(meter_text), std.math.maxInt(u16)));
    const velocity_width: u16 = @intCast(@min(text_fit.measure(velocity_text), std.math.maxInt(u16)));

    const has_velocity = velocity_text.len > 0 and velocity_width > 0;
    const has_status = status_text.len > 0 and status_width > 0;
    const has_meter = meter_text.len > 0 and meter_width > 0;

    const full_left_width: u16 = if (has_velocity and has_status)
        velocity_width +| 2 +| status_width
    else if (has_velocity)
        velocity_width
    else
        status_width;

    const gap_width: u16 = if (has_meter and full_left_width > 0) 1 else 0;
    const all_three_width = full_left_width +| gap_width +| (if (has_meter) meter_width else 0);

    // 1. Check if all three (or whatever is present including velocity) fit.
    if (has_velocity and all_three_width <= available_width) {
        const left_text = if (has_status)
            std.fmt.allocPrint(arena, "{s}  {s}", .{ velocity_text, status_text }) catch status_text
        else
            velocity_text;

        var count: usize = 0;
        if (full_left_width > 0) count += 1;
        if (has_meter) count += 1;

        const segs = arena.alloc(Segment, count) catch return .{ .segments = &.{}, .total_width = 0 };
        var idx: usize = 0;
        if (full_left_width > 0) {
            segs[idx] = .{ .text = left_text, .style = status_style, .width = full_left_width };
            idx += 1;
        }
        if (has_meter) {
            segs[idx] = .{ .text = meter_text, .style = meter_style, .width = meter_width };
            idx += 1;
        }
        return .{
            .segments = segs,
            .total_width = all_three_width,
        };
    }

    // 2. Velocity dropped (or not present). Try status + meter.
    const status_gap_width: u16 = if (has_meter and has_status) 1 else 0;
    const status_meter_width = status_width +| status_gap_width +| (if (has_meter) meter_width else 0);

    if (has_meter and status_meter_width <= available_width) {
        var count: usize = 0;
        if (has_status) count += 1;
        count += 1; // meter

        const segs = arena.alloc(Segment, count) catch return .{ .segments = &.{}, .total_width = 0 };
        var idx: usize = 0;
        if (has_status) {
            segs[idx] = .{ .text = status_text, .style = status_style, .width = status_width };
            idx += 1;
        }
        segs[idx] = .{ .text = meter_text, .style = meter_style, .width = meter_width };
        return .{
            .segments = segs,
            .total_width = status_meter_width,
        };
    }

    // 3. Meter dropped (or not present). Try status only.
    if (status_width <= available_width) {
        if (!has_status) {
            return .{ .segments = &.{}, .total_width = 0 };
        }
        const segs = arena.alloc(Segment, 1) catch return .{ .segments = &.{}, .total_width = 0 };
        segs[0] = .{ .text = status_text, .style = status_style, .width = status_width };
        return .{
            .segments = segs,
            .total_width = status_width,
        };
    }

    // 4. Status alone exceeds available_width: truncate/ellipsize status.
    const segs = arena.alloc(Segment, 1) catch return .{ .segments = &.{}, .total_width = 0 };
    segs[0] = .{ .text = status_text, .style = status_style, .width = available_width };
    return .{
        .segments = segs,
        .total_width = available_width,
    };
}

/// A status-bar view model. Skill inventory text is rendered as a separate
/// status segment so metadata never changes transcript geometry or selection.
pub const StatusBarWidget = struct {
    status_text: []const u8 = "no model",
    meter_text: []const u8 = "",
    meter_style: ?vaxis.Style = null,
    velocity_text: []const u8 = "",
    /// Active durable skill names, when the TUI config opts into showing them.
    skill_inventory: []const []const u8 = &.{},
    /// Custom candidate segments overriding the default layout when non-empty.
    custom_segments: []const BarSegment = &.{},
    /// Write-back target for click rectangles (issue #746). When set, `draw`
    /// clears it and records one rect per laid-out segment with a non-`.none`
    /// target — exact by construction, since only the draw path knows the
    /// final per-frame layout.
    hit_out: ?*StatusBarHits = null,
    /// Absolute screen row of the bar (the input top border), used for the
    /// recorded rects.
    hit_row: u16 = 0,
    palette: *const tui_style.Palette = &tui_style.default_palette,

    pub fn widget(self: *StatusBarWidget) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = draw,
        };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *StatusBarWidget = @ptrCast(@alignCast(ptr));
        const max_width = ctx.max.width orelse ctx.min.width;
        const p = self.palette;

        const available_width = max_width -| 2;
        var status = self.status_text;
        var inventory: std.ArrayList(u8) = .empty;
        defer inventory.deinit(ctx.arena);
        if (self.skill_inventory.len > 0) {
            if (self.status_text.len > 0) {
                try inventory.appendSlice(ctx.arena, self.status_text);
                try inventory.appendSlice(ctx.arena, " · ");
            }
            try inventory.appendSlice(ctx.arena, "skills: ");
            for (self.skill_inventory, 0..) |name, index| {
                if (index > 0) try inventory.appendSlice(ctx.arena, ", ");
                try inventory.appendSlice(ctx.arena, name);
            }
            status = inventory.items;
        }
        const layout = if (self.custom_segments.len > 0)
            layoutSegments(ctx.arena, available_width, self.custom_segments)
        else
            layoutStatusBar(
                ctx.arena,
                available_width,
                self.velocity_text,
                self.meter_text,
                self.meter_style orelse p.model_status,
                status,
                p.model_status,
            );

        if (layout.segments.len == 0 or layout.total_width == 0) {
            return vxfw.Surface{
                .size = .{ .width = max_width, .height = 1 },
                .widget = self.widget(),
                .buffer = &.{},
                .children = &.{},
            };
        }

        const origin_col = (max_width -| 2) -| layout.total_width;

        // Record click rects at layout time (issue #746). Columns are bar-
        // local; `hit_row` comes from the frame build (the input top border).
        if (self.hit_out) |hits| {
            hits.* = .{};
            var col_cursor: u16 = origin_col;
            for (layout.segments, 0..) |seg, i| {
                if (i > 0) col_cursor +|= seg.gap_before;
                if (seg.target != .none and hits.count < StatusBarHits.max_segments) {
                    hits.rects[hits.count] = .{
                        .target = seg.target,
                        .row = self.hit_row,
                        .col_start = col_cursor,
                        .col_end = col_cursor +| seg.width,
                    };
                    hits.count += 1;
                }
                col_cursor +|= seg.width;
            }
        }

        const max_flex = layout.segments.len * 2;
        const flex_children = try ctx.arena.alloc(vxfw.FlexItem, max_flex);
        var child_count: usize = 0;

        for (layout.segments, 0..) |seg, i| {
            if (i > 0 and seg.gap_before > 0) {
                if (seg.gap_before == 1) {
                    flex_children[child_count] = .{ .widget = spacer_widget, .flex = 0 };
                } else {
                    const gap_box = try ctx.arena.create(vxfw.SizedBox);
                    gap_box.* = .{
                        .child = spacer_widget,
                        .size = .{ .width = seg.gap_before, .height = 1 },
                    };
                    flex_children[child_count] = .{ .widget = gap_box.widget(), .flex = 0 };
                }
                child_count += 1;
            }
            const text_widget = try ctx.arena.create(vxfw.Text);
            text_widget.* = .{
                .text = seg.text,
                .softwrap = false,
                .overflow = .ellipsis,
                .width_basis = .longest_line,
                .style = seg.style,
            };
            const box_widget = try ctx.arena.create(vxfw.SizedBox);
            box_widget.* = .{
                .child = text_widget.widget(),
                .size = .{ .width = seg.width, .height = 1 },
            };
            flex_children[child_count] = .{ .widget = box_widget.widget(), .flex = 0 };
            child_count += 1;
        }

        var flex_row: vxfw.FlexRow = .{ .children = flex_children[0..child_count] };
        const flex_surface = try flex_row.widget().draw(ctx);

        const child_buf = try ctx.arena.alloc(vxfw.SubSurface, 1);
        child_buf[0] = .{
            .origin = .{ .row = 0, .col = origin_col },
            .surface = flex_surface,
            .z_index = 0,
        };

        return vxfw.Surface{
            .size = .{ .width = max_width, .height = 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = child_buf,
        };
    }
};

// --- Tests ---

test "layoutStatusBar keeps all three when they fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const meter_style: vaxis.Style = .{ .fg = .{ .index = 2 } };
    const status_style: vaxis.Style = .{ .fg = .{ .index = 7 } };

    const layout = layoutStatusBar(
        arena.allocator(),
        50,
        "⚡ 5.0",
        "[███░░░] 50%",
        meter_style,
        "openai · gpt-4",
        status_style,
    );
    try std.testing.expectEqual(@as(usize, 2), layout.segments.len);
    try std.testing.expectEqualStrings("⚡ 5.0  openai · gpt-4", layout.segments[0].text);
    try std.testing.expectEqual(@as(u16, 22), layout.segments[0].width);
    try std.testing.expectEqualStrings("[███░░░] 50%", layout.segments[1].text);
    try std.testing.expectEqual(@as(u16, 12), layout.segments[1].width);
    try std.testing.expectEqual(@as(u16, 35), layout.total_width);
}

test "layoutStatusBar drops velocity when all three do not fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const meter_style: vaxis.Style = .{ .fg = .{ .index = 2 } };
    const status_style: vaxis.Style = .{ .fg = .{ .index = 7 } };

    // available_width = 30: 34 (all three) doesn't fit, but 27 (status + gap + meter = 14 + 1 + 12) fits.
    const layout = layoutStatusBar(
        arena.allocator(),
        30,
        "⚡ 5.0",
        "[███░░░] 50%",
        meter_style,
        "openai · gpt-4",
        status_style,
    );
    try std.testing.expectEqual(@as(usize, 2), layout.segments.len);
    try std.testing.expectEqualStrings("openai · gpt-4", layout.segments[0].text);
    try std.testing.expectEqual(@as(u16, 14), layout.segments[0].width);
    try std.testing.expectEqualStrings("[███░░░] 50%", layout.segments[1].text);
    try std.testing.expectEqual(@as(u16, 12), layout.segments[1].width);
    try std.testing.expectEqual(@as(u16, 27), layout.total_width);
}

test "layoutStatusBar drops meter when meter+status do not fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const meter_style: vaxis.Style = .{ .fg = .{ .index = 2 } };
    const status_style: vaxis.Style = .{ .fg = .{ .index = 7 } };

    // available_width = 20: 27 (status + meter) doesn't fit, but 14 (status) fits.
    const layout = layoutStatusBar(
        arena.allocator(),
        20,
        "⚡ 5.0",
        "[███░░░] 50%",
        meter_style,
        "openai · gpt-4",
        status_style,
    );
    try std.testing.expectEqual(@as(usize, 1), layout.segments.len);
    try std.testing.expectEqualStrings("openai · gpt-4", layout.segments[0].text);
    try std.testing.expectEqual(@as(u16, 14), layout.segments[0].width);
    try std.testing.expectEqual(@as(u16, 14), layout.total_width);
}

test "layoutStatusBar truncates/ellipsizes status when alone and too wide" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const meter_style: vaxis.Style = .{ .fg = .{ .index = 2 } };
    const status_style: vaxis.Style = .{ .fg = .{ .index = 7 } };

    // available_width = 10: 14 (status) doesn't fit -> truncated to 10.
    const layout = layoutStatusBar(
        arena.allocator(),
        10,
        "⚡ 5.0",
        "[███░░░] 50%",
        meter_style,
        "openai · gpt-4",
        status_style,
    );
    try std.testing.expectEqual(@as(usize, 1), layout.segments.len);
    try std.testing.expectEqualStrings("openai · gpt-4", layout.segments[0].text);
    try std.testing.expectEqual(@as(u16, 10), layout.segments[0].width);
    try std.testing.expectEqual(@as(u16, 10), layout.total_width);
}

test "layoutStatusBar skips empty velocity and meter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const meter_style: vaxis.Style = .{ .fg = .{ .index = 2 } };
    const status_style: vaxis.Style = .{ .fg = .{ .index = 7 } };

    const layout = layoutStatusBar(
        arena.allocator(),
        20,
        "",
        "",
        meter_style,
        "openai · gpt-4",
        status_style,
    );
    try std.testing.expectEqual(@as(usize, 1), layout.segments.len);
    try std.testing.expectEqualStrings("openai · gpt-4", layout.segments[0].text);
    try std.testing.expectEqual(@as(u16, 14), layout.segments[0].width);
    try std.testing.expectEqual(@as(u16, 14), layout.total_width);
}

test "status bar rightmost segment lands at max_width - 3" {
    const gpa = std.testing.allocator;

    var widget: StatusBarWidget = .{
        .status_text = "openai · gpt-4o",
        .meter_text = "50k / 128k [39%]",
        .velocity_text = "10.0 tok/s",
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const max_width: u16 = 80;
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = max_width, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try widget.widget().draw(ctx);

    // The FlexRow is the only child, placed at origin.col = (max_width -| 2) -| total_width.
    try std.testing.expectEqual(@as(usize, 1), surface.children.len);
    const flex_origin = surface.children[0].origin.col;
    const available_width = max_width -| 2;
    const expected_origin = available_width -| surface.children[0].surface.size.width;
    try std.testing.expectEqual(expected_origin, flex_origin);

    // Rightmost segment's last cell = origin + width - 1 = max_width - 3.
    const rightmost_cell = flex_origin + surface.children[0].surface.size.width - 1;
    try std.testing.expectEqual(max_width -| 3, rightmost_cell);
}

test "StatusBarWidget keeps skill inventory opt-in at the view-model boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var hidden: StatusBarWidget = .{ .status_text = "model", .skill_inventory = &.{} };
    const hidden_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const hidden_surface = try hidden.widget().draw(hidden_ctx);
    try std.testing.expect(hidden_surface.children.len > 0);

    var shown: StatusBarWidget = .{ .status_text = "model", .skill_inventory = &.{"how"} };
    const shown_surface = try shown.widget().draw(hidden_ctx);
    try std.testing.expect(shown_surface.children.len > 0);
}

test "StatusBarWidget renders velocity during thinking activity" {
    const gpa = std.testing.allocator;

    var widget: StatusBarWidget = .{
        .status_text = "openai · gpt-4o",
        .velocity_text = "25.0 tok/s",
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const max_width: u16 = 80;
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = max_width, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try widget.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 1), surface.children.len);
    try std.testing.expect(surface.children[0].surface.size.width > 0);
}

test "layoutSegments drops segments according to priority when constrained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const candidates = [_]BarSegment{
        .{ .id = "lane", .text = "[1/2]", .priority = .high },
        .{ .id = "status", .text = "claude-3-5", .priority = .critical },
        .{ .id = "velocity", .text = "⚡ 45", .priority = .medium },
        .{ .id = "title", .text = "feature-auth", .priority = .low },
    };

    // Width 50: all 4 fit
    const full = layoutSegments(arena.allocator(), 50, &candidates);
    try std.testing.expectEqual(@as(usize, 4), full.segments.len);
    try std.testing.expectEqualStrings("[1/2]", full.segments[0].text);
    try std.testing.expectEqualStrings("feature-auth", full.segments[3].text);

    // Width 28: low priority ("feature-auth", len 12) drops first
    const med = layoutSegments(arena.allocator(), 28, &candidates);
    try std.testing.expectEqual(@as(usize, 3), med.segments.len);
    try std.testing.expectEqualStrings("[1/2]", med.segments[0].text);
    try std.testing.expectEqualStrings("claude-3-5", med.segments[1].text);
    try std.testing.expectEqualStrings("⚡ 45", med.segments[2].text);

    // Width 20: medium priority ("⚡ 45") drops next
    const high = layoutSegments(arena.allocator(), 20, &candidates);
    try std.testing.expectEqual(@as(usize, 2), high.segments.len);
    try std.testing.expectEqualStrings("[1/2]", high.segments[0].text);
    try std.testing.expectEqualStrings("claude-3-5", high.segments[1].text);

    // Width 12: high priority drops, only critical ("claude-3-5", len 10) survives
    const crit = layoutSegments(arena.allocator(), 12, &candidates);
    try std.testing.expectEqual(@as(usize, 1), crit.segments.len);
    try std.testing.expectEqualStrings("claude-3-5", crit.segments[0].text);

    // Width 6: critical segment is truncated to available width
    const trunc = layoutSegments(arena.allocator(), 6, &candidates);
    try std.testing.expectEqual(@as(usize, 1), trunc.segments.len);
    try std.testing.expectEqual(@as(u16, 6), trunc.segments[0].width);
}

test "layoutSegments falls back to compact text before dropping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const candidates = [_]BarSegment{
        .{ .id = "model", .text = "gpt-5.3 · connected", .priority = .critical, .target = .model },
        .{ .id = "lanes", .text = "3 lanes", .compact_text = "L3", .style = .{}, .priority = .high, .target = .lanes },
    };

    // Wide enough: full forms.
    const wide = layoutSegments(arena.allocator(), 60, &candidates);
    try std.testing.expectEqual(@as(usize, 2), wide.segments.len);
    try std.testing.expectEqualStrings("3 lanes", wide.segments[1].text);
    try std.testing.expectEqual(status_bar_target_lanes_sentinel, wide.segments[1].target);

    // Narrow: the lanes segment survives in compact form instead of dropping.
    const narrow = layoutSegments(arena.allocator(), 24, &candidates);
    try std.testing.expectEqual(@as(usize, 2), narrow.segments.len);
    try std.testing.expectEqualStrings("L3", narrow.segments[1].text);

    // Too narrow even for compacts: the low-priority segment drops entirely.
    const tiny = layoutSegments(arena.allocator(), 12, &candidates);
    var has_lanes = false;
    for (tiny.segments) |seg| {
        if (seg.target == .lanes) has_lanes = true;
    }
    try std.testing.expect(!has_lanes);
}

const status_bar_target_lanes_sentinel: StatusBarTarget = .lanes;

test "layoutSegments never leaks an undefined tail when compact text is empty" {
    // Regression for #765/#791: `countActive` sizes the segment buffer and the
    // fill loop writes into it. If the two ever disagree on the compact-text
    // predicate, the tail of the buffer is left undefined (or the fill
    // overflows). A segment whose compact text is `""` is the sharpest case:
    // it is "active" by priority but renders nothing.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const candidates = [_]BarSegment{
        .{ .id = "status", .text = "idle", .style = .{}, .priority = .critical },
        // Empty compact text: drops in the compact attempt even though its
        // priority would otherwise survive.
        .{ .id = "meter", .text = "ctx 12%", .compact_text = "", .style = .{}, .priority = .high, .target = .none },
        .{ .id = "lanes", .text = "3 lanes", .compact_text = "L3", .style = .{}, .priority = .high, .target = .lanes },
        .{ .id = "velocity", .text = "1.2k tok/s", .compact_text = "1.2k", .style = .{}, .priority = .low },
    };

    // Wide enough for everything: full forms, all four segments.
    const wide = layoutSegments(arena.allocator(), 60, &candidates);
    try std.testing.expectEqual(@as(usize, 4), wide.segments.len);

    // Narrow: the meter's compact form is empty, so it must vanish rather than
    // contribute a zero-width or undefined segment, and the lanes compact form
    // must still be laid out contiguously after it.
    const narrow = layoutSegments(arena.allocator(), 18, &candidates);
    var seen_empty_compact = false;
    var seen_lanes = false;
    var width_total: u16 = 0;
    for (narrow.segments, 0..) |seg, i| {
        // Every emitted segment must be fully initialized and non-empty: this
        // is what an undefined tail entry would violate.
        try std.testing.expect(seg.text.len > 0);
        try std.testing.expect(seg.width > 0);
        if (i == 0) try std.testing.expectEqual(@as(u16, 0), seg.gap_before);
        if (std.mem.eql(u8, seg.text, "ctx 12%")) seen_empty_compact = true;
        if (seg.target == .lanes) {
            seen_lanes = true;
            try std.testing.expectEqualStrings("L3", seg.text);
        }
        width_total +|= seg.width;
        if (i > 0) width_total +|= seg.gap_before;
    }
    // The empty-compact segment must be dropped, not emitted as a blank.
    try std.testing.expect(!seen_empty_compact);
    try std.testing.expect(seen_lanes);
    try std.testing.expectEqual(narrow.total_width, width_total);
    try std.testing.expect(narrow.total_width <= 18);
}

test "StatusBarWidget.draw records click rects for targeted segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    var hits: StatusBarHits = .{};
    var widget: StatusBarWidget = .{
        .custom_segments = &.{
            .{ .id = "model", .text = "model-x", .priority = .critical, .target = .model },
            .{ .id = "meter", .text = "ctx 42%", .priority = .high },
            .{ .id = "lanes", .text = "2 lanes", .priority = .high, .target = .lanes },
        },
        .hit_out = &hits,
        .hit_row = 7,
    };
    _ = try widget.widget().draw(ctx);

    try std.testing.expectEqual(@as(usize, 2), hits.count);
    // Both rects sit on the recorded row; the model rect is left of lanes.
    try std.testing.expectEqual(@as(u16, 7), hits.rects[0].row);
    try std.testing.expectEqual(@as(u16, 7), hits.rects[1].row);
    try std.testing.expect(hits.rects[0].col_end < hits.rects[1].col_start);
    try std.testing.expectEqual(StatusBarTarget.model, hits.targetAt(7, @intCast(hits.rects[0].col_start)).?);
    try std.testing.expectEqual(StatusBarTarget.lanes, hits.targetAt(7, @intCast(hits.rects[1].col_end - 1)).?);
    // A different row hits nothing.
    try std.testing.expect(hits.targetAt(6, @intCast(hits.rects[0].col_start)) == null);
}
