const std = @import("std");
const log = std.log.scoped(.ai);

const ai = @import("../ai.zig");
const http = @import("../http.zig");
const openai_endpoint = @import("openai_endpoint.zig");
const provider_headers = @import("provider_headers.zig");

const redirect_buffer_bytes = http.redirect_buffer_bytes;
const transfer_buffer_bytes = http.transfer_buffer_bytes;
const response_bytes_max: u32 = 1 * 1024 * 1024;
const model_count_max: u32 = 512;

/// Stall bound for the picker's `/v1/models` probe: a server that accepts
/// the connection and then stops sending must fail the probe instead of
/// pinning the model-loader job forever. Socket-level (per-read), so a
/// slow-but-flowing catalogue download still completes; the connect phase
/// itself stays kernel-bounded, exactly like the inference client
/// (`ai/transport.zig`).
const probe_timeout_seconds: u32 = 30;

pub const ModelEntry = struct {
    id: []u8,

    pub fn deinit(self: *ModelEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        self.* = undefined;
    }
};

pub const Options = struct {
    /// Session id for zen sticky routing; when empty the session header is
    /// omitted (an empty-valued header is itself often a 400) but
    /// `x-opencode-client` still identifies Zay.
    session_id: []const u8 = "",
    /// User-configured headers for this provider, `{env:VAR}` already
    /// expanded by the caller. Borrowed for the call.
    user_headers: []const provider_headers.Header = &.{},
    error_status_out: ?*?u16 = null,
    error_detail_out: ?*?[]u8 = null,
};

pub fn listModels(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_url: []const u8,
    api_key: []const u8,
    options: Options,
) ![]ModelEntry {
    if (base_url.len == 0) return error.EmptyBaseUrl;
    if (api_key.len > 0 and !provider_headers.isValidHeaderValue(api_key)) {
        return error.InvalidHeaderValue;
    }

    const v1_root = try openai_endpoint.v1Root(gpa, base_url);
    defer gpa.free(v1_root);
    const url = try std.fmt.allocPrint(gpa, "{s}/models", .{v1_root});
    defer gpa.free(url);

    const authorization: ?[]u8 = if (api_key.len > 0)
        try std.fmt.allocPrint(gpa, "{s}{s}", .{ http.bearer_prefix, api_key })
    else
        null;
    defer if (authorization) |a| gpa.free(a);

    // OpenCode counts the picker's model probes among the traffic that must
    // carry the routing headers, so the probe gets the same merge policy as
    // the inference clients (auto headers + user headers, user wins).
    const specs = try provider_headers.build(gpa, v1_root, ai.WireDialect.resolve(null, "", v1_root), options.user_headers);
    defer provider_headers.freeHeaders(gpa, specs);
    var extra_headers: [provider_headers.max_outbound_headers]std.http.Header = undefined;
    var header_set = provider_headers.HeaderSet.init(&extra_headers);
    header_set.append(specs, .{ .session_id = options.session_id });

    var http_client: std.http.Client = .{ .allocator = gpa, .io = http.timeoutAwareIo(io) };
    defer http_client.deinit();

    var request = try http_client.request(.GET, try std.Uri.parse(url), .{
        .headers = .{ .authorization = if (authorization) |a| .{ .override = a } else .omit },
        .extra_headers = header_set.slice(),
    });
    defer request.deinit();
    try request.sendBodiless();
    // Post-connect stall bound (head + body reads): after `sendBodiless` the
    // connection exists, so this cannot fire during connect. Windows skips
    // the setsockopt inside `setSocketTimeout`; the probe runs on a worker
    // thread, so a connect-phase hang stays off the UI thread.
    if (request.connection) |conn| http.setSocketTimeout(conn, probe_timeout_seconds);
    const safe_url_owned: ?[]u8 = http.redactUrlForLog(gpa, url) catch null;
    defer if (safe_url_owned) |safe| gpa.free(safe);
    log.info("openai_compatible.models.request GET {s}", .{safe_url_owned orelse "(redacted)"});

    var redirect_buffer: [redirect_buffer_bytes]u8 = undefined;
    var response = try request.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);
    log.info("openai_compatible.models.response.head status={d}", .{status});
    if (!http.isSuccess(status)) {
        // Consume the body before returning so provider-specific diagnostics
        // (Google reports invalid keys and disabled APIs here) are not reduced
        // to the opaque HttpClientError shown by the loader.
        const error_body = readBody(gpa, &response) catch |err| {
            log.warn("openai_compatible.models.error status={d} body_read_failed={s}", .{ status, @errorName(err) });
            if (status < 200) return error.HttpUnexpectedStatus;
            if (status >= 500) return error.HttpServerError;
            return error.HttpClientError;
        };
        defer gpa.free(error_body);
        const detail = http.extractErrorMessage(gpa, error_body) catch |err| {
            log.warn("openai_compatible.models.error status={d} detail_unavailable={s}", .{ status, @errorName(err) });
            if (status < 200) return error.HttpUnexpectedStatus;
            if (status >= 500) return error.HttpServerError;
            return error.HttpClientError;
        };
        defer gpa.free(detail);
        if (options.error_status_out) |out| out.* = status;
        if (options.error_detail_out) |out| out.* = gpa.dupe(u8, detail) catch null;
        log.warn("openai_compatible.models.error status={d} detail={s}", .{ status, detail });
        if (status < 200) return error.HttpUnexpectedStatus;
        if (status >= 500) return error.HttpServerError;
        return error.HttpClientError;
    }

    const body = try readBody(gpa, &response);
    defer gpa.free(body);
    return try parseResponse(gpa, body);
}

