//! Shared HTTP-client plumbing: buffer sizes, wire media types, and status
//! predicates common to every outbound HTTP path (AI wire clients, the
//! models.dev registry fetcher, MCP, the bash-safety classifier, Codex OAuth).
//! Leaf — imports nothing outside this repo except `os.zig` (comptime OS tag)
//! and std — so any src/ module can consume it;
//! lib/ modules keep their own consts (INV-LEAF-1 forbids lib → src imports).

const std = @import("std");
const os = @import("os.zig");

/// std.http.Client head-phase buffers, sized for provider/matcher traffic.
pub const redirect_buffer_bytes: u32 = 8192;
pub const transfer_buffer_bytes: u32 = 4096;
pub const body_buffer_bytes: u32 = 4096;

/// Wire media types. RFC-fixed values — they can never change.
pub const content_type_json = "application/json";
pub const media_type_event_stream = "text/event-stream";

/// RFC 6750 authorization scheme prefix for `Authorization` header values.
pub const bearer_prefix = "Bearer ";

/// Whole-word markers: a path segment is credential-bearing when one of these
/// appears as an identifier word (`token`, `my_token`, `authToken`, `keys`).
///
/// Matching is word-bounded rather than a raw substring scan (#801). The
/// previous substring rule redacted `authorize` (`auth`), `monkey` (`key`),
/// `oauth`, and `keyboard`, which cost log detail on ordinary endpoints without
/// protecting anything — those words are not credentials. A false negative is
/// still worse than a false positive, so the boundary rules are deliberately
/// loose: separators (`-`, `_`, `.`, `%`), camelCase transitions, digits, and a
/// trailing plural `s` all count as boundaries.
const credential_word_markers = [_][]const u8{
    "token", "key", "secret", "auth", "password", "passwd", "apikey", "credential", "bearer",
};

/// Prefix markers: unambiguous token shapes, matched anywhere in a segment
/// because they do not occur inside ordinary English path words. Covers the
/// short `sk-`-style keys the length heuristic used to miss (#801) and the
/// provider prefixes that are recognizable even in a 20-character token.
const credential_prefix_markers = [_][]const u8{
    "sk-",  "sk_live",     "sk_test", "eyj",   "ghp_",  "gho_",   "ghu_",    "ghs_",
    "ghr_", "github_pat_", "xoxb-",   "xoxp-", "xoxa-", "xoxs-",  "akia",    "asia",
    "aiza", "ya29.",       "hf_",     "npm_",  "pypi-", "glpat-", "dop_v1_", "shpat_",
};

/// Longest segment percent-decoded for the marker scan. A longer segment is
/// scanned in its raw form only: paths that large are not credential-shaped,
/// and decoding without a cap would let a URL size the stack frame.
const credential_scan_buf_bytes: usize = 512;

