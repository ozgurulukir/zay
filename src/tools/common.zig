const std = @import("std");

const context_mod = @import("context.zig");
const assert = std.debug.assert;

pub const ToolContext = context_mod.ToolContext;

pub const DisplayKind = enum(u8) { text, diff };

/// Optional display body a tool can attach to its `Output`. The
/// variant tells the renderer how to draw the body (plain text vs
/// per-line diff). `none` means the renderer falls back to stdout.
/// Variants make illegal combinations unrepresentable: a `.diff` body
/// must be non-empty, and a `none` body has no kind.
pub const Display = union(enum) {
    none,
    text: []u8,
    diff: []u8,
};

pub const Output = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,
    display: Display = .none,
    observation: ?Observation = null,
    /// End the current model turn after this result is persisted. Used by
    /// detached operations whose completion will arrive asynchronously.
    end_turn: bool = false,

    pub fn deinit(self: *Output, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        switch (self.display) {
            inline .text, .diff => |body| gpa.free(body),
            .none => {},
        }
        if (self.observation) |*observation| observation.deinit(gpa);
        self.* = undefined;
    }
};

pub const Observation = union(enum) {
    complete: []u8,
    truncated_tail: TruncatedTail,

    pub const TruncatedTail = struct {
        text: []u8,
        total_lines: u32,
        shown_lines: u32,
        total_bytes: u64,
        shown_bytes: u32,
        full_output_path: []u8,
    };

    pub fn deinit(self: *Observation, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .complete => |text| gpa.free(text),
            .truncated_tail => |tail| {
                gpa.free(tail.text);
                gpa.free(tail.full_output_path);
            },
        }
        self.* = undefined;
    }

    pub fn render(self: Observation, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return switch (self) {
            .complete => |text| gpa.dupe(u8, text),
            .truncated_tail => |tail| std.fmt.allocPrint(
                gpa,
                "{s}\n\n[Showing last {d} of {d} lines ({d} of {d} bytes). Full output: {s}]",
                .{ tail.text, tail.shown_lines, tail.total_lines, tail.shown_bytes, tail.total_bytes, tail.full_output_path },
            ),
        };
    }
};

pub const Error = error{
    OutOfMemory,
    /// A contained (lane-worker) shell run was asked to execute without the
    /// classification gate's mint — the approval gate was bypassed (#295).
    UnclassifiedContainedRun,
    /// The skill tool's command mode was asked to execute without the
    /// classification gate's mint — same bypass shape, registry path (#295).
    UnclassifiedSkillCommandRun,
} || std.Io.Cancelable || std.Io.UnexpectedError;

/// Shared tool-result truncation: a byte-bounded head+tail sandwich. Keeps
/// the start of the output and its conclusion while reserving space for the
/// elision marker. Small caps use a compact marker so recovery handles in the
/// tail still fit. Caller owns the result; always allocates a fresh buffer.
pub fn pruneToolText(gpa: std.mem.Allocator, text: []const u8, cap_bytes: u32) ![]u8 {
    if (text.len <= cap_bytes) return gpa.dupe(u8, text);
    var selected_bytes: usize = cap_bytes;
    var attempts: u8 = 0;
    while (selected_bytes > 0 and attempts < 64) : (attempts += 1) {
        const head_budget = selected_bytes / 2;
        const tail_budget = selected_bytes - head_budget;
        const head_end = utf8BoundaryBefore(text, head_budget);
        const tail_start = utf8BoundaryAfter(text, text.len - tail_budget);
        if (head_end > tail_start) break;

        const candidate = if (cap_bytes < 112)
            try elideMiddleCompact(gpa, text[0..head_end], text[tail_start..])
        else
            try elideMiddle(gpa, text[0..head_end], text[tail_start..], text.len);
        if (candidate.len <= cap_bytes) return candidate;

        const excess = candidate.len - cap_bytes;
        gpa.free(candidate);
        if (excess >= selected_bytes) break;
        selected_bytes -= excess;
    }

    // Very small caps cannot fit a descriptive marker. Keep a valid UTF-8
    // suffix so tiny limits still obey their byte budget and preserve the
    // conclusion of the result.
    const suffix_start = utf8BoundaryAfter(text, text.len - @min(text.len, cap_bytes));
    return gpa.dupe(u8, text[suffix_start..]);
}

fn elideMiddleCompact(gpa: std.mem.Allocator, head: []const u8, tail: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}\n[...]\n{s}", .{ head, tail });
}

