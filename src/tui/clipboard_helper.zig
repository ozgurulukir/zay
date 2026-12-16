//! TUI Clipboard Integration Helper.
//!
//! Bridges TUI modes, inputs, and selection state with `clipboard.zig`.

const std = @import("std");
const tui = @import("../tui.zig");
const clipboard_mod = @import("../clipboard.zig");
const toast = @import("toast.zig");
const mode_lifecycle = @import("mode_lifecycle.zig");
const paste_stash_mod = @import("paste_stash.zig");
const tools_common = @import("../tools/common.zig");
const terminal_markdown = @import("terminal_markdown");

const App = tui.App;

/// Paste `text` into whichever text input currently has focus for `app.mode`.
/// The target comes from `mode_lifecycle.modeTextInputSlot`, so paste
/// routing follows the shared mode/sub-state classifier rather than a
/// private switch. This arm carries no extra policy: paste drops text in
/// every `.none` slot, including the provider list stage (typing filters
/// there, paste does not).
pub fn pasteToFocusedInput(app: *App, text: []const u8) !void {
    if (text.len == 0) return;
    // Both branches use the shared display normalizer: CRLF folds to LF, tabs
    // expand to column stops, and ANSI escapes / C0 / DEL bytes from the
    // clipboard never reach an input buffer (#857.3). Single-line targets then
    // trim edge newlines and fold interior ones to spaces so a multiline
    // clipboard can't submit or inject newlines into a filter/key/URL/rename
    // buffer, while intentional leading/trailing spaces survive.
    const normalized = try tools_common.normalizeDisplayText(app.gpa, text);
    defer app.gpa.free(normalized);
    var folded: ?[]u8 = null;
    defer if (folded) |buf| app.gpa.free(buf);
    const clean_text: []const u8 = if (app.mode == .normal) normalized else blk: {
        var first: usize = 0;
        while (first < normalized.len and normalized[first] == '\n') : (first += 1) {}
        var last: usize = normalized.len;
        while (last > first and normalized[last - 1] == '\n') : (last -= 1) {}
        const body = normalized[first..last];
        if (std.mem.indexOfScalar(u8, body, '\n') == null) break :blk body;
        const buf = try app.gpa.alloc(u8, body.len);
        folded = buf;
        @memcpy(buf, body);
        for (buf) |*byte| {
            if (byte.* == '\n') byte.* = ' ';
        }
        break :blk buf;
    };
    if (clean_text.len == 0) return;

    switch (mode_lifecycle.modeTextInputSlot(app)) {
        .prompt => {
            if (paste_stash_mod.shouldCollapse(clean_text)) {
                const current = try app.inputs.input.buf.dupe();
                defer app.gpa.free(current);
                const cursor = app.inputs.input.buf.cursor;
                const placeholder = try app.inputs.paste_stash.stashAt(app.gpa, clean_text, current, cursor);
                try app.inputs.input.insertSliceAtCursor(placeholder);
            } else {
                try app.inputs.input.insertSliceAtCursor(clean_text);
            }
        },
        .palette => try app.inputs.palette.insertSliceAtCursor(clean_text),
        .session_rename => try app.input_buffers.session_rename_text.appendSlice(app.gpa, clean_text),
        .session_project_root => try app.input_buffers.project_root_text.appendSlice(app.gpa, clean_text),
        .provider_key => {
            try app.provider_state.key_input.appendSlice(app.gpa, clean_text);
            // Paste bypasses ProviderPicker.handle, so mark the key dirty
            // here too — otherwise a pasted key over a pre-filled one stays
            // masked and the user can't verify the paste.
            app.provider_state.picker.key_dirty = true;
        },
        .settings_value => try app.input_buffers.settings_text.appendSlice(app.gpa, clean_text),
        .diff_comment => try app.inputs.comment.insertSliceAtCursor(clean_text),
        .mcp_url => try app.input_buffers.mcp_url.appendSlice(app.gpa, clean_text),
        .plugin_store_url => try app.input_buffers.plugin_store_url.appendSlice(app.gpa, clean_text),
        .none => {},
    }
}

/// Paste system clipboard content into the focused input field.
pub fn pasteFromSystemClipboard(app: *App) !bool {
    if (clipboard_mod.readFromClipboard(app.gpa, app.io)) |text| {
        defer app.gpa.free(text);
        try pasteToFocusedInput(app, text);
        return true;
    }
    return false;
}