/// Case-insensitive substring search that does not allocate, so a marker is
/// found in a segment of any length (the previous 256-byte stack buffer
/// skipped the marker scan for longer segments).
fn containsMarkerIgnoreCase(segment: []const u8, marker: []const u8) bool {
    if (marker.len == 0) return true;
    if (segment.len < marker.len) return false;
    var index: usize = 0;
    while (index + marker.len <= segment.len) : (index += 1) {
        var matched = true;
        for (marker, 0..) |marker_ch, offset| {
            if (std.ascii.toLower(segment[index + offset]) != std.ascii.toLower(marker_ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

/// Decode `%XX` escapes from `raw` into `buf`. Returns null when an escape is
/// malformed or the decoded form does not fit, in which case the caller keeps
/// the raw-form verdict instead of failing open on a truncated scan.
fn percentDecodeInto(buf: []u8, raw: []const u8) ?[]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == '%' and index + 2 < raw.len) {
            const high = std.fmt.charToDigit(raw[index + 1], 16) catch return null;
            const low = std.fmt.charToDigit(raw[index + 2], 16) catch return null;
            if (len == buf.len) return null;
            buf[len] = high * 16 + low;
            len += 1;
            index += 3;
            continue;
        }
        if (len == buf.len) return null;
        buf[len] = raw[index];
        len += 1;
        index += 1;
    }
    return buf[0..len];
}

/// True when `segment[at..at + marker.len]` matches `marker` as one identifier
/// word. Boundaries are separator bytes, camelCase transitions, digits after
/// the marker, and a trailing plural `s`. See `credential_word_markers`.
fn markerAtWordBoundary(segment: []const u8, at: usize, marker: []const u8) bool {
    if (!containsMarkerIgnoreCase(segment[at .. at + marker.len], marker)) return false;
    // Word start: beginning, a non-alphanumeric separator, or a camelCase
    // transition into the marker's first character.
    if (at > 0 and std.ascii.isAlphanumeric(segment[at - 1]) and !std.ascii.isUpper(segment[at])) return false;
    const end = at + marker.len;
    if (end == segment.len) return true;
    const next = segment[end];
    // Word end: a separator, a camelCase transition, a numeric suffix
    // (`token123`), or a trailing plural (`keys`, `tokens`, `secrets`).
    if (!std.ascii.isAlphanumeric(next) or std.ascii.isUpper(next) or std.ascii.isDigit(next)) return true;
    return next == 's' and (end + 1 == segment.len or !std.ascii.isAlphanumeric(segment[end + 1]));
}

/// Marker scan over one (already percent-decoded) segment.
fn scanCredentialMarkers(segment: []const u8) bool {
    for (credential_prefix_markers) |marker| {
        if (containsMarkerIgnoreCase(segment, marker)) return true;
    }
    for (credential_word_markers) |marker| {
        if (segment.len < marker.len) continue;
        var at: usize = 0;
        while (at + marker.len <= segment.len) : (at += 1) {
            if (markerAtWordBoundary(segment, at, marker)) return true;
        }
    }
    return false;
}

/// True when the segment is an opaque token rather than a readable path word:
/// a long unbroken base64url-ish run, or a shorter run that mixes case and
/// digits (which no human writes in a URL path). Dots are allowed so a JWT
/// (`eyJ....eyJ....sig`) matches.
fn isOpaqueTokenSegment(segment: []const u8) bool {
    var has_upper = false;
    var has_lower = false;
    var has_digit = false;
    for (segment) |ch| {
        if (std.ascii.isAlphabetic(ch)) {
            if (std.ascii.isUpper(ch)) has_upper = true else has_lower = true;
        } else if (std.ascii.isDigit(ch)) {
            has_digit = true;
        } else if (ch != '-' and ch != '_' and ch != '.') {
            return false;
        }
    }
    if (!has_upper and !has_lower and !has_digit) return false;
    if (segment.len >= 32) return true;
    // Short (<32) opaque tokens used to leak because only the length rule
    // existed (#801). Mixed case plus a digit at 20+ characters is not a word.
    if (segment.len >= 20 and has_digit and has_upper and has_lower) return true;
    // A dotted, digit-bearing base64url run has the JWT/signed-token shape.
    return segment.len >= 24 and has_digit and std.mem.indexOfScalar(u8, segment, '.') != null;
}

/// True when a path segment looks credential-bearing.
///
/// Scans the raw form first (the common case), then the percent-decoded form so
/// `%74oken` cannot smuggle a marker past the scan (#801). Decoding is bounded
/// by `credential_scan_buf_bytes`; an oversized or malformed segment keeps the
/// raw-form verdict.
fn isCredentialPathSegment(segment: []const u8) bool {
    if (segment.len == 0) return false;
    if (scanCredentialMarkers(segment)) return true;
    if (std.mem.indexOfScalar(u8, segment, '%') != null and segment.len <= credential_scan_buf_bytes) {
        var buf: [credential_scan_buf_bytes]u8 = undefined;
        if (percentDecodeInto(&buf, segment)) |decoded| {
            if (!std.mem.eql(u8, decoded, segment) and scanCredentialMarkers(decoded)) return true;
        }
    }
    return isOpaqueTokenSegment(segment);
}

/// Replace every credential-looking path segment with `***`, keeping the
/// surrounding structure so the log still identifies the endpoint shape.
fn redactPathSegments(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    // Segments are separated by '/'. Copy each separator first so empty
    // segments (a leading or doubled '/') survive, and never append a
    // separator after the final segment.
    var index: usize = 0;
    while (index < path.len) {
        if (path[index] == '/') {
            try out.append(allocator, '/');
            index += 1;
            continue;
        }
        const next_slash = std.mem.indexOfScalarPos(u8, path, index, '/') orelse path.len;
        const segment = path[index..next_slash];
        if (isCredentialPathSegment(segment)) {
            try out.appendSlice(allocator, "***");
        } else {
            try out.appendSlice(allocator, segment);
        }
        index = next_slash;
    }
}

/// Copy `url` for logging with every credential-bearing part removed: the
/// query string, the fragment, the `userinfo@` prefix, and any path segment
/// that looks like a token.
///
/// All four carry credentials into persistent logs: `https://host/v1?key=secret`,
/// `https://user:pass@host/v1`, and a gateway that authenticates in the path
/// (`https://host/v1/sk-live-.../chat`). Returns an owned copy. Shared by every
/// client so redaction cannot drift between transports.
pub fn redactUrlForLog(gpa: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error![]u8 {
    var end = url.len;
    if (std.mem.indexOfScalar(u8, url, '?')) |i| end = @min(end, i);
    if (std.mem.indexOfScalar(u8, url, '#')) |i| end = @min(end, i);
    const no_query = url[0..end];

    const scheme_end = std.mem.indexOf(u8, no_query, "://");
    const authority_start = if (scheme_end) |i| i + 3 else 0;
    // The first `/` after the authority ends the host[:port] portion.
    const path_start = std.mem.indexOfScalarPos(u8, no_query, authority_start, '/') orelse no_query.len;

    // `userinfo@` is everything before the LAST `@` in the authority, so a
    // password containing `@` cannot leak the tail.
    const authority = no_query[authority_start..path_start];
    const at_pos = std.mem.lastIndexOfScalar(u8, authority, '@');

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (scheme_end) |i| try out.appendSlice(gpa, no_query[0 .. i + 3]);
    if (at_pos != null) try out.appendSlice(gpa, "***@");
    const host_start = if (at_pos) |relative| authority_start + relative + 1 else authority_start;
    try out.appendSlice(gpa, no_query[host_start..path_start]);
    try redactPathSegments(gpa, &out, no_query[path_start..]);
    return out.toOwnedSlice(gpa);
}

/// Log truncation budgets shared by the AI wire clients: request/response
/// bodies are logged head-first at `log_head_bytes_max`, with up to
/// `log_tail_bytes_max` recovered past the cut when a tools array is found.
pub const log_head_bytes_max: usize = 12 * 1024;
pub const log_tail_bytes_max: usize = 4096;

/// True for the 2xx success band.
pub fn isSuccess(status: u16) bool {
    return status >= 200 and status < 300;
}

/// Read a whole (decompressed) response body into owned memory, bounded at
/// `max_bytes`. Caller frees the returned slice with `gpa`.
///
/// This is the one canonical read+decompress sequence (#815.2): the
/// `content_encoding` switch sizes a heap window buffer for zstd/deflate/
/// gzip (identity needs none), `.compress` is rejected with
/// `error.UnsupportedCompressionMethod`, and the decompressing reader is
/// drained via `allocRemaining(..., .limited(max_bytes))` — so an oversized
/// body fails with `error.StreamTooLong` and every other read error passes
/// through unchanged. Callers map `StreamTooLong` to their own size error
/// (e.g. `error.ResponseTooLarge`) because that name is per-module.
///
/// Streaming consumers (SSE / incremental parsers) must NOT use this: they
/// need `Response.readerDecompressing` directly so chunks can be observed
/// as they arrive (see `src/ai/transport.zig`).
pub fn readBody(gpa: std.mem.Allocator, response: *std.http.Client.Response, max_bytes: usize) ![]u8 {
    var empty_decompress_buffer: [0]u8 = .{};
    var decompress_buffer: []u8 = &empty_decompress_buffer;
    var decompress_buffer_owned = false;
    switch (response.head.content_encoding) {
        .identity => {},
        .zstd => {
            decompress_buffer = try gpa.alloc(u8, std.compress.zstd.default_window_len);
            decompress_buffer_owned = true;
        },
        .deflate, .gzip => {
            decompress_buffer = try gpa.alloc(u8, std.compress.flate.max_window_len);
            decompress_buffer_owned = true;
        },
        .compress => return error.UnsupportedCompressionMethod,
    }
    defer if (decompress_buffer_owned) gpa.free(decompress_buffer);

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    return reader.allocRemaining(gpa, .limited(max_bytes));
}

/// Pure head-cut for log lines: bodies at or under `log_head_bytes_max` pass
/// through verbatim (no allocation, no marker); longer bodies are cut at the
/// Pure head-cut for log lines: bodies at or under `log_head_bytes_max` pass
/// through verbatim (no allocation, no marker); longer bodies are cut at the
/// limit. See `logBytesToolsTail` for the richer tools-recovery variant.
pub fn logBytesHead(bytes: []const u8) []const u8 {
    if (bytes.len <= log_head_bytes_max) return bytes;
    return bytes[0..log_head_bytes_max];
}

/// Tail-aware log truncation: when the body exceeds `log_head_bytes_max`,
/// keep the head AND append a tail slice so the `tools` array (which
/// serializes after `messages` and is usually past the head) stays visible
/// when triaging "the model can't call tools" reports. The tail is located
/// by finding `"tools":` in the full body; if absent (or already inside the
/// head), a plain `[...{n} more bytes]` ellipsis is used.
///
/// Returns either `bytes` verbatim (short body, or long body without a
/// tools array past the head — caller frees nothing) or a freshly
/// allocated slice (caller frees via `gpa` when `result.ptr != bytes.ptr`).
pub fn wireBodyLoggingEnabled() bool {
    if (comptime os.is_windows) return true;
    const raw = std.c.getenv("ZAY_NO_WIRE_LOG") orelse return true;
    const val = std.mem.span(raw);
    return !std.mem.eql(u8, val, "1") and !std.ascii.eqlIgnoreCase(val, "true");
}

pub fn logBytesToolsTail(gpa: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const limit = log_head_bytes_max;
    if (bytes.len <= limit) return bytes;
    if (std.mem.indexOf(u8, bytes, "\"tools\":")) |pos| {
        if (pos >= limit) {
            const tail_end = @min(bytes.len, pos + log_tail_bytes_max);
            return std.fmt.allocPrint(gpa, "{s}\n   [...{d} bytes truncated...]\n   {s}", .{
                bytes[0..limit],
                bytes.len - limit,
                bytes[pos..tail_end],
            });
        }
    }
    return std.fmt.allocPrint(gpa, "{s}\n   [...{d} more bytes]", .{ bytes[0..limit], bytes.len - limit });
}

test "isSuccess accepts exactly the 2xx band" {
    try std.testing.expect(!isSuccess(199));
    try std.testing.expect(isSuccess(200));
    try std.testing.expect(isSuccess(299));
    try std.testing.expect(!isSuccess(300));
}

test "redactUrlForLog strips query, fragment, userinfo, and path credentials" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "https://host/v1?key=secret", .expected = "https://host/v1" },
        .{ .input = "https://host/v1#frag", .expected = "https://host/v1" },
        .{ .input = "https://user:pass@host/v1?key=secret", .expected = "https://***@host/v1" },
        .{ .input = "https://user@host", .expected = "https://***@host" },
        .{ .input = "https://host/v1", .expected = "https://host/v1" },
        .{ .input = "https://host:8443/v1/chat", .expected = "https://host:8443/v1/chat" },
        // Path tokens: a gateway that authenticates in the URL path.
        .{ .input = "https://host/v1/sk-live-a1b2c3/chat", .expected = "https://host/v1/***/chat" },
        .{ .input = "https://host/v1/token/chat", .expected = "https://host/v1/***/chat" },
        .{ .input = "https://host/keys/v1", .expected = "https://host/***/v1" },
        // An opaque high-entropy segment with no telltale word.
        .{ .input = "https://host/v1/a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6/v1", .expected = "https://host/v1/***/v1" },
        // A password containing '@' must not leak its tail.
        .{ .input = "https://user:p@ss@host/v1", .expected = "https://***@host/v1" },
        // IPv6 authorities keep their brackets and port.
        .{ .input = "http://[::1]:8080/v1?k=v", .expected = "http://[::1]:8080/v1" },
    };
    for (cases) |c| {
        const redacted = try redactUrlForLog(gpa, c.input);
        defer gpa.free(redacted);
        try std.testing.expectEqualStrings(c.expected, redacted);
    }
}