fn utf8BoundaryBefore(text: []const u8, index: usize) usize {
    var boundary = @min(index, text.len);
    while (boundary > 0 and boundary < text.len and text[boundary] & 0xc0 == 0x80) boundary -= 1;
    return boundary;
}

fn utf8BoundaryAfter(text: []const u8, index: usize) usize {
    var boundary = @min(index, text.len);
    while (boundary < text.len and text[boundary] & 0xc0 == 0x80) boundary += 1;
    return boundary;
}

/// Join a head and tail slice with an elision marker reporting the skipped
/// middle. The single source of truth for the elision format, shared by
/// in-memory tool-result truncation (`pruneToolText`) and file mention
/// ingestion (`at_mention`), so both keep the load-bearing conclusion (tail)
/// alongside the start (head). Caller owns the result.
pub fn elideMiddle(gpa: std.mem.Allocator, head: []const u8, tail: []const u8, total_size: usize) ![]u8 {
    const elided = total_size - head.len - tail.len;
    return std.fmt.allocPrint(
        gpa,
        "{s}\n\n[... {d} of {d} bytes elided to save context ...]\n\n{s}",
        .{ head, elided, total_size, tail },
    );
}

/// Strip ANSI/VT escape sequences from captured tool output (SSOT for the
/// bash and pwsh shells). PowerShell and git-bash both colorize their error
/// and table formatting with CSI sequences (`\x1b[31;1m` etc.); the model
/// reads those as noise, so every observation is cleaned before it is shaped.
/// Only CSI sequences (ESC `[` … final byte) are handled, which covers every
/// code seen in practice. A lone ESC is dropped; an unterminated CSI (no final
/// byte before the end) drops the rest of the input rather than panic. The
/// caller owns the result; always returns a fresh buffer (never an input slice),
/// mirroring the `pruneToolText` contract.
pub fn stripAnsi(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            if (i + 1 < text.len and text[i + 1] == '[') {
                // CSI: consume params (0x30..0x3f) + intermediates (0x20..0x2f)
                // until a final byte (0x40..0x7e). Unterminated → drop the rest.
                var j = i + 2;
                while (j < text.len and !(text[j] >= 0x40 and text[j] <= 0x7e)) j += 1;
                i = if (j < text.len) j + 1 else text.len;
            } else {
                i += 1; // lone ESC: drop.
            }
            continue;
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// ASCII case-insensitive substring search — the shared primitive behind the
/// shell classifiers (`bash_safety`, `bash_exec`) and the TUI picker filters
/// (`panel.containsIgnoreCase` and its re-exports), which previously kept
/// three copies that could drift (#557). Folds ASCII-only: command text and
/// picker labels never need Unicode folding. An empty needle matches
/// everywhere, matching `std.ascii.findIgnoreCase`'s semantics.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

test "containsIgnoreCase folds ASCII case, matches empty needles, rejects longer ones" {
    try std.testing.expect(containsIgnoreCase("Remove-Item", ""));
    try std.testing.expect(containsIgnoreCase("", ""));
    try std.testing.expect(containsIgnoreCase("rm -RF /", "-rf"));
    try std.testing.expect(containsIgnoreCase("C:\\Windows\\System32", "system32"));
    try std.testing.expect(!containsIgnoreCase("", "rm"));
    try std.testing.expect(!containsIgnoreCase("rm", "-rf"));
}

/// Normalize untrusted text for terminal display (SSOT for transcript
/// ingestion and input paste). Unlike `stripAnsi` — which cleans MODEL
/// observations and handles CSI only — this is the DISPLAY contract:
/// - ESC[...final (CSI) and ESC]...(BEL or ESC\\ terminated) sequences are
///   removed, so colorized tool output renders clean;
/// - a lone ESC is dropped; an unterminated sequence drops the rest of the
///   input rather than panic;
/// - tabs expand to the next 4-column stop (per line), so tab-indented tool
///   output and TSV columns align without the draw path doing width math;
/// - CRLF folds to LF and lone CR is dropped;
/// - other C0 controls and DEL become a visible `?` placeholder. Bytes in the
///   C1 range are left untouched — in valid UTF-8 they are continuation
///   bytes, and rewriting them would corrupt multibyte characters.
/// Always returns a fresh buffer (never an input slice), like `stripAnsi`.
pub fn normalizeDisplayText(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const tab_width: usize = 4;
    var column: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte == 0x1b) {
            if (i + 1 < text.len and text[i + 1] == '[') {
                // CSI: params (0x30..0x3f) + intermediates (0x20..0x2f) until a
                // final byte (0x40..0x7e). Unterminated -> drop the rest.
                var j = i + 2;
                while (j < text.len and !(text[j] >= 0x40 and text[j] <= 0x7e)) j += 1;
                i = if (j < text.len) j + 1 else text.len;
            } else if (i + 1 < text.len and text[i + 1] == ']') {
                // OSC: BEL or ESC-backslash terminated.
                var j = i + 2;
                while (j < text.len) {
                    if (text[j] == 0x07) break;
                    if (text[j] == 0x1b and j + 1 < text.len and text[j + 1] == '\\') break;
                    j += 1;
                }
                i = if (j < text.len) j + (if (text[j] == 0x07) @as(usize, 1) else 2) else text.len;
            } else {
                i += 1; // lone ESC: drop.
            }
            column += 0;
            continue;
        }
        if (byte == '\t') {
            const spaces = tab_width - (column % tab_width);
            try out.appendNTimes(gpa, ' ', spaces);
            column += spaces;
            i += 1;
            continue;
        }
        if (byte == '\n') {
            try out.append(gpa, '\n');
            column = 0;
            i += 1;
            continue;
        }
        if (byte == '\r') {
            // A lone CR is dropped; for CRLF the CR is skipped and the next
            // iteration emits the LF itself.
            if (i + 1 < text.len and text[i + 1] == '\n') {
                i += 1;
                continue;
            }
            i += 1;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) {
            try out.append(gpa, '?');
            column += 1;
            i += 1;
            continue;
        }
        try out.append(gpa, byte);
        column += 1;
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

test "normalizeDisplayText expands tabs to 4-column stops" {
    const gpa = std.testing.allocator;
    const stops = try normalizeDisplayText(gpa, "a\tb\tc");
    defer gpa.free(stops);
    try std.testing.expectEqualStrings("a   b   c", stops);

    const partial = try normalizeDisplayText(gpa, "abc\t");
    defer gpa.free(partial);
    try std.testing.expectEqualStrings("abc ", partial);
}

test "normalizeDisplayText strips CSI and OSC sequences and lone ESC" {
    const gpa = std.testing.allocator;
    const colored = try normalizeDisplayText(gpa, "\x1b[31mred\x1b[0m plain\x1b]0;title\x07 tail");
    defer gpa.free(colored);
    try std.testing.expectEqualStrings("red plain tail", colored);

    const osc_link = try normalizeDisplayText(gpa, "\x1b]8;;https://x\x1b\\link\x1b[");
    defer gpa.free(osc_link);
    try std.testing.expectEqualStrings("link", osc_link);

    const lone = try normalizeDisplayText(gpa, "a\x1bb");
    defer gpa.free(lone);
    try std.testing.expectEqualStrings("ab", lone);
}

test "normalizeDisplayText folds CRLF and replaces controls" {
    const gpa = std.testing.allocator;
    const controls = try normalizeDisplayText(gpa, "a\r\nb\rc\x00d\x7f");
    defer gpa.free(controls);
    try std.testing.expectEqualStrings("a\nbc?d?", controls);

    // UTF-8 continuation bytes in the C1 range are never rewritten. The tab
    // expands by byte-column (col 6 -> next 4-stop adds two spaces).
    const utf8 = try normalizeDisplayText(gpa, "h\xc3\xa9llo\t-");
    defer gpa.free(utf8);
    try std.testing.expectEqualStrings("h\xc3\xa9llo  -", utf8);
}

test "pruneToolText returns a fresh dupe when text fits the cap" {
    const gpa = std.testing.allocator;
    const text = "hello world";
    const pruned = try pruneToolText(gpa, text, 100);
    defer gpa.free(pruned);
    try std.testing.expectEqualStrings(text, pruned);
    // Must be a fresh allocation, not the input slice.
    try std.testing.expect(pruned.ptr != text.ptr);
}

test "pruneToolText sandwiches head and tail when text exceeds cap" {
    const gpa = std.testing.allocator;
    const text = "HEAD_BODY" ++ ("x" ** 200) ++ "TAIL_BODY";
    const pruned = try pruneToolText(gpa, text, 120);
    defer gpa.free(pruned);
    try std.testing.expect(pruned.len <= 120);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "HEAD_BODY") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "TAIL_BODY") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "elided to save context") != null);
}