fn formatTruncSuffix(res: clipboard_mod.CopyResult) []const u8 {
    return if (res.truncated) " (truncated at 10 MB limit)" else "";
}

/// Copy arbitrary `text` to the system clipboard and append an info notice.
pub fn copyTextWithNotice(app: *App, text: []const u8, notice: []const u8) !void {
    if (text.len == 0) return;
    const res = clipboard_mod.copyToClipboard(app.gpa, app.io, text);
    if (res.truncated) {
        const msg = try std.fmt.allocPrint(app.gpa, "{s} (copied {d} bytes, truncated at 10 MB limit)", .{ notice, res.copied_bytes });
        defer app.gpa.free(msg);
        _ = try app.thread.transcript.append(app.gpa, .info, "clipboard", msg);
    } else {
        _ = try app.thread.transcript.append(app.gpa, .info, "clipboard", notice);
    }
}

/// The transcript bytes both copy commands operate on: the selected message
/// (falling back to the last agent response), narrowed to a within-body
/// selection when one is active (issues #487, #514). Both `y` and `Y` copy the
/// original source bytes — for agent messages that is Markdown — so the two
/// commands no longer report contradictory formats for identical output.
fn selectedTranscriptSource(app: *App) ?struct { kind: []const u8, body: []const u8 } {
    const selected_idx = app.thread.transcript.selected orelse blk: {
        if (app.thread.transcript.messages.items.len == 0) return null;
        var i = app.thread.transcript.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = &app.thread.transcript.messages.items[i];
            if (msg.* == .agent) break :blk @as(u32, @intCast(i));
        }
        break :blk @as(u32, @intCast(app.thread.transcript.messages.items.len - 1));
    };
    if (selected_idx >= app.thread.transcript.messages.items.len) return null;
    const mirror = app.thread.transcript.messages.items[selected_idx].mirror();
    if (mirror.body.len == 0) return null;

    var body = mirror.body;
    if (app.thread.transcript.body_selection) |selection| {
        if (selection.message_index == app.thread.transcript.absoluteIndex(selected_idx)) {
            const range = selection.range();
            if (range[1] > range[0] and range[1] <= body.len) body = body[range[0]..range[1]];
        }
    }
    return .{ .kind = @tagName(mirror.kind), .body = body };
}

fn copyTranscriptSource(app: *App, as_markdown: bool) !bool {
    const source = selectedTranscriptSource(app) orelse return false;
    const res = clipboard_mod.copyToClipboard(app.gpa, app.io, source.body);
    var notice_buf: [256]u8 = undefined;
    const suffix = formatTruncSuffix(res);
    const notice_text = if (as_markdown)
        std.fmt.bufPrint(&notice_buf, "Copied {s} message as Markdown ({d} bytes{s}).", .{ source.kind, res.copied_bytes, suffix }) catch "Copied message as Markdown"
    else
        std.fmt.bufPrint(&notice_buf, "Copied {s} message source ({d} bytes{s}).", .{ source.kind, res.copied_bytes, suffix }) catch "Copied message source";
    _ = try app.thread.transcript.append(app.gpa, .notice, "clipboard", notice_text);
    return true;
}

/// Copy the selected transcript block (or last agent response) to clipboard.
pub fn copySelectedTranscriptBlock(app: *App) !bool {
    return copyTranscriptSource(app, false);
}

/// Copy the selected transcript message's original Markdown source bytes.
pub fn copySelectedTranscriptBlockAsMarkdown(app: *App) !bool {
    return copyTranscriptSource(app, true);
}