test "redactUrlForLog redacts long, dotted, and all-alpha path tokens (#794)" {
    const gpa = std.testing.allocator;

    // A marker past the old 256-byte stack buffer must still be caught.
    const long_marker = try gpa.alloc(u8, 305);
    defer gpa.free(long_marker);
    @memcpy(long_marker[0..5], "TOKEN");
    @memset(long_marker[5..], 'a');
    const long_url = try std.fmt.allocPrint(gpa, "https://host/v1/{s}/chat", .{long_marker});
    defer gpa.free(long_url);
    const redacted_long = try redactUrlForLog(gpa, long_url);
    defer gpa.free(redacted_long);
    try std.testing.expectEqualStrings("https://host/v1/***/chat", redacted_long);

    // A dotted JWT-shaped segment is opaque even without a marker word.
    const jwt = "aaa.bbb.ccc0123456789012345678901234567890123456789";
    const jwt_url = try std.fmt.allocPrint(gpa, "https://host/v1/{s}/chat", .{jwt});
    defer gpa.free(jwt_url);
    const redacted_jwt = try redactUrlForLog(gpa, jwt_url);
    defer gpa.free(redacted_jwt);
    try std.testing.expectEqualStrings("https://host/v1/***/chat", redacted_jwt);

    // A long all-alphabetic run (no digit) is still treated as opaque.
    const alpha = "abcdefghijklmnopqrstuvwxyzabcdef";
    const alpha_url = try std.fmt.allocPrint(gpa, "https://host/v1/{s}/chat", .{alpha});
    defer gpa.free(alpha_url);
    const redacted_alpha = try redactUrlForLog(gpa, alpha_url);
    defer gpa.free(redacted_alpha);
    try std.testing.expectEqualStrings("https://host/v1/***/chat", redacted_alpha);
}

