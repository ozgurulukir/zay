//! "Links in this message" picker (#504): lists every markdown and bare-URL
//! link in the selected transcript message, showing the full destination URL
//! and allowing keyboard-only users to copy or open any link.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const os = @import("../../os.zig");
const terminal_markdown = @import("terminal_markdown");
const panel = @import("panel.zig");
const tui_style = @import("../style.zig");
const text_fit = @import("../text_fit.zig");

/// Windows FFI: ShellExecuteW hands the URL to the registered handler
/// directly. The previous `cmd /c start` spawn let query-string `&`, `|`,
/// `^`, and `%` characters arrive as cmd syntax — Zig's argv quoting only
/// quotes on space/tab/quote, so an ordinary `?a=1&b=2` URL reached cmd.exe
/// unquoted. Same class as the browser-open fix in auth/codex.zig, which
/// carries the same comment.
const windows = if (os.is_windows) struct {
    const std_windows = std.os.windows;

    const coinit_apartment_threaded: u32 = 0x2;
    const coinit_disable_ole1_dde: u32 = 0x4;

    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) i32;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;

    extern "shell32" fn ShellExecuteW(
        hwnd: ?std_windows.HWND,
        operation: [*:0]const u16,
        file: [*:0]const u16,
        parameters: ?[*:0]const u16,
        directory: ?[*:0]const u16,
        show_command: i32,
    ) callconv(.winapi) isize;
} else struct {};

/// Injectable doubles for the Windows open path, mirroring auth/codex.zig's
/// test seam: the double only reports success when the URL arrived intact —
/// metacharacters included — proving they travel as URL data, not command text.
const test_windows = if (os.is_windows) struct {
    const std_windows = std.os.windows;

    threadlocal var com_initialized = false;

    fn reset() void {
        com_initialized = false;
    }

    fn coInitializeSuccess(_: ?*anyopaque, _: u32) callconv(.winapi) i32 {
        std.debug.assert(!com_initialized);
        com_initialized = true;
        return 0;
    }

    fn coUninitialize() callconv(.winapi) void {
        std.debug.assert(com_initialized);
        com_initialized = false;
    }

    fn shellExecuteWithMetacharacters(
        _: ?std_windows.HWND,
        _: [*:0]const u16,
        file: [*:0]const u16,
        _: ?[*:0]const u16,
        _: ?[*:0]const u16,
        _: i32,
    ) callconv(.winapi) isize {
        if (!com_initialized) return 31;

        var index: usize = 0;
        while (file[index] != 0) : (index += 1) {
            const c = file[index];
            if (c == '&' or c == '|' or c == '^') return 33;
        }
        return 31;
    }
} else struct {};

pub const LinkItem = struct {
    label: []u8,
    url: []u8,
};

pub const State = struct {
    items: std.ArrayList(LinkItem) = .empty,
    selection: u32 = 0,
    scroll: panel.ListScrollState = .{},

    pub fn reset(self: *State, gpa: std.mem.Allocator) void {
        for (self.items.items) |*item| {
            gpa.free(item.label);
            gpa.free(item.url);
        }
        self.items.clearRetainingCapacity();
        self.selection = 0;
        self.scroll = .{};
    }

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        self.reset(gpa);
        self.items.deinit(gpa);
        self.* = undefined;
    }

    pub fn loadFromBody(self: *State, gpa: std.mem.Allocator, body: []const u8) !void {
        self.reset(gpa);
        var rendered = try terminal_markdown.render(gpa, body, 1000);
        defer rendered.deinit(gpa);

        for (rendered.rows) |row| {
            for (row.spans) |span| {
                if (span.link_url.len == 0) continue;
                const trimmed_text = std.mem.trim(u8, span.text, " \t");
                if (trimmed_text.len == 0) continue;
                var existing_idx: ?usize = null;
                for (self.items.items, 0..) |item, i| {
                    if (std.mem.eql(u8, item.url, span.link_url)) {
                        existing_idx = i;
                        break;
                    }
                }
                if (existing_idx) |idx| {
                    const cur = self.items.items[idx].label;
                    if (!std.mem.eql(u8, cur, trimmed_text) and !std.mem.eql(u8, trimmed_text, span.link_url)) {
                        if (std.mem.eql(u8, cur, span.link_url)) {
                            const replaced = try gpa.dupe(u8, trimmed_text);
                            gpa.free(cur);
                            self.items.items[idx].label = replaced;
                        } else {
                            const joined = try std.fmt.allocPrint(gpa, "{s} {s}", .{ cur, trimmed_text });
                            gpa.free(cur);
                            self.items.items[idx].label = joined;
                        }
                    }
                    continue;
                }
                const label = try gpa.dupe(u8, trimmed_text);
                errdefer gpa.free(label);
                const url = try gpa.dupe(u8, span.link_url);
                errdefer gpa.free(url);
                try self.items.append(gpa, .{ .label = label, .url = url });
            }
        }
    }

    pub fn selectedUrl(self: *const State) ?[]const u8 {
        if (self.selection >= self.items.items.len) return null;
        return self.items.items[self.selection].url;
    }
};