fn readBody(gpa: std.mem.Allocator, response: *std.http.Client.Response) ![]u8 {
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
    return reader.allocRemaining(gpa, .limited(response_bytes_max)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => |e| e,
    };
}

const ModelsResponse = struct {
    data: []const ModelJson,
};

const ModelJson = struct {
    id: ?[]const u8 = null,
};

fn parseResponse(gpa: std.mem.Allocator, bytes: []const u8) ![]ModelEntry {
    if (bytes.len == 0) return error.EmptyModelsResponse;
    const parsed = std.json.parseFromSlice(ModelsResponse, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidModelsResponse;
    defer parsed.deinit();
    if (parsed.value.data.len > model_count_max) return error.TooManyModels;

    var out: std.ArrayList(ModelEntry) = .empty;
    errdefer {
        for (out.items) |*entry| entry.deinit(gpa);
        out.deinit(gpa);
    }
    for (parsed.value.data) |item| {
        const id = item.id orelse continue;
        // Google's compat layer prefixes ids with "models/" following its
        // native API convention; the chat endpoint expects the bare id.
        const bare = if (std.mem.startsWith(u8, id, "models/")) id["models/".len..] else id;
        if (bare.len == 0) continue;
        try out.append(gpa, .{ .id = try gpa.dupe(u8, bare) });
    }
    return out.toOwnedSlice(gpa);
}
test "parseResponse rejects an empty body with EmptyModelsResponse" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.EmptyModelsResponse, parseResponse(gpa, ""));
}

test "parseResponse keeps non-empty ids and skips blanks" {
    const gpa = std.testing.allocator;
    const models = try parseResponse(gpa, "{\"data\":[{\"id\":\"gpt-5\"},{\"id\":\"\"},{},{\"id\":\"gpt-5-mini\"}]}");
    defer {
        for (models) |*m| m.deinit(gpa);
        gpa.free(models);
    }
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("gpt-5", models[0].id);
    try std.testing.expectEqualStrings("gpt-5-mini", models[1].id);
}

test "parseResponse strips the google models/ id prefix" {
    const gpa = std.testing.allocator;
    const models = try parseResponse(gpa, "{\"data\":[{\"id\":\"models/gemini-2.5-flash\"},{\"id\":\"models/\"}]}");
    defer {
        for (models) |*m| m.deinit(gpa);
        gpa.free(models);
    }
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("gemini-2.5-flash", models[0].id);
}

test "parseResponse returns an empty slice for an empty data array" {
    const gpa = std.testing.allocator;
    const models = try parseResponse(gpa, "{\"data\":[]}");
    defer for (models) |*m| m.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), models.len);
}

test "parseResponse rejects a non-object payload with InvalidModelsResponse" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidModelsResponse, parseResponse(gpa, "hello"));
    // `data` present but the wrong type.
    try std.testing.expectError(error.InvalidModelsResponse, parseResponse(gpa, "{\"data\":42}"));
}

test "listModels rejects an empty base_url with EmptyBaseUrl" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Returns before any I/O — the empty base_url is caught up front.
    try std.testing.expectError(error.EmptyBaseUrl, listModels(gpa, io, "", "test-key", .{}));
}