test "redactUrlForLog redacts short, prefixed, and percent-encoded tokens (#801)" {
    const gpa = std.testing.allocator;
    // Every case is a live-token shape the pre-#801 heuristic leaked: short
    // opaque runs (<32), provider prefixes without `sk-`, and markers hidden
    // behind percent escapes.
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        // Short opaque token: mixed case + digit at 20 characters.
        .{ .input = "https://host/v1/AbCdEf0123456789xyzQ/x", .expected = "https://host/v1/***/x" },
        // Short provider prefixes that never reach the 32-char length rule.
        .{ .input = "https://host/v1/sk-abc123/chat", .expected = "https://host/v1/***/chat" },
        .{ .input = "https://host/v1/ghp_16CharsLongToken/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/gho_abc/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/xoxb-1234-abcd/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/glpat-abc123/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/hf_abcdefghij/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/npm_abc123/x", .expected = "https://host/v1/***/x" },
        // Percent-encoded markers must not evade the scan.
        .{ .input = "https://host/v1/%74oken/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/%61uth/chat", .expected = "https://host/v1/***/chat" },
        .{ .input = "https://host/v1/my%5Ftoken/x", .expected = "https://host/v1/***/x" },
        // Word-bounded markers on separator and camelCase boundaries.
        .{ .input = "https://host/v1/my_token/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/authToken/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/keys/x", .expected = "https://host/v1/***/x" },
        // A plural marker (`tokens`) is still credential-bearing; a path that
        // merely mentions passwords is redacted too, since the safer verdict
        // costs only log detail.
        .{ .input = "https://host/v1/tokens/x", .expected = "https://host/v1/***/x" },
        .{ .input = "https://host/v1/passwords-hint", .expected = "https://host/v1/***" },
    };
    for (cases) |c| {
        const redacted = try redactUrlForLog(gpa, c.input);
        defer gpa.free(redacted);
        try std.testing.expectEqualStrings(c.expected, redacted);
    }
}