test "pruneToolText handles empty text" {
    const gpa = std.testing.allocator;
    const pruned = try pruneToolText(gpa, "", 10);
    defer gpa.free(pruned);
    try std.testing.expectEqualStrings("", pruned);
}

test "pruneToolText with cap of 1 keeps only the last byte and respects the cap" {
    const gpa = std.testing.allocator;
    const pruned = try pruneToolText(gpa, "XYZ", 1);
    defer gpa.free(pruned);
    try std.testing.expectEqualStrings("Z", pruned);
    try std.testing.expectEqual(@as(usize, 1), pruned.len);
}

test "pruneToolText uses a compact marker to retain a short recovery footer" {
    const gpa = std.testing.allocator;
    const spill_path = "/tmp/zay-bash-0123456789abcdef.log";
    const source = try std.fmt.allocPrint(gpa, "{s}\nFull output: {s}]", .{ "a" ** 400, spill_path });
    defer gpa.free(source);

    const pruned = try pruneToolText(gpa, source, 100);
    defer gpa.free(pruned);
    try std.testing.expect(pruned.len <= 100);
    try std.testing.expect(std.mem.indexOf(u8, pruned, spill_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "[...]") != null);
}

test "pruneToolText respects byte caps without splitting UTF-8" {
    const gpa = std.testing.allocator;
    const text = "head" ++ ("界" ** 80) ++ "尾tail";
    const pruned = try pruneToolText(gpa, text, 128);
    defer gpa.free(pruned);
    try std.testing.expect(pruned.len <= 128);
    try std.testing.expect(std.unicode.utf8ValidateSlice(pruned));
    try std.testing.expect(std.mem.endsWith(u8, pruned, "尾tail"));
}