/// Whether a transcript link may be handed to the platform opener. Delegates
/// to the leaf's canonical allow-list (`terminal_markdown.isAllowedHyperlinkUri`:
/// `http:`/`https:`/`mailto:` only, control-byte and length bounded) — the same
/// predicate that decides whether a markdown link becomes an OSC 8 cell link,
/// so the picker and the OSC 8 path can never drift (#814). `file://` is not
/// allowed: a transcript is untrusted content (LLM/tool output), and opening
/// it reaches OS file associations that can execute (Windows `ShellExecuteW`
/// on a `.bat`/`.lnk`/`.exe` target runs with no confirmation). Users can
/// still open local files from their terminal directly; security wins.
pub fn isAllowedOpenScheme(url: []const u8) bool {
    return terminal_markdown.isAllowedHyperlinkUri(url);
}

/// Open `url` in the platform's default handler. Never invokes a shell or
/// plugin bridge: macOS/POSIX exec the handler with the URL as one argv
/// element, and Windows hands it to the registered handler via ShellExecuteW.
pub fn openUrlInPlatform(gpa: std.mem.Allocator, io: std.Io, url: []const u8) !void {
    if (!isAllowedOpenScheme(url)) return error.DisallowedUrlScheme;
    if (comptime os.is_windows) return openUrlWindowsWith(gpa, url, windows.CoInitializeEx, windows.CoUninitialize, windows.ShellExecuteW);
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = child.wait(io) catch {};
}

fn openUrlWindowsWith(
    gpa: std.mem.Allocator,
    url: []const u8,
    co_initialize: anytype,
    co_uninitialize: anytype,
    shell_execute: anytype,
) !void {
    // COM init per auth/codex.zig's browser-open protocol: apartment-threaded
    // with OLE1/DDE disabled; S_FALSE (already initialized) counts as success.
    const coinit_flags = windows.coinit_apartment_threaded | windows.coinit_disable_ole1_dde;
    const hresult = co_initialize(null, coinit_flags);
    if (!hresultSucceeded(hresult)) return error.OpenFailed;
    defer co_uninitialize();

    const url_utf16 = try std.unicode.utf8ToUtf16LeAllocZ(gpa, url);
    defer gpa.free(url_utf16);

    const operation = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const result = shell_execute(null, operation, url_utf16.ptr, null, null, 1);
    if (result <= 32) return error.OpenFailed;
}

/// S_FALSE (component already initialized) is a success for CoInitializeEx.
fn hresultSucceeded(hresult: i32) bool {
    return hresult >= 0;
}

pub const Content = struct {
    state: *const State,
    palette: *const tui_style.Palette = &tui_style.default_palette,
    /// Hovered row index (issue #739), from the router's hover state.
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
        panel.fillBackground(&surface, p);
        if (width == 0 or height == 0) return surface;

        const items = self.state.items.items;
        const rows = MatchRows{ .items = items, .palette = p };
        // The last row is reserved for the detail footer.
        _ = try panel.drawFlatPickerList(MatchRows, &rows, &surface, ctx, .{
            .total_matches = @intCast(items.len),
            .selection = self.state.selection,
            .scroll_top = self.state.scroll.scroll_top,
            .hover_match = self.hover_row,
            .list_height = if (height > 1) height - 1 else height,
            .empty_message = "  No links in this message · Esc closes",
        }, p);

        if (height > 1) {
            if (self.state.selectedUrl()) |url| {
                if (text_fit.measure(url) > width -| 4) {
                    panel.drawDetailFooter(&surface, ctx, height - 1, url, p);
                } else {
                    panel.lineStyledAt(&surface, height - 1, "  Enter/y: copy · o: open · Esc: close", ctx, 1, p.muted) catch {};
                }
            }
        }
        return surface;
    }
};