test "redactUrlForLog leaves marker-bearing words that are not credentials (#801)" {
    const gpa = std.testing.allocator;
    // These contain a marker substring but not a credential: redacting them
    // only destroyed log detail, which was the over-redaction half of #801.
    const cases = [_][]const u8{
        "https://host/oauth/authorize",
        "https://host/v1/monkey",
        "https://host/keyboard/shortcuts",
        "https://host/v1/authorization/callback",
        "https://host/v1/keywords/search",
    };
    for (cases) |input| {
        const redacted = try redactUrlForLog(gpa, input);
        defer gpa.free(redacted);
        try std.testing.expectEqualStrings(input, redacted);
    }
}

test "redactUrlForLog leaves ordinary path segments intact" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "https://api.openai.com/v1/chat/completions",
        "https://gateway.example.com/openai/v1",
        "https://host/backend-api/codex/responses",
        // A plain `-`-separated multi-word slug is still a path word.
        "https://host/v1/chat-completions-beta",
        "https://host/v1/responses",
    };
    for (cases) |input| {
        const redacted = try redactUrlForLog(gpa, input);
        defer gpa.free(redacted);
        try std.testing.expectEqualStrings(input, redacted);
    }
}

test "logBytesHead passes short bodies and cuts at the shared limit" {
    const short = "hello";
    try std.testing.expectEqualStrings(short, logBytesHead(short));
    var long: [log_head_bytes_max + 1]u8 = undefined;
    @memset(&long, 'x');
    const cut = logBytesHead(&long);
    try std.testing.expectEqual(log_head_bytes_max, cut.len);
    try std.testing.expect(cut.ptr == long[0..].ptr);
}

test "logBytesToolsTail passes short bodies through untouched (no allocation)" {
    const gpa = std.testing.allocator;
    const short = "hello world";
    const out = try logBytesToolsTail(gpa, short);
    // Pointer equality proves no allocation happened — the slice is aliased.
    try std.testing.expect(out.ptr == short.ptr);
    try std.testing.expectEqualStrings(short, out);
}

test "logBytesToolsTail truncation surfaces the tools array past the head" {
    const gpa = std.testing.allocator;

    // Build a ~20KB body: ~13KB of message filler, then the `tools` array the
    // old head-only truncation would have hidden. JSON key order is
    // model → messages → … → tools, so this mirrors a real payload.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"model\":\"m\",\"messages\":[{\"role\":\"system\",\"content\":\"");
    var filler: usize = 0;
    while (filler < 13 * 1024) : (filler += 1) try body.append(gpa, 'x');
    try body.appendSlice(gpa, "\"}],\"stream\":true,\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]}");

    const out = try logBytesToolsTail(gpa, body.items);
    defer if (out.ptr != body.items.ptr) gpa.free(out);

    // The tools array is now visible despite living past the 12KB head.
    try std.testing.expect(std.mem.indexOf(u8, out, "\"tools\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"name\":\"bash\"") != null);
    // The truncation marker is present.
    try std.testing.expect(std.mem.indexOf(u8, out, "bytes truncated") != null);
    // And it was allocated (not aliased).
    try std.testing.expect(out.ptr != body.items.ptr);
}