/// Copy the first `path[:line[:col]]` token in the active selection (when
/// present) or in the selected message body (issue #514).
pub fn copyFirstPathToken(app: *App) !bool {
    const token_scan = @import("token_scan.zig");
    const selected_idx = app.thread.transcript.selected orelse return false;
    if (selected_idx >= app.thread.transcript.messages.items.len) return false;
    const body = app.thread.transcript.messages.items[selected_idx].mirror().body;
    if (body.len == 0) return false;

    var scan_slice: []const u8 = body;
    if (app.thread.transcript.body_selection) |selection| {
        if (selection.message_index == app.thread.transcript.absoluteIndex(selected_idx)) {
            const range = selection.range();
            if (range[1] > range[0] and range[1] <= body.len) {
                const sel_tokens = try token_scan.scanPathLineTokens(app.gpa, body[range[0]..range[1]], 1);
                if (sel_tokens.len > 0) {
                    defer app.gpa.free(sel_tokens);
                    const tok = body[range[0] + sel_tokens[0].start .. range[0] + sel_tokens[0].end];
                    _ = clipboard_mod.copyToClipboard(app.gpa, app.io, tok);
                    var notice_buf: [256]u8 = undefined;
                    const notice_text = std.fmt.bufPrint(&notice_buf, "Copied path token: {s}", .{tok}) catch "Copied path token";
                    _ = try app.thread.transcript.append(app.gpa, .notice, "clipboard", notice_text);
                    return true;
                }
                app.gpa.free(sel_tokens);
                scan_slice = body;
            }
        }
    }

    const tokens = try token_scan.scanPathLineTokens(app.gpa, scan_slice, 1);
    defer app.gpa.free(tokens);
    if (tokens.len == 0) {
        _ = try app.thread.transcript.append(app.gpa, .notice, "clipboard", "No path:line token found in selected message.");
        return true;
    }
    const tok = scan_slice[tokens[0].start..tokens[0].end];
    _ = clipboard_mod.copyToClipboard(app.gpa, app.io, tok);
    var notice_buf: [256]u8 = undefined;
    const notice_text = std.fmt.bufPrint(&notice_buf, "Copied path token: {s}", .{tok}) catch "Copied path token";
    _ = try app.thread.transcript.append(app.gpa, .notice, "clipboard", notice_text);
    return true;
}

/// Extract the fenced code block at 0-based `block_index` (issue #737). The
/// fence rules live in `terminal_markdown.nthCodeBlock`, the same state machine
/// the renderer uses to paint copy chips — so `~~~`, long backtick fences and
/// unclosed blocks index identically for hover and copy (#859.1).
pub fn extractNthCodeBlock(text: []const u8, block_index: u32) ?[]const u8 {
    return terminal_markdown.nthCodeBlock(text, block_index);
}

/// Copy the hovered code block (issue #737) with a toast confirmation.
pub fn copyCodeBlockFromMessage(app: *App, message_index: u64, block_index: u32) !bool {
    const slice = app.thread.transcript.sliceIndex(message_index) orelse return false;
    const msg = &app.thread.transcript.messages.items[slice];
    const text = switch (msg.*) {
        .agent => |m| m.body,
        else => return false,
    };
    const code = extractNthCodeBlock(text, block_index) orelse return false;
    if (code.len == 0) return false;
    const res = clipboard_mod.copyToClipboard(app.gpa, app.io, code);
    var toast_buf: [96]u8 = undefined;
    const toast_text = std.fmt.bufPrint(&toast_buf, "Code block copied ({d} bytes{s})", .{ res.copied_bytes, formatTruncSuffix(res) }) catch "Code block copied";
    toast.global.push(.success, toast_text);
    return true;
}

pub fn extractFirstCodeBlock(text: []const u8) ?[]const u8 {
    return extractNthCodeBlock(text, 0);
}

/// Copy the first code block of the selected transcript message (falling back
/// to the full transcript block if no code fence is present).
pub fn copySelectedCodeBlock(app: *App) !bool {
    const selected_idx = app.thread.transcript.selected orelse blk: {
        if (app.thread.transcript.messages.items.len == 0) return false;
        var i = app.thread.transcript.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = &app.thread.transcript.messages.items[i];
            if (msg.* == .agent) break :blk @as(u32, @intCast(i));
        }
        break :blk @as(u32, @intCast(app.thread.transcript.messages.items.len - 1));
    };

    if (selected_idx >= app.thread.transcript.messages.items.len) return false;
    const msg = &app.thread.transcript.messages.items[selected_idx];
    const mirror = msg.mirror();
    const text = mirror.body;
    if (text.len == 0) return false;

    if (extractFirstCodeBlock(text)) |code| {
        if (code.len > 0) {
            const res = clipboard_mod.copyToClipboard(app.gpa, app.io, code);
            var notice_buf: [256]u8 = undefined;
            const notice_text = try std.fmt.bufPrint(&notice_buf, "Copied code block to clipboard ({d} bytes{s}).", .{ res.copied_bytes, formatTruncSuffix(res) });
            _ = try app.thread.transcript.append(app.gpa, .notice, "clipboard", notice_text);
            return true;
        }
    }

    return copySelectedTranscriptBlock(app);
}

const agent_mod = @import("../agent.zig");