test "elideMiddle reports the elided byte count" {
    const gpa = std.testing.allocator;
    const joined = try elideMiddle(gpa, "AAAA", "ZZZZ", 100);
    defer gpa.free(joined);
    // 100 - 4 - 4 = 92 bytes elided.
    try std.testing.expect(std.mem.indexOf(u8, joined, "92 of 100 bytes elided") != null);
    try std.testing.expect(std.mem.startsWith(u8, joined, "AAAA"));
    try std.testing.expect(std.mem.endsWith(u8, joined, "ZZZZ"));
}

test "stripAnsi removes the exact bug-report blob" {
    const gpa = std.testing.allocator;
    // `\x1b[31;1mGet-ChildItem: \x1b[0m` followed by `\x1b[36;1mLine |\x1b[0m`.
    const input = "\x1b[31;1mGet-ChildItem: \x1b[0m" ++ "\x1b[36;1mLine |\x1b[0m";
    const stripped = try stripAnsi(gpa, input);
    defer gpa.free(stripped);
    try std.testing.expectEqualStrings("Get-ChildItem: " ++ "Line |", stripped);
}

test "stripAnsi passes through plain text unchanged as a fresh alloc" {
    const gpa = std.testing.allocator;
    const text = "plain output\nsecond line\n";
    const pruned = try stripAnsi(gpa, text);
    defer gpa.free(pruned);
    // No `\x1b`, so the text is byte-identical; must be a fresh allocation,
    // not the input slice (mirrors the `pruneToolText` contract).
    try std.testing.expectEqualStrings(text, pruned);
    try std.testing.expect(pruned.ptr != text.ptr);
}

test "stripAnsi handles multi-param CSI and resets" {
    const gpa = std.testing.allocator;
    // `\x1b[31;1m` (multi-param SGR), `\x1b[0m` (reset), `\x1b[36;1m`.
    const input = "\x1b[31;1mred\x1b[0m and \x1b[36;1mcyan\x1b[0m";
    const stripped = try stripAnsi(gpa, input);
    defer gpa.free(stripped);
    try std.testing.expectEqualStrings("red and cyan", stripped);
}

test "stripAnsi tolerates an unterminated CSI without panic" {
    const gpa = std.testing.allocator;
    // Trailing `\x1b[31` has no final byte → drop the rest, no OOB/index panic.
    const input = "ok\x1b[31";
    const stripped = try stripAnsi(gpa, input);
    defer gpa.free(stripped);
    try std.testing.expectEqualStrings("ok", stripped);
}

test "stripAnsi empty input returns empty output without a slice panic" {
    const gpa = std.testing.allocator;
    const stripped = try stripAnsi(gpa, "");
    defer gpa.free(stripped);
    try std.testing.expectEqualStrings("", stripped);
}

/// Minimum run of identical consecutive lines that earns a collapse marker.
/// A single duplicate pair stays verbatim: one repeat is cheap, and spelling
/// it out keeps short outputs exactly as the command printed them.
pub const collapse_min_run: usize = 3;