test "logBytesToolsTail truncation falls back to an ellipsis when there is no tools array" {
    const gpa = std.testing.allocator;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"model\":\"m\",\"content\":\"");
    var filler: usize = 0;
    while (filler < 13 * 1024) : (filler += 1) try body.append(gpa, 'x');
    try body.appendSlice(gpa, "\"}");

    const out = try logBytesToolsTail(gpa, body.items);
    defer gpa.free(out);
    try std.testing.expect(out.ptr != body.items.ptr);
    try std.testing.expect(std.mem.indexOf(u8, out, "more bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"tools\":") == null);
}

// ── Retry / transient-failure helpers ────────────────────────────────────
//
// Shared by the chat-completions client (`ai/openai_compatible.zig`) and the
// Responses client (`ai/responses_core.zig`) so both wire dialects retry
// transient head-phase failures with identical delays.

/// Upper bound on ALL retry delays (exponential backoff and server-sent
/// `Retry-After`), in milliseconds. An untrusted `Retry-After` header must
/// not be able to stall the worker for an effectively unbounded duration.
pub const retry_max_delay_ms: u64 = 8000;

/// Head-phase statuses worth retrying: 429 (rate limit) and 5xx (server).
pub fn isRetryableHeadStatus(status: u16) bool {
    return status == 429 or status >= 500;
}

/// Extract an integer-seconds `Retry-After` value from a raw HTTP head.
/// HTTP-date formatted values are out of scope and yield null (gateways
/// practically send integer seconds). Pure — tested directly.
pub fn parseRetryAfterSeconds(head_bytes: []const u8) ?u64 {
    var it = std.mem.splitSequence(u8, head_bytes, "\r\n");
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "retry-after")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        return std.fmt.parseInt(u64, value, 10) catch null;
    }
    return null;
}

/// Delay before a retry: the server's `Retry-After` (integer seconds) when
/// present — capped at `retry_max_delay_ms` — otherwise exponential backoff
/// `base * 2^attempt`, capped. Pure — tested directly.
pub fn retryDelayMs(base_ms: u64, attempt: u32, retry_after_secs: ?u64) u64 {
    if (retry_after_secs) |secs| {
        // Saturating: an absurd header value must not wrap and stall.
        return @min(secs *| std.time.ms_per_s, retry_max_delay_ms);
    }
    // Exponential backoff `base * 2^attempt`, saturating so an absurd
    // base can't wrap, then capped.
    var backoff = base_ms;
    var i: u32 = 0;
    while (i < attempt) : (i += 1) backoff *|= 2;
    return @min(backoff, retry_max_delay_ms);
}

/// Map a failure that occurred before any response bytes (connect, body
/// send, or head read) to `error.ConnectionFailed` when it is a transient
/// connection/read drop. `prompt` retries those verbatim — the model has
/// produced nothing and no tool has run, so the request is idempotent,
/// exactly like a head-phase 429/5xx. Protocol-level rejects are returned
/// unchanged; a retry will not fix them.
///
/// `error.Unexpected` is deliberately included: in the head phase (before
/// any response bytes) it is almost always a connect/read drop, and Windows
/// surfaces connection-refused as NTSTATUS 0xc0000236 (`error.Unexpected`)
/// rather than `error.ConnectionRefused`. The breadth is accepted because no
/// other `error.Unexpected` source is expected before any response bytes.
///
/// `error.HttpConnectionClosing` is std.http's report for reusing an idle
/// keep-alive connection the server already closed (0-byte head read): the
/// retry loop reconnects and re-sends, so the user sees nothing.
pub fn headPhaseFailure(err: anyerror) anyerror {
    return switch (err) {
        error.ReadFailed,
        error.WriteFailed,
        error.EndOfStream,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.BrokenPipe,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.Unexpected,
        => error.ConnectionFailed,
        else => err,
    };
}