/// Row renderer handed to `panel.drawFlatPickerList`: one `label  →  url`
/// row per link (URL alone when the label duplicates it).
const MatchRows = struct {
    items: []const LinkItem,
    palette: *const tui_style.Palette,

    pub fn drawRow(self: *const MatchRows, surface: *vxfw.Surface, ctx: vxfw.DrawContext, match_idx: u32, screen_row: u16, selected: bool, hovered: bool) !void {
        const item = self.items[match_idx];
        const p = self.palette;
        const row_text = if (std.mem.eql(u8, item.label, item.url))
            item.url
        else
            try std.fmt.allocPrint(ctx.arena, "{s}  →  {s}", .{ item.label, item.url });
        if (selected) {
            try panel.commandLine(surface, screen_row, row_text, ctx, true, p);
            return;
        }
        // Unselected rows go through lineStyledAt so hover (issue #739) can
        // underline the row without touching the selection fill.
        var base = p.thinking_body;
        if (hovered) base.ul_style = .single;
        try panel.lineStyledAt(surface, screen_row, row_text, ctx, panel.panel_margin_x, base);
    }
};

test "State.loadFromBody extracts markdown and bare URLs without duplicates" {
    const gpa = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(gpa);

    const body = "Read [docs](https://zay.org/docs) and https://example.com/a plus https://zay.org/docs";
    try state.loadFromBody(gpa, body);

    try std.testing.expectEqual(@as(usize, 2), state.items.items.len);
    try std.testing.expectEqualStrings("docs", state.items.items[0].label);
    try std.testing.expectEqualStrings("https://zay.org/docs", state.items.items[0].url);
    try std.testing.expectEqualStrings("https://example.com/a", state.items.items[1].url);
}

test "isAllowedOpenScheme allows http, https and mailto only" {
    try std.testing.expect(isAllowedOpenScheme("https://example.com"));
    try std.testing.expect(isAllowedOpenScheme("HTTP://example.com"));
    try std.testing.expect(isAllowedOpenScheme("mailto:a@b.c"));
    try std.testing.expect(isAllowedOpenScheme("https://example.com/?a=1&b=2"));
    // The leaf predicate matches on `<scheme>:` without requiring `//`; the
    // picker inherits that canonical policy (see isAllowedOpenScheme).
    try std.testing.expect(isAllowedOpenScheme("http:example.com"));
    try std.testing.expect(!isAllowedOpenScheme("javascript:alert(1)"));
    try std.testing.expect(!isAllowedOpenScheme("data:text/plain,hi"));
    try std.testing.expect(!isAllowedOpenScheme(""));
}

test "isAllowedOpenScheme rejects file URIs in every case spelling" {
    // A transcript is untrusted content: a file:// target reaches OS file
    // associations that can execute (Windows ShellExecuteW on .bat/.lnk/.exe
    // runs with no confirmation), so the picker must reject it outright (#814).
    for ([_][]const u8{
        "file:///etc/passwd",
        "FILE:///C:/Windows/System32/cmd.exe",
        "File://evil.bat",
        "file:///tmp/run.lnk",
        "file://host/share/tool.exe",
    }) |url| {
        try std.testing.expect(!isAllowedOpenScheme(url));
    }
}

test "isAllowedOpenScheme matches the OSC8 hyperlink predicate" {
    // The picker must enforce exactly the leaf allow-list that gates OSC 8
    // emission, so the two paths cannot drift again (#814).
    const cases = [_][]const u8{
        "https://example.com",
        "HTTP://example.com",
        "http:example.com",
        "mailto:a@b.c",
        "file:///etc/passwd",
        "FILE:///C:/evil.bat",
        "javascript:alert(1)",
        "data:text/plain,hi",
        "",
        "https://example.com/\x01",
    };
    for (cases) |url| {
        try std.testing.expectEqual(terminal_markdown.isAllowedHyperlinkUri(url), isAllowedOpenScheme(url));
    }
}

test "windows link opener passes cmd metacharacters as URL data" {
    // Only the Windows arm has the injection seam; on other platforms the
    // URL reaches execve as one argv element and there is nothing to assert.
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    test_windows.reset();
    try openUrlWindowsWith(gpa, "https://x.com/?a=1&b=2|whoami^dir", test_windows.coInitializeSuccess, test_windows.coUninitialize, test_windows.shellExecuteWithMetacharacters);
}