/// Collapse runs of identical consecutive lines into the first line plus a
/// `[... repeated Nx ...]` marker reporting how many lines the run dropped.
/// Watch-style tools (`gh pr checks --watch`) re-render near-identical
/// blocks for minutes; without this pass the completion tail spends its
/// whole byte budget on one logical observation (#835). Only CONSECUTIVE
/// duplicates collapse — a line that recurs after different lines is new
/// information (a repeated header around fresh rows) and stays verbatim.
/// Lines are compared without their `\n` terminator, so a CRLF line and its
/// LF twin still match; the kept first line still carries its original
/// terminator. A trailing partial line (no `\n`) participates like any
/// other line. The caller owns the result; always a fresh buffer.
pub fn collapseRepeatedLines(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var line_start: usize = 0;
    while (line_start < text.len) {
        const newline_at = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line_end = newline_at; // excludes the '\n'; may end in '\r' (CRLF)
        const next_start = if (newline_at < text.len) newline_at + 1 else text.len;
        const line = trimTrailingCr(text[line_start..line_end]);

        // Count the run of lines identical to this one. Blank lines are
        // exempt: a run of empty separators is structure, not a reprint,
        // and collapsing it would merge visually distinct blocks.
        var run_lines: usize = 1;
        var scan_start = next_start;
        if (line.len > 0) {
            while (scan_start < text.len) {
                const scan_newline = std.mem.indexOfScalarPos(u8, text, scan_start, '\n') orelse text.len;
                const scan_line = trimTrailingCr(text[scan_start..scan_newline]);
                if (!std.mem.eql(u8, scan_line, line)) break;
                run_lines += 1;
                scan_start = if (scan_newline < text.len) scan_newline + 1 else text.len;
            }
        }

        try out.appendSlice(gpa, text[line_start..next_start]);
        if (run_lines >= collapse_min_run) {
            const marker = try std.fmt.allocPrint(gpa, "[... repeated {d}x ...]\n", .{run_lines - 1});
            defer gpa.free(marker);
            try out.appendSlice(gpa, marker);
            line_start = scan_start;
        } else {
            line_start = next_start;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn trimTrailingCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

test "collapseRepeatedLines collapses a run of identical lines with a marker" {
    const gpa = std.testing.allocator;
    const collapsed = try collapseRepeatedLines(gpa, "tick\ntick\ntick\ntick\ndone\n");
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings("tick\n[... repeated 3x ...]\ndone\n", collapsed);
}

test "collapseRepeatedLines keeps a single duplicate pair verbatim" {
    const gpa = std.testing.allocator;
    const collapsed = try collapseRepeatedLines(gpa, "tick\ntick\ndone\n");
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings("tick\ntick\ndone\n", collapsed);
    try std.testing.expect(collapsed.ptr != "tick\ntick\ndone\n".ptr);
}

test "collapseRepeatedLines preserves interspersed unique lines and non-consecutive repeats" {
    const gpa = std.testing.allocator;
    const input = "head\na\nb\na\nb\na\ntail\n";
    const collapsed = try collapseRepeatedLines(gpa, input);
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings(input, collapsed);
}

test "collapseRepeatedLines collapses each distinct run separately" {
    const gpa = std.testing.allocator;
    const collapsed = try collapseRepeatedLines(gpa, "a\na\na\nb\nb\nb\nb\nc\n");
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings("a\n[... repeated 2x ...]\nb\n[... repeated 3x ...]\nc\n", collapsed);
}

test "collapseRepeatedLines handles empty and whitespace-only-line input" {
    const gpa = std.testing.allocator;
    const empty = try collapseRepeatedLines(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("", empty);

    // Blank separator lines are structure, not reprints: never collapsed.
    const blanks = try collapseRepeatedLines(gpa, "\n\n\n\nx\n");
    defer gpa.free(blanks);
    try std.testing.expectEqualStrings("\n\n\n\nx\n", blanks);

    const spaces = try collapseRepeatedLines(gpa, " \n \n \n");
    defer gpa.free(spaces);
    try std.testing.expectEqualStrings(" \n[... repeated 2x ...]\n", spaces);
}

test "collapseRepeatedLines is UTF-8 safe and handles a trailing partial line" {
    const gpa = std.testing.allocator;
    const collapsed = try collapseRepeatedLines(gpa, "caf\xc3\xa9\ncaf\xc3\xa9\ncaf\xc3\xa9\nfin");
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings("caf\xc3\xa9\n[... repeated 2x ...]\nfin", collapsed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(collapsed));
}

test "collapseRepeatedLines matches CRLF lines against LF twins" {
    const gpa = std.testing.allocator;
    const collapsed = try collapseRepeatedLines(gpa, "row\r\nrow\nrow\r\nend\n");
    defer gpa.free(collapsed);
    try std.testing.expectEqualStrings("row\r\n[... repeated 2x ...]\nend\n", collapsed);
}

pub const ToolDisplay = struct {
    /// Human-facing summary shown while the tool is collapsed.
    label: []u8,
    /// Machine-facing detail shown in place of `label` when expanded.
    expanded_label: ?[]u8 = null,

    pub fn deinit(self: *ToolDisplay, gpa: std.mem.Allocator) void {
        gpa.free(self.label);
        if (self.expanded_label) |label| gpa.free(label);
        self.* = undefined;
    }
};

/// Per-call environment passed to every `Tool.run` / `Tool.display` callback.
/// `ctx` is the executor-owned runtime context (background manager, lane
/// bridge, skills, plugin manager — see `tools/context.zig`); `userdata` the
/// per-tool state (plugin tools carry a `*PluginToolKey`; builtins leave it
/// `undefined`). Together they replace the former per-tool thread-local slots.
pub const Env = struct {
    ctx: *const ToolContext,
    userdata: *anyopaque = undefined,
};

/// A typed record describing one tool. The Tool registry in `tools.zig`
/// is a slice of these; it is the single source of truth for what tools
/// exist. Display policy (Expand-by-default, render mode) is NOT carried
/// here — that lives TUI-side.
///
/// `env` is passed as the last argument to every callback so the same shared
/// `*const fn` signature can reach both the runtime context and per-tool
/// state without ambient globals.
pub const Tool = struct {
    name: []const u8,
    /// Human-readable tool description.
    description: []const u8,
    schema: Schema,
    run: *const fn (
        gpa: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        args: []const u8,
        env: Env,
    ) Error!Output,
    /// Produce the human display metadata shown in the TUI's tool row.
    /// `label` is the collapsed summary; `expanded_label`, when present,
    /// replaces it while the row is expanded.
    display: *const fn (
        gpa: std.mem.Allocator,
        args: []const u8,
        env: Env,
    ) std.mem.Allocator.Error!ToolDisplay,
    /// The tool's original source schema as raw JSON, when the tool came from
    /// a source that publishes one (MCP servers). Borrowed — owned by the
    /// per-tool state (`McpToolKey`) for registry records, and it shares that
    /// record's lifetime. Null for builtins and plugin tools, whose
    /// `schema` IS the source of truth. Provider serialization may pass this
    /// through verbatim on dialects that accept arbitrary JSON Schema
    /// (see `ai.tool_schema`); it is never rewritten.
    raw_input_schema: ?[]const u8 = null,
    /// Optional per-tool state routed through `Env.userdata`. Plugin tools
    /// use this to carry their `(plugin_name, tool_name)` key; builtin tools
    /// leave it `undefined`. Borrowed; freed via `userdata_free` on registry
    /// teardown.
    userdata: *anyopaque = undefined,
    /// Frees the heap allocation behind `userdata`. Null when the tool
    /// has no per-tool state (e.g. all builtins). The allocator matches
    /// the one that originally allocated `userdata`; the registry passes
    /// it through so the lifetime is unambiguous.
    userdata_free: ?*const fn (gpa: std.mem.Allocator, ud: *anyopaque) void = null,
};

pub const Schema = struct {
    properties: []const Property,
    allow_extra_properties: bool = false,
    requirements: []const Requirement = &.{},

    pub const Property = struct {
        name: []const u8,
        kind: Kind,
        description: []const u8,
        required: bool,
        nullable: bool = false,
        /// When `kind == .object`, constrain every value in the object to this
        /// scalar kind. Null leaves the object open for arbitrary JSON values.
        object_value_kind: ?Kind = null,
        /// Enum constraint values. When present, the property is restricted
        /// to one of these values. Serialized as `"enum": [...]` in the
        /// tool definition JSON so the model knows the valid options.
        enum_values: ?[]const []const u8 = null,
        /// Default value stored as a raw JSON string fragment (e.g. `"42"`,
        /// `"true"`, `"\"auto\""`). When present, serialized as
        /// `"default": <value>` in the tool definition JSON.
        default_value: ?[]const u8 = null,
        /// Additional JSON kinds accepted by a simple oneOf/anyOf union.
        /// Empty for ordinary properties; `kind` remains the primary branch.
        kind_alternatives: []const Kind = &.{},
        /// True when the source schema has no safely projectable type shape.
        /// Local validation must defer that decision to the source tool/server.
        kind_unconstrained: bool = false,

        pub fn acceptsKind(self: Property, kind: Kind) bool {
            if (self.kind == kind) return true;
            for (self.kind_alternatives) |alternative| {
                if (alternative == kind) return true;
            }
            return false;
        }

        /// Optional fields are represented as nullable on the wire in strict
        /// mode, where providers require every property to be present. Accept
        /// that same representation at execution time.
        pub fn acceptsNull(self: Property) bool {
            return self.nullable or !self.required;
        }
    };

    /// Conditional requirements for flat command-style schemas. Keeping
    /// these in the schema lets the shared executor reject incomplete calls
    /// before a tool-specific parser or UI bridge sees them.
    pub const Requirement = struct {
        when_property: []const u8,
        equals: []const u8,
        required_properties: []const []const u8,
    };

    pub const Kind = enum { string, integer, number, object, array, boolean };

    /// Deep-copy the schema: every property string, the enum-value lists, and
    /// the properties array are duplicated into `gpa`. Registry records that
    /// must outlive the schema's original owner (MCP client tools surviving a
    /// disconnect/reconnect) use this so the borrowed strings can never dangle.
    pub fn clone(self: Schema, gpa: std.mem.Allocator) !Schema {
        const props = try gpa.alloc(Property, self.properties.len);
        errdefer gpa.free(props);
        var built: usize = 0;
        errdefer {
            for (props[0..built]) |*prop| {
                gpa.free(prop.name);
                gpa.free(prop.description);
                if (prop.enum_values) |ev| {
                    for (ev) |v| gpa.free(v);
                    gpa.free(ev);
                }
                if (prop.default_value) |dv| gpa.free(dv);
                if (prop.kind_alternatives.len > 0) gpa.free(prop.kind_alternatives);
            }
        }
        for (self.properties, 0..) |prop, i| {
            const name = try gpa.dupe(u8, prop.name);
            errdefer gpa.free(name);
            const description = try gpa.dupe(u8, prop.description);
            errdefer gpa.free(description);
            const enum_values = if (prop.enum_values) |ev| try cloneEnumValues(gpa, ev) else null;
            errdefer if (enum_values) |values| {
                for (values) |value| gpa.free(value);
                gpa.free(values);
            };
            const kind_alternatives = if (prop.kind_alternatives.len == 0) &.{} else blk: {
                const copy = try gpa.alloc(Kind, prop.kind_alternatives.len);
                @memcpy(copy, prop.kind_alternatives);
                break :blk copy;
            };
            errdefer if (kind_alternatives.len > 0) gpa.free(kind_alternatives);
            props[i] = .{
                .name = name,
                .kind = prop.kind,
                .description = description,
                .required = prop.required,
                .nullable = prop.nullable,
                .object_value_kind = prop.object_value_kind,
                .enum_values = enum_values,
                .default_value = if (prop.default_value) |dv| try gpa.dupe(u8, dv) else null,
                .kind_alternatives = kind_alternatives,
                .kind_unconstrained = prop.kind_unconstrained,
            };
            built = i + 1;
        }
        const requirements = try cloneRequirements(gpa, self.requirements);
        return .{
            .properties = props,
            .allow_extra_properties = self.allow_extra_properties,
            .requirements = requirements,
        };
    }

    fn cloneEnumValues(gpa: std.mem.Allocator, ev: []const []const u8) ![]const []const u8 {
        const copy = try gpa.alloc([]const u8, ev.len);
        errdefer gpa.free(copy);
        var built: usize = 0;
        errdefer {
            for (copy[0..built]) |v| gpa.free(v);
        }
        for (ev, 0..) |v, i| {
            copy[i] = try gpa.dupe(u8, v);
            built = i + 1;
        }
        return copy;
    }

    fn cloneRequirements(gpa: std.mem.Allocator, requirements: []const Requirement) ![]const Requirement {
        const copy = try gpa.alloc(Requirement, requirements.len);
        errdefer gpa.free(copy);
        var built: usize = 0;
        errdefer {
            for (copy[0..built]) |requirement| freeRequirement(gpa, requirement);
        }
        for (requirements, 0..) |requirement, index| {
            const required_properties = try cloneEnumValues(gpa, requirement.required_properties);
            errdefer freeStringList(gpa, required_properties);
            const when_property = try gpa.dupe(u8, requirement.when_property);
            errdefer gpa.free(when_property);
            const equals = try gpa.dupe(u8, requirement.equals);
            errdefer gpa.free(equals);
            copy[index] = .{
                .when_property = when_property,
                .equals = equals,
                .required_properties = required_properties,
            };
            built = index + 1;
        }
        return copy;
    }

    fn freeRequirement(gpa: std.mem.Allocator, requirement: Requirement) void {
        gpa.free(requirement.when_property);
        gpa.free(requirement.equals);
        freeStringList(gpa, requirement.required_properties);
    }

    fn freeStringList(gpa: std.mem.Allocator, strings: []const []const u8) void {
        for (strings) |string| gpa.free(string);
        gpa.free(strings);
    }

    /// Free all owned slices in the schema's properties.
    pub fn deinit(self: *Schema, gpa: std.mem.Allocator) void {
        for (self.properties) |*prop| {
            gpa.free(prop.name);
            gpa.free(prop.description);
            if (prop.enum_values) |ev| {
                for (ev) |v| gpa.free(v);
                gpa.free(ev);
            }
            if (prop.default_value) |dv| gpa.free(dv);
            if (prop.kind_alternatives.len > 0) gpa.free(prop.kind_alternatives);
        }
        if (self.properties.len > 0) gpa.free(self.properties);
        for (self.requirements) |requirement| freeRequirement(gpa, requirement);
        if (self.requirements.len > 0) gpa.free(self.requirements);
        self.* = undefined;
    }
};

test "tool contract: Schema.clone preserves extended contract fields" {
    const gpa = std.testing.allocator;
    const source: Schema = .{
        .properties = &.{.{
            .name = "env",
            .kind = .object,
            .description = "Environment",
            .required = false,
            .object_value_kind = .string,
        }},
        .allow_extra_properties = true,
        .requirements = &.{.{
            .when_property = "command",
            .equals = "run",
            .required_properties = &.{"env"},
        }},
    };
    var cloned = try source.clone(gpa);
    defer cloned.deinit(gpa);

    try std.testing.expect(cloned.properties.ptr != source.properties.ptr);
    try std.testing.expect(cloned.requirements.ptr != source.requirements.ptr);
    try std.testing.expect(cloned.allow_extra_properties);
    try std.testing.expectEqual(Schema.Kind.string, cloned.properties[0].object_value_kind.?);
    try std.testing.expectEqualStrings("command", cloned.requirements[0].when_property);
    try std.testing.expectEqualStrings("env", cloned.requirements[0].required_properties[0]);
}

pub fn ok(gpa: std.mem.Allocator, stdout: []u8) Error!Output {
    const stderr = try gpa.alloc(u8, 0);
    return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
}

pub fn okWithDisplay(gpa: std.mem.Allocator, stdout: []u8, display: []u8) Error!Output {
    assert(stdout.len > 0);
    assert(display.len > 0);
    const stderr = try gpa.alloc(u8, 0);
    return .{ .stdout = stdout, .stderr = stderr, .code = 0, .display = .{ .text = display } };
}

pub fn fail(gpa: std.mem.Allocator, message: []const u8, code: u8) Error!Output {
    assert(code != 0);
    assert(message.len > 0);
    const stdout = try gpa.alloc(u8, 0);
    errdefer gpa.free(stdout);
    const stderr = try gpa.dupe(u8, message);
    return .{ .stdout = stdout, .stderr = stderr, .code = code };
}

pub fn failFmt(
    gpa: std.mem.Allocator,
    code: u8,
    comptime fmt: []const u8,
    args: anytype,
) Error!Output {
    assert(code != 0);
    const stdout = try gpa.alloc(u8, 0);
    errdefer gpa.free(stdout);
    const stderr = try std.fmt.allocPrint(gpa, fmt, args);
    return .{ .stdout = stdout, .stderr = stderr, .code = code };
}

/// Helper for display implementations. Parses the argument JSON and extracts
/// a single string field; returns the bare `fallback` (owned) when the JSON is
/// partial / invalid / missing the field.
pub fn readFileBytes(gpa: std.mem.Allocator, io: std.Io, absolute: []const u8, bytes_max: usize) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, absolute, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(bytes_max)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
}

pub fn joinPath(gpa: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    return std.fs.path.join(gpa, &.{ cwd, path });
}

pub fn mapAllocError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.Unexpected,
    };
}

pub fn extractStringField(
    gpa: std.mem.Allocator,
    args: []const u8,
    field: []const u8,
    fallback: []const u8,
) std.mem.Allocator.Error![]u8 {
    if (args.len == 0) return gpa.dupe(u8, fallback);
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, args, .{}) catch {
        return gpa.dupe(u8, fallback);
    };
    defer parsed.deinit();
    if (parsed.value != .object) return gpa.dupe(u8, fallback);
    const value = parsed.value.object.get(field) orelse return gpa.dupe(u8, fallback);
    if (value != .string) return gpa.dupe(u8, fallback);
    return gpa.dupe(u8, value.string);
}