/// Set socket-level send/recv timeouts on a std.http connection so a server
/// that accepts the connection but then stalls — no response head, or a
/// mid-body stop — fails instead of blocking the worker forever.
/// Best-effort: a failure to setsockopt is not fatal.
///
/// Windows: `Io.Threaded` opens sockets through the AFD driver, so socket
/// handles are not ws2_32 SOCKETs and setsockopt always fails
/// (WSAENOTSOCK) — skip it rather than warn on every request.
pub fn setSocketTimeout(conn: *std.http.Client.Connection, seconds: u32) void {
    if (os.is_windows) return;
    const tv: std.posix.timeval = .{
        .sec = @intCast(seconds),
        .usec = 0,
    };
    std.posix.setsockopt(
        conn.stream_reader.stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
    std.posix.setsockopt(
        conn.stream_reader.stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
}

/// Return an Io vtable that translates the POSIX EAGAIN produced by
/// SO_RCVTIMEO into the network reader's supported timeout error. Zig 0.16.0's
/// Threaded backend treats EAGAIN as a programmer bug; keep this scoped to
/// Threaded HTTP clients so other Io backends retain their native behavior.
// `Threaded.io` only embeds this pointer; it does not read the anchor while
// constructing the canonical vtable. A real object keeps ReleaseFast builds
// from relying on an invalid null pointer solely to recover that vtable.
var threaded_vtable_anchor: std.Io.Threaded = undefined;
const threaded_vtable = std.Io.Threaded.io(&threaded_vtable_anchor).vtable;
const timeout_aware_threaded_vtable: std.Io.VTable = vtable: {
    var copy = threaded_vtable.*;
    copy.netRead = netReadWithSocketTimeout;
    break :vtable copy;
};

pub fn timeoutAwareIo(io: std.Io) std.Io {
    if (os.is_windows or io.userdata == null) return io;
    if (io.vtable != threaded_vtable) return io;
    return .{ .userdata = io.userdata, .vtable = &timeout_aware_threaded_vtable };
}

fn netReadWithSocketTimeout(
    userdata: ?*anyopaque,
    fd: std.Io.net.Socket.Handle,
    data: [][]u8,
) std.Io.net.Stream.Reader.Error!usize {
    var vectors: [std.Io.Threaded.max_iovecs_len]std.posix.iovec = undefined;
    var vector_count: usize = 0;
    for (data) |buffer| {
        if (vector_count == vectors.len) break;
        if (buffer.len == 0) continue;
        vectors[vector_count] = .{ .base = buffer.ptr, .len = buffer.len };
        vector_count += 1;
    }
    // No writable vectors: nothing to read, and a ReleaseFast assert here
    // would be a no-op (UB if violated). Return explicitly instead (#770).
    if (vector_count == 0) return 0;

    const io: std.Io = .{ .userdata = userdata, .vtable = threaded_vtable };
    var timeout: std.posix.timeval = .{ .sec = 0, .usec = 0 };
    var timeout_len: std.posix.socklen_t = @sizeOf(std.posix.timeval);
    const option_result = std.posix.system.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, @ptrCast(&timeout), &timeout_len);
    if (std.posix.errno(option_result) != .SUCCESS) return std.posix.unexpectedErrno(std.posix.errno(option_result));
    const timeout_ns: i96 = @as(i96, timeout.sec) * std.time.ns_per_s + @as(i96, timeout.usec) * std.time.ns_per_us;
    // Without a socket timeout the native read is already cancellable and
    // cannot hit the backend's SO_RCVTIMEO/EAGAIN bug.
    if (timeout_ns == 0) return threaded_vtable.netRead(userdata, fd, data);
    const started = std.Io.Timestamp.now(io, .awake);
    var message: std.posix.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &vectors,
        .iovlen = @intCast(vector_count),
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    while (true) {
        try threaded_vtable.checkCancel(userdata);
        // A raw blocking read never enters Threaded's cancellable syscall
        // state. Nonblocking reads plus cancellable sleep preserve both the
        // socket timeout and Future.cancel, including a stalled SSE body.
        const result = std.posix.system.recvmsg(fd, &message, std.posix.MSG.DONTWAIT);
        switch (std.posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .AGAIN => {
                const elapsed = started.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
                if (elapsed >= timeout_ns) return error.Timeout;
                const delay_ns = @min(10 * std.time.ns_per_ms, timeout_ns - elapsed);
                try io.sleep(.{ .nanoseconds = delay_ns }, .awake);
            },
            .TIMEDOUT => return error.Timeout,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .NOTCONN, .PIPE => return error.SocketUnconnected,
            .CONNRESET => return error.ConnectionResetByPeer,
            .NETDOWN => return error.NetworkDown,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

test "timeoutAwareIo wraps the Threaded backend only on POSIX" {
    const io = std.testing.io;
    const wrapped = timeoutAwareIo(io);
    if (os.is_windows) {
        try std.testing.expect(wrapped.vtable == io.vtable);
    } else {
        try std.testing.expect(wrapped.vtable == &timeout_aware_threaded_vtable);
    }
}

/// Pull a human-readable message out of an error response body. Handles the
/// common OpenAI-ish shapes — `{"error":{"message":...}}`, `{"error":"..."}`,
/// `{"message":...}` — and falls back to the raw body (capped) when the body
/// isn't JSON or has none of those. Returned slice is owned by `gpa`.
pub fn extractErrorMessage(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const fallback = trimmed[0..@min(trimmed.len, 600)];

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch
        return gpa.dupe(u8, if (fallback.len > 0) fallback else "(empty response body)");
    defer parsed.deinit();

    if (parsed.value == .object) {
        const obj = parsed.value.object;
        if (obj.get("error")) |err_val| switch (err_val) {
            .string => |s| return gpa.dupe(u8, s),
            .object => |eo| if (eo.get("message")) |m| {
                if (m == .string) return gpa.dupe(u8, m.string);
            },
            else => {},
        };
        if (obj.get("message")) |m| {
            if (m == .string) return gpa.dupe(u8, m.string);
        }
    }
    return gpa.dupe(u8, if (fallback.len > 0) fallback else "(empty response body)");
}

test "isRetryableHeadStatus accepts 429 and 5xx only" {
    try std.testing.expect(isRetryableHeadStatus(429));
    try std.testing.expect(isRetryableHeadStatus(500));
    try std.testing.expect(isRetryableHeadStatus(503));
    try std.testing.expect(!isRetryableHeadStatus(400));
    try std.testing.expect(!isRetryableHeadStatus(401));
    try std.testing.expect(!isRetryableHeadStatus(200));
}

test "parseRetryAfterSeconds extracts integer seconds from a head" {
    try std.testing.expectEqual(@as(?u64, 5), parseRetryAfterSeconds("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 5\r\nContent-Length: 0\r\n\r\n"));
    // Header name is case-insensitive.
    try std.testing.expectEqual(@as(?u64, 2), parseRetryAfterSeconds("HTTP/1.1 503 Service Unavailable\r\nretry-after: 2\r\n\r\n"));
    // Missing header → null.
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfterSeconds("HTTP/1.1 200 OK\r\n\r\n"));
    // HTTP-date value → null (integer seconds only, per scope).
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfterSeconds("HTTP/1.1 429 Too Many Requests\r\nRetry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\n\r\n"));
    // Negative / non-integer values → null.
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfterSeconds("HTTP/1.1 429 Too Many Requests\r\nRetry-After: -5\r\n\r\n"));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfterSeconds("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1.5\r\n\r\n"));
}