test "pasteToFocusedInput inserts text into main prompt in normal mode" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .normal;
    try pasteToFocusedInput(&app, "pasted prompt text");

    const val = try app.peekInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("pasted prompt text", val);
}

test "pasteToFocusedInput keeps newlines in the multiline prompt" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .normal;
    try pasteToFocusedInput(&app, "line1\nline2\nline3");

    const val = try app.peekInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("line1\nline2\nline3", val);
}

test "pasteToFocusedInput folds CRLF to LF in the prompt" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .normal;
    try pasteToFocusedInput(&app, "line1\r\nline2");

    const val = try app.peekInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("line1\nline2", val);
}

test "pasteToFocusedInput trims newlines for single-line palette targets" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    try pasteToFocusedInput(&app, "filter\r\n");

    const val = try app.peekPaletteInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("filter", val);
}

test "pasteToFocusedInput preserves edge spaces on single-line targets" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    try pasteToFocusedInput(&app, "  key\r\nvalue  ");

    const val = try app.peekPaletteInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("  key value  ", val);
}

test "pasteToFocusedInput inserts text into provider key input in provider form" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .provider_picker;
    app.provider_state.picker.stage = .form;

    try pasteToFocusedInput(&app, "sk-proj-12345");
    try std.testing.expectEqualStrings("sk-proj-12345", app.provider_state.key_input.items);
    // Paste bypasses ProviderPicker.handle, so it must mark the key dirty to
    // reveal the pasted value for verification.
    try std.testing.expect(app.provider_state.picker.key_dirty);
}

test "extractFirstCodeBlock extracts fenced content" {
    const markdown =
        \\Here is some code:
        \\```zig
        \\const x = 10;
        \\```
        \\and trailing text.
    ;
    const extracted = extractFirstCodeBlock(markdown);
    try std.testing.expect(extracted != null);
    try std.testing.expectEqualStrings("const x = 10;\n", extracted.?);

    const none = "No code blocks here";
    try std.testing.expect(extractFirstCodeBlock(none) == null);
}

test "extractNthCodeBlock indexes fenced blocks" {
    const body = "intro\n```zig\nfirst\n```\nmid\n```\nsecond\nmore\n```\ntail";
    try std.testing.expectEqualStrings("first\n", extractNthCodeBlock(body, 0).?);
    try std.testing.expectEqualStrings("second\nmore\n", extractNthCodeBlock(body, 1).?);
    try std.testing.expect(extractNthCodeBlock(body, 2) == null);

    // An unclosed trailing block is still extractable at its index.
    const unclosed = "a\n```\nopen\nno close";
    try std.testing.expectEqualStrings("open\nno close", extractNthCodeBlock(unclosed, 0).?);
    try std.testing.expectEqualStrings(extractNthCodeBlock(unclosed, 0).?, extractFirstCodeBlock(unclosed).?);
}

test "code block extraction follows the renderer's CommonMark fences (#859.1)" {
    // A ~~~ block gets a copy chip too; it must be index 0, not skipped.
    const tilde = "intro\n~~~\ntilde code\n~~~\ntext\n```zig\nbacktick code\n```\n";
    try std.testing.expectEqualStrings("tilde code\n", extractNthCodeBlock(tilde, 0).?);
    try std.testing.expectEqualStrings("backtick code\n", extractNthCodeBlock(tilde, 1).?);

    // A 4-backtick fence closes only on another 4-backtick run; the inner
    // 3-backtick example stays part of block 0.
    const long_fence = "````markdown\nexample:\n```zig\ninner\n```\n````\nafter\n```\nlast\n```\n";
    try std.testing.expectEqualStrings("example:\n```zig\ninner\n```\n", extractNthCodeBlock(long_fence, 0).?);
    try std.testing.expectEqualStrings("last\n", extractNthCodeBlock(long_fence, 1).?);
}

test "pasteToFocusedInput strips ANSI and control bytes in single-line targets (#857.3)" {
    const gpa = std.testing.allocator;
    var agent = agent_mod.Agent.init(gpa, std.testing.io, ".", .none);
    defer agent.deinit();
    var app = try App.init(std.testing.io, gpa, &agent);
    defer app.deinit();

    app.mode = .model_picker;
    try pasteToFocusedInput(&app, "\x1b[31mfilter\x1b[0m\t\x01end\x7f");

    const val = try app.peekPaletteInput();
    defer gpa.free(val);
    try std.testing.expectEqualStrings("filter  ?end?", val);
}