test "retryDelayMs honors Retry-After and caps exponential growth" {
    // Retry-After wins regardless of the attempt count.
    try std.testing.expectEqual(@as(u64, 3000), retryDelayMs(500, 0, 3));
    try std.testing.expectEqual(@as(u64, 3000), retryDelayMs(500, 5, 3));
    // An absurd Retry-After is capped at retry_max_delay_ms — never unbounded.
    try std.testing.expectEqual(retry_max_delay_ms, retryDelayMs(500, 0, 3600));
    try std.testing.expectEqual(retry_max_delay_ms, retryDelayMs(500, 0, 999_999_999));
    // Without the header: base * 2^attempt, capped.
    try std.testing.expectEqual(@as(u64, 500), retryDelayMs(500, 0, null));
    try std.testing.expectEqual(@as(u64, 1000), retryDelayMs(500, 1, null));
    try std.testing.expectEqual(@as(u64, 2000), retryDelayMs(500, 2, null));
    try std.testing.expectEqual(@as(u64, 4000), retryDelayMs(500, 3, null));
    try std.testing.expectEqual(@as(u64, 8000), retryDelayMs(500, 4, null)); // capped
    try std.testing.expectEqual(@as(u64, 8000), retryDelayMs(500, 10, null)); // stays capped
    // A huge base can't wrap.
    try std.testing.expectEqual(retry_max_delay_ms, retryDelayMs(std.math.maxInt(u64), 10, null));
}

test "headPhaseFailure maps transient connection drops to a retryable error" {
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.ReadFailed));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.WriteFailed));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.EndOfStream));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.ConnectionRefused));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.ConnectionResetByPeer));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.ConnectionTimedOut));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.BrokenPipe));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.HttpConnectionClosing));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.HttpRequestTruncated));
    try std.testing.expectEqual(error.ConnectionFailed, headPhaseFailure(error.Unexpected));
    // Permanent failures are returned unchanged.
    try std.testing.expectEqual(error.HttpClientError, headPhaseFailure(error.HttpClientError));
    try std.testing.expectEqual(error.HttpHeadersInvalid, headPhaseFailure(error.HttpHeadersInvalid));
}

test "extractErrorMessage pulls the nested message, plain error, or raw fallback" {
    const gpa = std.testing.allocator;

    // OpenCode Zen's shape: {"type":"error","error":{"type":...,"message":...}}
    const zen = try extractErrorMessage(gpa, "{\"type\":\"error\",\"error\":{\"type\":\"ModelError\",\"message\":\"Free promotion has ended.\"}}");
    defer gpa.free(zen);
    try std.testing.expectEqualStrings("Free promotion has ended.", zen);

    // `error` as a bare string.
    const plain = try extractErrorMessage(gpa, "{\"error\":\"invalid api key\"}");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("invalid api key", plain);

    // Top-level `message`.
    const top = try extractErrorMessage(gpa, "{\"message\":\"something broke\"}");
    defer gpa.free(top);
    try std.testing.expectEqualStrings("something broke", top);

    // Non-JSON body falls back to the raw text.
    const raw = try extractErrorMessage(gpa, "  upstream timeout  ");
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("upstream timeout", raw);

    // Empty body.
    const empty = try extractErrorMessage(gpa, "  ");
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("(empty response body)", empty);
}
