//! Generic provider credential storage service.
//!
//! Owns the `auth.json` file format (platform config dir: `%APPDATA%\zay` on
//! Windows, `~/.config/zay` on POSIX — see `paths.platformConfigDir`) and the
//! OS keychain fallback. All providers — builtin, models.dev dynamic, and
//! user-defined config — use this module for API key storage.
//!
//! OpenAI Codex OAuth lives in `codex.zig` and imports this module for
//! persistence. The `openaiCodex` section of auth.json is owned here as
//! the `Credentials` type because it is part of the file format, not
//! OAuth business logic.

const std = @import("std");
const log = std.log.scoped(.auth);

const keyring = @import("keyring.zig");
const paths = @import("../paths.zig");
const os = @import("../os.zig");

const keyring_service = "Zay";

// ---------------------------------------------------------------------------
// Credentials (openaiCodex section of auth.json)
// ---------------------------------------------------------------------------

pub const Credentials = struct {
    access: []u8,
    refresh: []u8,
    account_id: []u8,
    expires: i64,

    pub fn deinit(self: *Credentials, gpa: std.mem.Allocator) void {
        @memset(self.access, 0);
        gpa.free(self.access);
        @memset(self.refresh, 0);
        gpa.free(self.refresh);
        gpa.free(self.account_id);
        self.* = undefined;
    }
};

const CredentialsJson = struct {
    access: []const u8,
    refresh: []const u8,
    accountId: []const u8,
    expires: i64,
};

// ---------------------------------------------------------------------------
// API Key Map
// ---------------------------------------------------------------------------

pub const ApiKeyMap = std.StringArrayHashMapUnmanaged([]u8);

pub fn freeApiKeyMap(gpa: std.mem.Allocator, map: *ApiKeyMap) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        @memset(entry.value_ptr.*, 0);
        gpa.free(entry.value_ptr.*);
    }
    map.deinit(gpa);
}

// ---------------------------------------------------------------------------
// Public API — Credentials
// ---------------------------------------------------------------------------

/// Read stored Codex credentials, or null when absent.
pub fn loadCredentials(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !?Credentials {
    const bytes = (try readBlob(gpa, io, home_dir)) orelse return null;
    defer gpa.free(bytes);
    return parseCredentials(gpa, bytes);
}

/// Persist Codex credentials, preserving any stored provider API keys.
pub fn saveCredentials(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, credentials: Credentials) !void {
    // Capture identity and payload in one read so a concurrent change or
    // transient keyring outage between read and write cannot clobber (#652, #697).
    var snapshot = try readBlobAndStat(gpa, io, home_dir);
    defer snapshot.deinit(gpa);
    var keys: ApiKeyMap = if (snapshot.bytes) |b| try parseApiKeys(gpa, b) else .empty;
    defer freeApiKeyMap(gpa, &keys);
    try writeAuthFileChecked(gpa, io, home_dir, credentials, &keys, snapshot.identity);
}

/// Remove Codex credentials, preserving any stored provider API keys.
/// If no API keys remain, deletes the entire auth blob.
pub fn removeCredentials(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !void {
    var snapshot = try readBlobAndStat(gpa, io, home_dir);
    defer snapshot.deinit(gpa);
    var keys: ApiKeyMap = if (snapshot.bytes) |b| try parseApiKeys(gpa, b) else .empty;
    defer freeApiKeyMap(gpa, &keys);
    if (apiKeysCount(&keys) > 0) {
        try writeAuthFileChecked(gpa, io, home_dir, null, &keys, snapshot.identity);
        return;
    }
    try deleteBlobChecked(gpa, io, home_dir, snapshot.identity);
}

// ---------------------------------------------------------------------------
// Public API — Provider API Keys
// ---------------------------------------------------------------------------

/// Read every stored provider API key. Returns an empty map when the auth
/// file is absent or carries no `apiKeys` section.
pub fn loadAllProviderApiKeys(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !ApiKeyMap {
    const bytes = (try readBlob(gpa, io, home_dir)) orelse return .empty;
    defer gpa.free(bytes);
    return parseApiKeys(gpa, bytes);
}

/// Read a single provider's stored API key, or null if none is stored.
pub fn loadProviderApiKey(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, label: []const u8) !?[]u8 {
    var map = try loadAllProviderApiKeys(gpa, io, home_dir);
    defer freeApiKeyMap(gpa, &map);
    const value = map.get(label) orelse return null;
    return try gpa.dupe(u8, value);
}

/// Upsert a provider API key, preserving Codex credentials and other keys.
pub fn saveProviderApiKey(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, label: []const u8, key: []const u8) !void {
    var snapshot = try readBlobAndStat(gpa, io, home_dir);
    defer snapshot.deinit(gpa);
    var keys: ApiKeyMap = if (snapshot.bytes) |b| try parseApiKeys(gpa, b) else .empty;
    defer freeApiKeyMap(gpa, &keys);
    if (keys.fetchOrderedRemove(label)) |old| {
        gpa.free(old.key);
        @memset(old.value, 0);
        gpa.free(old.value);
    }
    const owned_label = try gpa.dupe(u8, label);
    errdefer gpa.free(owned_label);
    const owned_key = try gpa.dupe(u8, key);
    errdefer gpa.free(owned_key);
    try keys.put(gpa, owned_label, owned_key);

    var creds: ?Credentials = if (snapshot.bytes) |b| try parseCredentials(gpa, b) else null;
    defer if (creds) |*c| c.deinit(gpa);
    try writeAuthFileChecked(gpa, io, home_dir, creds, &keys, snapshot.identity);
}

/// Remove a provider API key, preserving Codex credentials and other keys.
pub fn removeProviderApiKey(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, label: []const u8) !void {
    var snapshot = try readBlobAndStat(gpa, io, home_dir);
    defer snapshot.deinit(gpa);
    var keys: ApiKeyMap = if (snapshot.bytes) |b| try parseApiKeys(gpa, b) else .empty;
    defer freeApiKeyMap(gpa, &keys);
    if (keys.fetchOrderedRemove(label)) |old| {
        gpa.free(old.key);
        @memset(old.value, 0);
        gpa.free(old.value);
    }
    var creds: ?Credentials = if (snapshot.bytes) |b| try parseCredentials(gpa, b) else null;
    defer if (creds) |*c| c.deinit(gpa);
    try writeAuthFileChecked(gpa, io, home_dir, creds, &keys, snapshot.identity);
}

/// Remove auth.json keys that don't correspond to any known provider.
/// Keys matching `valid_names` (builtin labels + config provider names)
/// are kept; everything else is an orphan and gets removed.
/// Idempotent: running again after a prune removes nothing.
/// Returns the number of keys removed. When `removed_names` is non-null,
/// each removed key's name is appended there as a gpa-owned duplicate the
/// caller must free — a destructive prune is only diagnosable after the
/// fact by name, never by count alone.
pub fn pruneOrphanKeys(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    valid_names: []const []const u8,
    removed_names: ?*std.ArrayList([]const u8),
) !u32 {
    var snapshot = try readBlobAndStat(gpa, io, home_dir);
    defer snapshot.deinit(gpa);
    var keys: ApiKeyMap = if (snapshot.bytes) |b| try parseApiKeys(gpa, b) else .empty;
    defer freeApiKeyMap(gpa, &keys);

    var orphans: std.ArrayList([]const u8) = .empty;
    defer orphans.deinit(gpa);

    var it = keys.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        var found = false;
        for (valid_names) |valid| {
            if (std.mem.eql(u8, name, valid)) {
                found = true;
                break;
            }
        }
        if (!found) try orphans.append(gpa, name);
    }

    if (orphans.items.len == 0) return 0;

    for (orphans.items) |name| {
        // Report the name before the removal frees the map key it points into.
        if (removed_names) |list| {
            try list.append(gpa, try gpa.dupe(u8, name));
        }
        if (keys.fetchOrderedRemove(name)) |old| {
            gpa.free(old.key);
            @memset(old.value, 0);
            gpa.free(old.value);
        }
    }

    var creds: ?Credentials = if (snapshot.bytes) |b| try parseCredentials(gpa, b) else null;
    defer if (creds) |*c| c.deinit(gpa);
    try writeAuthFileChecked(gpa, io, home_dir, creds, &keys, snapshot.identity);

    return @intCast(orphans.items.len);
}

// ---------------------------------------------------------------------------
// Public API — Blob I/O (used by codex.zig for signOut)
// ---------------------------------------------------------------------------

pub fn authPath(gpa: std.mem.Allocator, home_dir: []const u8) ![]u8 {
    if (home_dir.len == 0) return error.HomeNotSet;
    // Same platform-aware base as the global config (SSoT): Windows ->
    // %APPDATA%\zay\auth.json, POSIX -> ~/.config/zay/auth.json.
    const base = try paths.platformConfigDir(gpa, home_dir);
    defer gpa.free(base);
    return std.fs.path.join(gpa, &.{ base, "auth.json" });
}

/// Read the serialized auth blob, preferring the keychain and falling back
/// to `auth.json`. Returns gpa-owned bytes, or null when neither has an entry.
pub fn readBlob(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !?[]u8 {
    var account_buf: [20]u8 = undefined;
    const account = keyringAccount(home_dir, &account_buf);
    if (keyring.load(gpa, keyring_service, account)) |maybe| {
        if (maybe) |bytes| return bytes;
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err != error.Unsupported) log.warn("keyring load failed ({s}); using auth.json", .{@errorName(err)});
    }
    return readBlobFile(gpa, io, home_dir);
}

/// Persist the blob: try the keychain, and on success drop the plaintext
/// file so the secret isn't left on disk. Falls back to auth.json when the
/// keychain is unavailable or rejects the blob — removing any keychain
/// entry first, because `readBlob` prefers the keychain and a stale entry
/// left behind by a previously-successful save would otherwise shadow the
/// fresh file forever.
pub fn writeBlob(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, bytes: []const u8) !void {
    return writeBlobImpl(gpa, io, home_dir, bytes, null);
}

/// Like `writeBlob`, but refuses the file fallback when the on-disk blob
/// changed since `expected` was captured (compare-before-write, #652).
fn writeBlobChecked(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, bytes: []const u8, expected: BlobIdentity) !void {
    return writeBlobImpl(gpa, io, home_dir, bytes, expected);
}

fn writeBlobImpl(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, bytes: []const u8, expected: ?BlobIdentity) !void {
    // Guard the keychain path too: a file changed since we read it means the
    // in-memory view is stale, so saving those bytes (and then removing that
    // file) would clobber the concurrent writer (#652).
    if (expected) |identity| try ensureBlobFileUnchanged(gpa, io, home_dir, identity, true);
    var account_buf: [20]u8 = undefined;
    const account = keyringAccount(home_dir, &account_buf);
    keyring.save(gpa, keyring_service, account, bytes) catch |err| {
        if (err != error.Unsupported) log.warn("keyring save failed ({s}); writing auth.json", .{@errorName(err)});
        // Best-effort: without this, a keychain save that succeeded earlier
        // but fails now leaves the OLD secret in the keychain while the new
        // one lands in auth.json — and readBlob keeps returning the stale
        // bytes. If the stale entry cannot be removed, FAIL the whole write:
        // the fresh file would be shadowed forever and the caller must
        // surface the error rather than believe the save succeeded (#652).
        _ = keyring.delete(gpa, keyring_service, account) catch |delete_err| blk: {
            if (delete_err != error.Unsupported) {
                log.warn("keyring stale entry delete failed ({s}); aborting file fallback", .{@errorName(delete_err)});
                return delete_err;
            }
            break :blk false;
        };
        return if (expected) |identity|
            // The keychain entry was just removed by the delete above, so the
            // keyring portion of the identity is self-inflicted; re-check only
            // the file to avoid a spurious AuthChangedOnDisk (#673).
            writeBlobFileChecked(gpa, io, home_dir, bytes, identity, false)
        else
            writeBlobFile(gpa, io, home_dir, bytes);
    };
    deleteBlobFile(gpa, io, home_dir) catch |err| {
        if (err != error.FileNotFound) {
            log.warn("auth.json cleanup failed ({s}); scrubbing file", .{@errorName(err)});
            writeBlobFile(gpa, io, home_dir, "{}") catch |scrub_err| {
                log.warn("auth.json scrub failed ({s})", .{@errorName(scrub_err)});
            };
        }
    };
}

/// Remove the blob from both the keychain and the plaintext file.
pub fn deleteBlob(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !void {
    return deleteBlobImpl(gpa, io, home_dir, null);
}

/// Like `deleteBlob`, but refuses when the on-disk blob changed since
/// `expected` was captured (#652).
fn deleteBlobChecked(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, expected: BlobIdentity) !void {
    return deleteBlobImpl(gpa, io, home_dir, expected);
}

fn deleteBlobImpl(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, expected: ?BlobIdentity) !void {
    // Check the file identity BEFORE touching the keychain: otherwise a
    // concurrent save that replaced the credentials (keychain updated, file
    // removed) would lose its fresh keychain entry and only then report
    // AuthChangedOnDisk (#652).
    if (expected) |identity| try ensureBlobFileUnchanged(gpa, io, home_dir, identity, true);
    var account_buf: [20]u8 = undefined;
    const account = keyringAccount(home_dir, &account_buf);
    _ = keyring.delete(gpa, keyring_service, account) catch |err| {
        if (err != error.Unsupported) log.warn("keyring delete failed ({s})", .{@errorName(err)});
    };
    return deleteBlobFile(gpa, io, home_dir);
}

// ---------------------------------------------------------------------------
// auth.json serialization
// ---------------------------------------------------------------------------

const AuthFile = struct {
    openaiCodex: ?CredentialsJson = null,
    /// Map of provider label/id -> API key. Parsed as a raw object because
    /// the keys are provider identifiers, not known field names.
    apiKeys: ?std.json.Value = null,
};

fn writeAuthFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    credentials: ?Credentials,
    api_keys: *const ApiKeyMap,
) !void {
    return writeAuthFileImpl(gpa, io, home_dir, credentials, api_keys, null);
}

/// Like `writeAuthFile`, but guards the file write against a concurrent change
/// since `expected` was captured (#652).
fn writeAuthFileChecked(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    credentials: ?Credentials,
    api_keys: *const ApiKeyMap,
    expected: BlobIdentity,
) !void {
    return writeAuthFileImpl(gpa, io, home_dir, credentials, api_keys, expected);
}

fn writeAuthFileImpl(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    credentials: ?Credentials,
    api_keys: *const ApiKeyMap,
    expected: ?BlobIdentity,
) !void {
    var payload: std.Io.Writer.Allocating = .init(gpa);
    defer payload.deinit();
    try payload.writer.writeByte('{');
    var wrote_any = false;
    if (credentials) |value| {
        try writeAuthKey(&payload.writer, "openaiCodex", &wrote_any);
        try writeCredentialsJson(&payload.writer, &value);
    }
    if (apiKeysCount(api_keys) > 0) {
        try writeAuthKey(&payload.writer, "apiKeys", &wrote_any);
        try writeApiKeys(&payload.writer, api_keys);
    }
    try payload.writer.writeAll("}\n");
    if (expected) |identity|
        return writeBlobChecked(gpa, io, home_dir, payload.written(), identity)
    else
        return writeBlob(gpa, io, home_dir, payload.written());
}

fn writeCredentialsJson(writer: *std.Io.Writer, credentials: *const Credentials) !void {
    try writer.writeByte('{');
    try writer.writeAll("\"access\":");
    try std.json.Stringify.value(credentials.access, .{}, writer);
    try writer.writeAll(",\"refresh\":");
    try std.json.Stringify.value(credentials.refresh, .{}, writer);
    try writer.writeAll(",\"expires\":");
    try std.json.Stringify.value(credentials.expires, .{}, writer);
    try writer.writeAll(",\"accountId\":");
    try std.json.Stringify.value(credentials.account_id, .{}, writer);
    try writer.writeByte('}');
}

fn writeApiKeys(writer: *std.Io.Writer, api_keys: *const ApiKeyMap) !void {
    try writer.writeByte('{');
    var wrote_any = false;
    var it = api_keys.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.len == 0) continue;
        if (wrote_any) try writer.writeByte(',');
        try std.json.Stringify.value(entry.key_ptr.*, .{}, writer);
        try writer.writeByte(':');
        try std.json.Stringify.value(entry.value_ptr.*, .{}, writer);
        wrote_any = true;
    }
    try writer.writeByte('}');
}

fn writeAuthKey(writer: *std.Io.Writer, name: []const u8, wrote_any: *bool) !void {
    if (wrote_any.*) try writer.writeByte(',');
    try std.json.Stringify.value(name, .{}, writer);
    try writer.writeByte(':');
    wrote_any.* = true;
}

fn apiKeysCount(api_keys: *const ApiKeyMap) usize {
    var count: usize = 0;
    var it = api_keys.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.len > 0) count += 1;
    }
    return count;
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

fn parseCredentials(gpa: std.mem.Allocator, bytes: []const u8) !?Credentials {
    const parsed = std.json.parseFromSlice(AuthFile, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidCredentials;
    defer {
        if (parsed.value.openaiCodex) |provider| {
            std.crypto.secureZero(u8, @constCast(provider.access));
            std.crypto.secureZero(u8, @constCast(provider.refresh));
        }
        if (parsed.value.apiKeys) |keys_val| {
            if (keys_val == .object) {
                var it = keys_val.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* == .string) {
                        std.crypto.secureZero(u8, @constCast(entry.value_ptr.*.string));
                    }
                }
            }
        }
        parsed.deinit();
    }
    const provider = parsed.value.openaiCodex orelse return null;
    // The codex client sends `accountId` as the `chatgpt-account-id` header
    // on every request and websocket frame; a blob without it is corrupt,
    // not merely anonymous. Reject it here (the deserializer had no
    // emptiness check) so an empty identity can never reach Client.init —
    // which now fails closed with error.MissingAccountId as its second
    // gate (#441).
    if (provider.accountId.len == 0) return error.InvalidCredentials;
    // Zeroize and free every already-allocated secret if a later dupe fails
    // (OOM), mirroring `parseTokenResponse`'s errdefer pattern (#652).
    const access = try gpa.dupe(u8, provider.access);
    errdefer {
        @memset(access, 0);
        gpa.free(access);
    }
    const refresh = try gpa.dupe(u8, provider.refresh);
    errdefer {
        @memset(refresh, 0);
        gpa.free(refresh);
    }
    const account_id = try gpa.dupe(u8, provider.accountId);
    errdefer {
        @memset(account_id, 0);
        gpa.free(account_id);
    }
    return .{
        .access = access,
        .refresh = refresh,
        .account_id = account_id,
        .expires = provider.expires,
    };
}

fn parseApiKeys(gpa: std.mem.Allocator, bytes: []const u8) !ApiKeyMap {
    const parsed = std.json.parseFromSlice(AuthFile, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidCredentials;
    defer parsed.deinit();
    var map: ApiKeyMap = .empty;
    errdefer freeApiKeyMap(gpa, &map);
    const keys_value = parsed.value.apiKeys orelse return map;
    if (keys_value != .object) return map;
    var it = keys_value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;
        if (entry.value_ptr.*.string.len == 0) continue;
        const owned_label = try gpa.dupe(u8, entry.key_ptr.*);
        errdefer gpa.free(owned_label);
        const owned_key = try gpa.dupe(u8, entry.value_ptr.*.string);
        errdefer gpa.free(owned_key);
        try map.put(gpa, owned_label, owned_key);
    }
    return map;
}

// ---------------------------------------------------------------------------
// Blob file I/O
// ---------------------------------------------------------------------------

fn keyringAccount(home_dir: []const u8, buf: *[20]u8) []const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(home_dir, &digest, .{});
    const hex = "0123456789abcdef";
    @memcpy(buf[0..4], "cli|");
    for (digest[0..8], 0..) |byte, i| {
        buf[4 + i * 2] = hex[byte >> 4];
        buf[4 + i * 2 + 1] = hex[byte & 0x0f];
    }
    return buf[0..20];
}

fn readBlobFile(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !?[]u8 {
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > 32 * 1024) return error.FileTooBig;
    const bytes = try gpa.alloc(u8, @intCast(stat.size));
    errdefer gpa.free(bytes);
    var reader = file.reader(io, &.{});
    try reader.interface.readSliceAll(bytes);
    return bytes;
}

/// Identity of the auth blob (both `auth.json` and the OS keychain entry) at
/// one instant, for the compare-before-write guard. `mtime_ns` is null when
/// `auth.json` does not exist. Mirrors `config/parse.zig::ConfigFileIdentity`
/// (#652, #673).
const BlobIdentity = struct {
    mtime_ns: ?i96,
    size: u64 = 0,
    content_hash: u64 = 0,
    keyring_present: bool = false,
    keyring_len: usize = 0,
    keyring_hash: u64 = 0,
};

const KeyringIdentity = struct {
    present: bool = false,
    len: usize = 0,
    hash: u64 = 0,
};

const BlobSnapshot = struct {
    bytes: ?[]u8,
    identity: BlobIdentity,

    fn deinit(self: *BlobSnapshot, gpa: std.mem.Allocator) void {
        if (self.bytes) |b| {
            std.crypto.secureZero(u8, b);
            gpa.free(b);
        }
        self.* = undefined;
    }
};

fn loadKeyringBlob(gpa: std.mem.Allocator, home_dir: []const u8) !struct { bytes: ?[]u8, identity: KeyringIdentity } {
    var account_buf: [20]u8 = undefined;
    const account = keyringAccount(home_dir, &account_buf);
    if (keyring.load(gpa, keyring_service, account)) |maybe| {
        if (maybe) |bytes| {
            return .{
                .bytes = bytes,
                .identity = .{
                    .present = true,
                    .len = bytes.len,
                    .hash = std.hash.Wyhash.hash(0, bytes),
                },
            };
        }
        return .{ .bytes = null, .identity = .{} };
    } else |err| switch (err) {
        error.Unsupported => return .{ .bytes = null, .identity = .{} },
        error.OutOfMemory => return error.OutOfMemory,
        error.Backend, error.InvalidUtf8 => {
            // Distinguish a keyring read failure from "keychain absent": treating
            // a locked keychain or transient IPC error as absent causes the CAS
            // guard to misreport AuthChangedOnDisk or risk clobbering (#697).
            log.warn("keyring stat load failed ({s}); keychain unavailable for CAS", .{@errorName(err)});
            return error.KeyringUnavailable;
        },
    }
}

fn statKeyring(gpa: std.mem.Allocator, home_dir: []const u8) !KeyringIdentity {
    const loaded = try loadKeyringBlob(gpa, home_dir);
    if (loaded.bytes) |bytes| {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    return loaded.identity;
}

fn statFileIdentity(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, kr: KeyringIdentity) !BlobIdentity {
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    var file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{
            .mtime_ns = null,
            .keyring_present = kr.present,
            .keyring_len = kr.len,
            .keyring_hash = kr.hash,
        },
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    var hasher = std.hash.Wyhash.init(0);
    var buf: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(io, &buf, offset) catch break;
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
        if (n < buf.len) break;
    }
    return .{
        .mtime_ns = stat.mtime.nanoseconds,
        .size = stat.size,
        .content_hash = hasher.final(),
        .keyring_present = kr.present,
        .keyring_len = kr.len,
        .keyring_hash = kr.hash,
    };
}

fn readBlobAndStat(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !BlobSnapshot {
    const loaded = try loadKeyringBlob(gpa, home_dir);
    errdefer if (loaded.bytes) |b| {
        std.crypto.secureZero(u8, b);
        gpa.free(b);
    };
    if (loaded.bytes != null) {
        const identity = try statFileIdentity(gpa, io, home_dir, loaded.identity);
        return .{ .bytes = loaded.bytes, .identity = identity };
    }

    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    var file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{
            .bytes = null,
            .identity = .{ .mtime_ns = null },
        },
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > 32 * 1024) return error.FileTooBig;
    const bytes = try gpa.alloc(u8, @intCast(stat.size));
    errdefer {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    var reader = file.reader(io, &.{});
    try reader.interface.readSliceAll(bytes);
    return .{
        .bytes = bytes,
        .identity = .{
            .mtime_ns = stat.mtime.nanoseconds,
            .size = stat.size,
            .content_hash = std.hash.Wyhash.hash(0, bytes),
        },
    };
}

fn statBlobFile(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !BlobIdentity {
    return statBlobFileImpl(gpa, io, home_dir, true);
}

fn statBlobFileImpl(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, check_keyring: bool) !BlobIdentity {
    const kr: KeyringIdentity = if (check_keyring)
        try statKeyring(gpa, home_dir)
    else
        .{};
    return statFileIdentity(gpa, io, home_dir, kr);
}

/// Process-wide counter giving every auth write a distinct temp name, even
/// two writes in the same clock tick or two threads racing on one file.
/// Mirrors `config/parse.zig::writeConfigFile`, which solved the same
/// collision after a fixed `<path>.tmp` name caused a failed rename.
var blob_write_serial: std.atomic.Value(u64) = .init(0);

/// `<path>.<wallclock_ns>.<serial>.tmp` — the unique temporary sibling the
/// atomic write renames over the destination. Pure so the same-tick
/// collision guarantee (the serial counter) is testable in isolation.
fn blobTempPath(gpa: std.mem.Allocator, path: []const u8, wallclock_ns: i96, serial: u64) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}.{d}.{d}.tmp", .{ path, wallclock_ns, serial });
}

fn writeBlobFile(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, bytes: []const u8) !void {
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const dirname = std.fs.path.dirname(path) orelse return error.InvalidPath;
    try std.Io.Dir.createDirPath(.cwd(), io, dirname);

    // Atomic temp + rename: on keyring-less platforms (Linux/BSD) this file
    // is the ONLY credential store, so a crash mid-write must never destroy
    // every stored credential. The payload goes to a per-writer unique
    // temporary sibling, is synced, and is then renamed over the
    // destination. The temp name embeds the wall clock and a process-wide
    // counter because a fixed `<path>.tmp` was a collision point for two
    // concurrent writers. The file is synced before the rename so a crash
    // cannot leave the rename durable while its data blocks are not;
    // std.Io exposes no directory sync, so the rename's own durability
    // stays filesystem-dependent. A failed write unlinks its temp file; a
    // failed unlink (an antivirus hold on Windows) is swallowed so it
    // cannot mask the write error, and may leave a stale `.tmp` behind.
    const tmp_path = try blobTempPath(
        gpa,
        path,
        std.Io.Clock.now(.real, io).toNanoseconds(),
        blob_write_serial.fetchAdd(1, .monotonic),
    );
    defer gpa.free(tmp_path);
    errdefer std.Io.Dir.deleteFile(.cwd(), io, tmp_path) catch {};

    {
        // The blob is plaintext provider API keys: write owner-only — 0600
        // survives any umask, unlike the 0o666 default. With rename-based
        // saves every write creates a fresh file, so narrowing a wider mode
        // an older build left behind is now implicit (the rename replaces
        // the file wholesale); the explicit setPermissions still guarantees
        // 0600 when the create would honor a laxer umask. Fails closed: a
        // file that cannot be narrowed is not written. Windows keeps its
        // attribute-based default (the keyring is native there).
        const file_permissions: std.Io.File.Permissions = if (os.is_windows)
            .default_file
        else
            .fromMode(0o600);
        var file = try std.Io.Dir.createFile(.cwd(), io, tmp_path, .{
            .truncate = true,
            .permissions = file_permissions,
        });
        defer file.close(io);
        if (!os.is_windows) try file.setPermissions(io, file_permissions);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
        // Data before name: make the payload durable before the rename can
        // publish it.
        try file.sync(io);
    }

    try std.Io.Dir.rename(.cwd(), tmp_path, .cwd(), path, io);
}

/// Compare the current on-disk blob identity against `expected`, then write.
/// A mismatch means a concurrent writer changed the blob between our read and
/// this write; refuse (the caller surfaces `error.AuthChangedOnDisk`) instead
/// of silently clobbering the other writer's keys/tokens (#652).
fn ensureBlobFileUnchanged(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, expected: BlobIdentity, check_keyring: bool) !void {
    const current = try statBlobFileImpl(gpa, io, home_dir, check_keyring);
    // The keyring portion is comparable only when the caller did not itself
    // mutate the keychain: the file-fallback path deletes a stale entry first,
    // so a keyring difference there is self-inflicted, not a concurrent write.
    const keyring_changed = check_keyring and (current.keyring_present != expected.keyring_present or
        current.keyring_len != expected.keyring_len or
        current.keyring_hash != expected.keyring_hash);
    if (current.mtime_ns != expected.mtime_ns or
        current.size != expected.size or
        current.content_hash != expected.content_hash or
        keyring_changed)
    {
        return error.AuthChangedOnDisk;
    }
}

fn writeBlobFileChecked(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8, bytes: []const u8, expected: BlobIdentity, check_keyring: bool) !void {
    try ensureBlobFileUnchanged(gpa, io, home_dir, expected, check_keyring);
    return writeBlobFile(gpa, io, home_dir, bytes);
}

fn deleteBlobFile(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !void {
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    std.Io.Dir.deleteFile(.cwd(), io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "auth file parser loads openai codex credentials" {
    const gpa = std.testing.allocator;
    const loaded = try parseCredentials(gpa, "{\"openaiCodex\":{\"access\":\"a\",\"refresh\":\"r\",\"expires\":12,\"accountId\":\"acct\"}}");
    var credentials = loaded.?;
    defer credentials.deinit(gpa);
    try std.testing.expectEqualStrings("a", credentials.access);
    try std.testing.expectEqualStrings("r", credentials.refresh);
    try std.testing.expectEqualStrings("acct", credentials.account_id);
    try std.testing.expectEqual(@as(i64, 12), credentials.expires);
}

test "auth file parser still reads codex creds alongside apiKeys" {
    const gpa = std.testing.allocator;
    const loaded = try parseCredentials(gpa, "{\"openaiCodex\":{\"access\":\"a\",\"refresh\":\"r\",\"expires\":12,\"accountId\":\"acct\"},\"apiKeys\":{\"cerebras\":\"csk\"}}");
    var credentials = loaded.?;
    defer credentials.deinit(gpa);
    try std.testing.expectEqualStrings("a", credentials.access);
}

test "parseApiKeys reads keys and skips empty/non-string entries" {
    const gpa = std.testing.allocator;
    var map = try parseApiKeys(gpa, "{\"apiKeys\":{\"cerebras\":\"csk\",\"openrouter\":\"\",\"nvidia_nim\":42,\"huggingface\":\"hf\"}}");
    defer freeApiKeyMap(gpa, &map);
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqualStrings("csk", map.get("cerebras").?);
    try std.testing.expectEqualStrings("hf", map.get("huggingface").?);
    try std.testing.expectEqual(@as(?[]u8, null), map.get("openrouter"));
}

test "parseApiKeys returns empty map when section absent" {
    const gpa = std.testing.allocator;
    var map = try parseApiKeys(gpa, "{\"openaiCodex\":{\"access\":\"a\",\"refresh\":\"r\",\"expires\":1,\"accountId\":\"x\"}}");
    defer freeApiKeyMap(gpa, &map);
    try std.testing.expectEqual(@as(usize, 0), map.count());
}

test "parseCredentials returns InvalidCredentials on malformed json" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentials, parseCredentials(gpa, "{invalid json"));
}

test "parseCredentials rejects a blob whose accountId is empty" {
    const gpa = std.testing.allocator;
    // The deserializer had no emptiness check, so a corrupt blob loaded as
    // credentials with an empty identity; the codex client asserts non-empty
    // (a ReleaseFast no-op). Both gates now fail closed (#441).
    try std.testing.expectError(error.InvalidCredentials, parseCredentials(gpa, "{\"openaiCodex\":{\"access\":\"a\",\"refresh\":\"r\",\"expires\":12,\"accountId\":\"\"}}"));
}

test "parseApiKeys returns InvalidCredentials on malformed json" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentials, parseApiKeys(gpa, "{invalid json"));
}

test "writeApiKeys serializes non-empty entries as a json object" {
    const gpa = std.testing.allocator;
    var map: ApiKeyMap = .empty;
    defer freeApiKeyMap(gpa, &map);
    try map.put(gpa, try gpa.dupe(u8, "cerebras"), try gpa.dupe(u8, "csk"));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeApiKeys(&out.writer, &map);
    try std.testing.expectEqualStrings("{\"cerebras\":\"csk\"}", out.written());
}

test "saveProviderApiKey and removeProviderApiKey round-trip" {
    const gpa = std.testing.allocator;
    const home_dir = "/tmp/zay-auth-test";
    defer deleteBlob(gpa, std.testing.io, home_dir) catch {};

    try saveProviderApiKey(gpa, std.testing.io, home_dir, "cerebras", "csk-123");
    const loaded = try loadProviderApiKey(gpa, std.testing.io, home_dir, "cerebras");
    try std.testing.expectEqualStrings("csk-123", loaded.?);
    gpa.free(loaded.?);

    try removeProviderApiKey(gpa, std.testing.io, home_dir, "cerebras");
    const after = try loadProviderApiKey(gpa, std.testing.io, home_dir, "cerebras");
    try std.testing.expect(after == null);
}

test "writeBlobFileChecked refuses a write that races a concurrent change" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-checked-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    // Seed a blob and capture its identity (the "read" side).
    try writeBlobFile(gpa, io, home_dir, "{\"apiKeys\":{\"a\":\"1\"}}");
    const identity = try statBlobFile(gpa, io, home_dir);

    // A concurrent writer changes the file after our read.
    try writeBlobFile(gpa, io, home_dir, "{\"apiKeys\":{\"b\":\"2\"}}");

    // Our stale write must be refused, not clobber the concurrent change (#652).
    try std.testing.expectError(error.AuthChangedOnDisk, writeBlobFileChecked(gpa, io, home_dir, "{\"apiKeys\":{\"c\":\"3\"}}", identity, true));

    // The concurrent writer's value survives.
    const loaded = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expect(std.mem.indexOf(u8, loaded, "\"b\":\"2\"") != null);

    // A matching identity writes normally.
    const fresh = try statBlobFile(gpa, io, home_dir);
    try writeBlobFileChecked(gpa, io, home_dir, "{\"apiKeys\":{\"d\":\"4\"}}", fresh, true);
    const after = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"d\":\"4\"") != null);
}

test "freeApiKeyMap frees empty map without error" {
    // Arrange
    const gpa = std.testing.allocator;
    var map: ApiKeyMap = .empty;

    // Act & Assert
    // freeApiKeyMap must complete without error and leak detector verifies deallocation.
    freeApiKeyMap(gpa, &map);
}

test "freeApiKeyMap frees key and value memory for populated map" {
    // Arrange
    const gpa = std.testing.allocator;
    var map: ApiKeyMap = .empty;
    try map.put(gpa, try gpa.dupe(u8, "cerebras"), try gpa.dupe(u8, "csk-key"));
    try map.put(gpa, try gpa.dupe(u8, "openai"), try gpa.dupe(u8, "sk-key"));
    try std.testing.expectEqual(@as(usize, 2), map.count());

    // Act & Assert
    // freeApiKeyMap must free all duped keys, values, and hashmap storage without leaks.
    freeApiKeyMap(gpa, &map);
}

test "loadCredentials returns null when auth blob is absent" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-load-credentials-absent-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try deleteBlob(gpa, io, home_dir);

    // Act
    const result = try loadCredentials(gpa, io, home_dir);

    // Assert
    try std.testing.expect(result == null);
}

test "loadCredentials parses valid credentials from saved file" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-load-credentials-valid-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    var creds_to_save: Credentials = .{
        .access = try gpa.dupe(u8, "access-token-123"),
        .refresh = try gpa.dupe(u8, "refresh-token-456"),
        .account_id = try gpa.dupe(u8, "acct-789"),
        .expires = 1700000000,
    };
    defer creds_to_save.deinit(gpa);

    try saveCredentials(gpa, io, home_dir, creds_to_save);

    // Act
    const loaded = try loadCredentials(gpa, io, home_dir);

    // Assert
    try std.testing.expect(loaded != null);
    var credentials = loaded.?;
    defer credentials.deinit(gpa);

    try std.testing.expectEqualStrings("access-token-123", credentials.access);
    try std.testing.expectEqualStrings("refresh-token-456", credentials.refresh);
    try std.testing.expectEqualStrings("acct-789", credentials.account_id);
    try std.testing.expectEqual(@as(i64, 1700000000), credentials.expires);
}

test "loadCredentials returns null when auth blob contains no openaiCodex section" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-load-credentials-no-codex-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try saveProviderApiKey(gpa, io, home_dir, "cerebras", "csk-123");

    // Act
    const loaded = try loadCredentials(gpa, io, home_dir);

    // Assert
    try std.testing.expect(loaded == null);
}

test "loadCredentials propagates InvalidCredentials error on malformed JSON" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-load-credentials-malformed-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try writeBlob(gpa, io, home_dir, "{invalid json content");

    // Act & Assert
    try std.testing.expectError(error.InvalidCredentials, loadCredentials(gpa, io, home_dir));
}

test "writeBlob falls back to auth.json when keyring is unsupported" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-fallback-test";
    defer deleteBlob(gpa, io, home_dir) catch {};
    // An unavailable keychain (Unsupported) is not a stale-entry hazard, so the
    // file fallback proceeds.
    keyring.forced_error = error.Unsupported;
    defer keyring.forced_error = null;

    const secret_payload = "{\"apiKeys\":{\"openrouter\":\"or-key-12345\"}}";

    // Act
    try writeBlob(gpa, io, home_dir, secret_payload);

    // Assert
    const loaded = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expectEqualStrings(secret_payload, loaded);

    // Verify plaintext fallback file auth.json exists when keyring falls back to file
    const file_bytes = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(file_bytes);
    try std.testing.expectEqualStrings(secret_payload, file_bytes);
}

test "writeBlob handles large payload triggering keyring error and falls back to auth.json" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-large-payload-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    // Generate a payload exceeding 2560 bytes (Windows keyring max blob size limit)
    // and force an unsupported backend so the fallback is deterministic on
    // OSes whose keychain would accept 3000 bytes.
    keyring.forced_error = error.Unsupported;
    defer keyring.forced_error = null;
    const large_payload = try gpa.alloc(u8, 3000);
    defer gpa.free(large_payload);
    @memset(large_payload, 'a');

    // Act
    try writeBlob(gpa, io, home_dir, large_payload);

    // Assert
    const loaded = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expectEqualSlices(u8, large_payload, loaded);
}

test "writeBlob fails closed when keyring save and stale-entry delete both fail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-delete-fail-test";
    defer deleteBlob(gpa, io, home_dir) catch {};
    // Both the save and the stale-entry delete fail: a leftover keychain entry
    // could shadow the fresh file forever, so the write must fail closed (#652).
    keyring.forced_error = error.Backend;
    defer keyring.forced_error = null;

    try std.testing.expectError(error.Backend, writeBlob(gpa, io, home_dir, "{\"apiKeys\":{\"x\":\"y\"}}"));
    // No file was written.
    const file_bytes = try readBlobFile(gpa, io, home_dir);
    try std.testing.expect(file_bytes == null);
}

/// Count leftover `*.tmp` files in the auth config directory. The atomic
/// write must clean up after itself on every path — the errdefer unlinks
/// the temp on failure, and the rename consumes it on success.
fn countTempLitter(gpa: std.mem.Allocator, io: std.Io, home_dir: []const u8) !usize {
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const dirname = std.fs.path.dirname(path) orelse return error.InvalidPath;
    var dir = try std.Io.Dir.openDir(.cwd(), io, dirname, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".tmp")) count += 1;
    }
    return count;
}

test "blob temp names never collide for two writes in the same clock tick" {
    const gpa = std.testing.allocator;
    const path = "/tmp/h/.config/zay/auth.json";
    // Identical wall-clock timestamps (the same tick) with consecutive
    // serials produce distinct temp names — the process-wide counter, not
    // the clock, carries uniqueness.
    const first = try blobTempPath(gpa, path, 1_700_000_000_000_000_000, 0);
    defer gpa.free(first);
    const second = try blobTempPath(gpa, path, 1_700_000_000_000_000_000, 1);
    defer gpa.free(second);
    try std.testing.expect(std.mem.startsWith(u8, first, path));
    try std.testing.expect(std.mem.startsWith(u8, second, path));
    try std.testing.expect(std.mem.endsWith(u8, first, ".tmp"));
    try std.testing.expect(std.mem.endsWith(u8, second, ".tmp"));
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "writeBlobFile leaves no temp litter behind and overwrites atomically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-litter-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    // Two sequential writes exercise the rename-overwrite path; each rename
    // consumes its temp file, so none may survive either write.
    try writeBlobFile(gpa, io, home_dir, "{\"apiKeys\":{}}");
    try writeBlobFile(gpa, io, home_dir, "{\"apiKeys\":{\"openrouter\":\"or-key\"}}");

    const loaded = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expectEqualStrings("{\"apiKeys\":{\"openrouter\":\"or-key\"}}", loaded);
    try std.testing.expectEqual(@as(usize, 0), try countTempLitter(gpa, io, home_dir));
}

test "writeBlobFile failure leaves the previous blob intact with no temp litter" {
    if (os.is_windows) return error.SkipZigTest; // chmod-based failure injection is POSIX-only
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-fail-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try writeBlobFile(gpa, io, home_dir, "previous");

    // Inject the failure at the filesystem level: a read-only config dir
    // makes the temp-file create fail before anything is touched, while the
    // previous blob stays in place.
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const dirname = std.fs.path.dirname(path) orelse return error.InvalidPath;
    {
        // `.iterate = true` matters beyond listing here: without it, POSIX
        // openDir opens an O_PATH handle and `setPermissions` (fchmod on
        // that handle) fails with EBADF.
        var dir = try std.Io.Dir.openDir(.cwd(), io, dirname, .{ .iterate = true });
        defer dir.close(io);
        try dir.setPermissions(io, .fromMode(0o500));
        defer {
            // Restore before the outer `defer deleteBlob` runs, or its
            // unlink would also fail on the read-only directory.
            dir.setPermissions(io, .fromMode(0o700)) catch {};
        }

        try std.testing.expectError(error.AccessDenied, writeBlobFile(gpa, io, home_dir, "fresh"));
    }

    // The previous blob is untouched and the failed attempt left no `.tmp`.
    const loaded = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expectEqualStrings("previous", loaded);
    try std.testing.expectEqual(@as(usize, 0), try countTempLitter(gpa, io, home_dir));
}

test "writeBlob removes a stale keychain entry when the save fails and the file wins" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-stale-keyring-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    var account_buf: [20]u8 = undefined;
    const account = keyringAccount(home_dir, &account_buf);

    // Stage the bug's precondition on a real keychain: a successful save
    // leaves an entry that `readBlob` prefers over auth.json. Skips on
    // keyring-less platforms (Linux/BSD), where the file is authoritative
    // and the scenario is unreachable.
    keyring.save(gpa, keyring_service, account, "stale-blob") catch |err| switch (err) {
        error.Unsupported, error.Backend => return error.SkipZigTest,
        else => return err,
    };
    defer _ = keyring.delete(gpa, keyring_service, account) catch {};

    // Now the follow-up save fails while load/delete stay on the real
    // backend — exactly the "saved fine yesterday, fails today" sequence.
    keyring.forced_save_error = error.Backend;
    defer keyring.forced_save_error = null;

    const fresh_payload = "{\"apiKeys\":{\"openrouter\":\"or-key-fresh\"}}";
    try writeBlob(gpa, io, home_dir, fresh_payload);

    // readBlob must return the FILE bytes: the fallback removed the stale
    // keychain entry, so it can no longer shadow the fresh blob (#442).
    const loaded = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(loaded);
    try std.testing.expectEqualStrings(fresh_payload, loaded);
}

test "writeBlob keeps auth.json owner-only regardless of umask" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-writeblob-perms-test";
    defer deleteBlob(gpa, io, home_dir) catch {};
    // Force the plaintext fallback: on keyring-less platforms this file is
    // the only credential store, so its mode is the whole point of the test.
    keyring.forced_error = error.Unsupported;
    defer keyring.forced_error = null;

    // Act
    try writeBlob(gpa, io, home_dir, "{\"apiKeys\":{\"openrouter\":\"or-key\"}}");

    // Assert: freshly written auth.json is owner-only (survives any umask).
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const stat = try std.Io.Dir.statFile(.cwd(), io, path, .{});
    if (os.tag != .windows) {
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    // A file created wide by an older build (umask-derived 0644) is narrowed
    // on the next save instead of staying readable by group and other. The
    // rename-based write makes this implicit — every save creates a fresh
    // 0600 file — where the old in-place truncate kept the old mode.
    if (os.tag != .windows) {
        var wide = try std.Io.Dir.createFile(.cwd(), io, path, .{ .truncate = true });
        defer wide.close(io);
        try wide.setPermissions(io, .fromMode(0o666));
        try writeBlob(gpa, io, home_dir, "{\"apiKeys\":{}}");
        const narrowed = try std.Io.Dir.statFile(.cwd(), io, path, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(narrowed.permissions.toMode() & 0o777)));
    }
}

test "deleteBlob handles keyring delete failure and removes auth.json file" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-deleteblob-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    const payload = "{\"apiKeys\":{\"test\":\"key\"}}";
    try writeBlobFile(gpa, io, home_dir, payload);

    const initial = (try readBlobFile(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(initial);
    try std.testing.expectEqualStrings(payload, initial);

    // Act
    try deleteBlob(gpa, io, home_dir);

    // Assert
    const after = try readBlobFile(gpa, io, home_dir);
    try std.testing.expect(after == null);
}

test "pruneOrphanKeys removes unknown provider keys while keeping valid ones and codex credentials" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-prune-test-1";
    defer deleteBlob(gpa, io, home_dir) catch {};

    const creds = Credentials{
        .access = try gpa.dupe(u8, "access_token"),
        .refresh = try gpa.dupe(u8, "refresh_token"),
        .account_id = try gpa.dupe(u8, "account_123"),
        .expires = 123456789,
    };
    var creds_copy = creds;
    defer creds_copy.deinit(gpa);
    try saveCredentials(gpa, io, home_dir, creds);

    try saveProviderApiKey(gpa, io, home_dir, "cerebras", "csk-valid");
    try saveProviderApiKey(gpa, io, home_dir, "openai", "sk-valid");
    try saveProviderApiKey(gpa, io, home_dir, "deprecated_provider", "key-orphan-1");
    try saveProviderApiKey(gpa, io, home_dir, "old_custom", "key-orphan-2");

    const valid_names = [_][]const u8{ "cerebras", "openai", "anthropic" };

    // Act
    var removed_names: std.ArrayList([]const u8) = .empty;
    defer {
        for (removed_names.items) |name| gpa.free(name);
        removed_names.deinit(gpa);
    }
    const removed_count = try pruneOrphanKeys(gpa, io, home_dir, &valid_names, &removed_names);

    // Assert
    try std.testing.expectEqual(@as(u32, 2), removed_count);
    try std.testing.expectEqual(@as(usize, 2), removed_names.items.len);
    // A destructive prune reports which keys went, by name, order-free.
    try std.testing.expect(std.mem.eql(u8, removed_names.items[0], "deprecated_provider") or
        std.mem.eql(u8, removed_names.items[0], "old_custom"));
    try std.testing.expect(std.mem.eql(u8, removed_names.items[1], "deprecated_provider") or
        std.mem.eql(u8, removed_names.items[1], "old_custom"));
    try std.testing.expect(!std.mem.eql(u8, removed_names.items[0], removed_names.items[1]));

    const cerebras_key = try loadProviderApiKey(gpa, io, home_dir, "cerebras");
    defer if (cerebras_key) |k| gpa.free(k);
    try std.testing.expectEqualStrings("csk-valid", cerebras_key.?);

    const openai_key = try loadProviderApiKey(gpa, io, home_dir, "openai");
    defer if (openai_key) |k| gpa.free(k);
    try std.testing.expectEqualStrings("sk-valid", openai_key.?);

    const orphan1 = try loadProviderApiKey(gpa, io, home_dir, "deprecated_provider");
    try std.testing.expect(orphan1 == null);

    const orphan2 = try loadProviderApiKey(gpa, io, home_dir, "old_custom");
    try std.testing.expect(orphan2 == null);

    var loaded_creds = (try loadCredentials(gpa, io, home_dir)).?;
    defer loaded_creds.deinit(gpa);
    try std.testing.expectEqualStrings("access_token", loaded_creds.access);
    try std.testing.expectEqualStrings("refresh_token", loaded_creds.refresh);
    try std.testing.expectEqualStrings("account_123", loaded_creds.account_id);
    try std.testing.expectEqual(@as(i64, 123456789), loaded_creds.expires);
}

test "pruneOrphanKeys returns zero when no orphan keys exist" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-prune-test-2";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try saveProviderApiKey(gpa, io, home_dir, "cerebras", "csk-1");
    try saveProviderApiKey(gpa, io, home_dir, "openai", "sk-2");

    const valid_names = [_][]const u8{ "cerebras", "openai", "anthropic" };

    // Act
    const removed_count = try pruneOrphanKeys(gpa, io, home_dir, &valid_names, null);

    // Assert
    try std.testing.expectEqual(@as(u32, 0), removed_count);

    const cerebras_key = try loadProviderApiKey(gpa, io, home_dir, "cerebras");
    defer if (cerebras_key) |k| gpa.free(k);
    try std.testing.expectEqualStrings("csk-1", cerebras_key.?);

    const openai_key = try loadProviderApiKey(gpa, io, home_dir, "openai");
    defer if (openai_key) |k| gpa.free(k);
    try std.testing.expectEqualStrings("sk-2", openai_key.?);
}

test "pruneOrphanKeys returns zero when no provider keys are stored" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-prune-test-3";
    defer deleteBlob(gpa, io, home_dir) catch {};

    const valid_names = [_][]const u8{"cerebras"};

    // Act
    const removed_count = try pruneOrphanKeys(gpa, io, home_dir, &valid_names, null);

    // Assert
    try std.testing.expectEqual(@as(u32, 0), removed_count);
}

test "pruneOrphanKeys is idempotent" {
    // Arrange
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-prune-test-4";
    defer deleteBlob(gpa, io, home_dir) catch {};

    try saveProviderApiKey(gpa, io, home_dir, "cerebras", "csk-valid");
    try saveProviderApiKey(gpa, io, home_dir, "orphan_key", "key-orphan");

    const valid_names = [_][]const u8{"cerebras"};

    // Act
    const first_run = try pruneOrphanKeys(gpa, io, home_dir, &valid_names, null);
    const second_run = try pruneOrphanKeys(gpa, io, home_dir, &valid_names, null);

    // Assert
    try std.testing.expectEqual(@as(u32, 1), first_run);
    try std.testing.expectEqual(@as(u32, 0), second_run);

    const cerebras_key = try loadProviderApiKey(gpa, io, home_dir, "cerebras");
    defer if (cerebras_key) |k| gpa.free(k);
    try std.testing.expectEqualStrings("csk-valid", cerebras_key.?);

    const orphan = try loadProviderApiKey(gpa, io, home_dir, "orphan_key");
    try std.testing.expect(orphan == null);
}

test "Credentials.deinit frees all credential slices" {
    const gpa = std.testing.allocator;
    const access = try gpa.dupe(u8, "secret-access-token");
    const refresh = try gpa.dupe(u8, "secret-refresh-token");
    const account_id = try gpa.dupe(u8, "account-123");

    var creds = Credentials{
        .access = access,
        .refresh = refresh,
        .account_id = account_id,
        .expires = 12345,
    };

    creds.deinit(gpa);

    // The testing allocator fails the suite if any of the three slices leak.
    //
    // The @memset zeroization in `deinit` is deliberately NOT asserted here:
    // `Allocator.free` scribbles the buffer with `undefined` (0xAA in Debug)
    // BEFORE the allocator hook runs, so no watch-allocator can observe the
    // pre-free contents. The explicit zeroize still matters in ReleaseFast,
    // where that scribble is compiled out and `deinit` is the only scrub.
}

test "authPath returns HomeNotSet error when home_dir is empty" {
    // Arrange
    const gpa = std.testing.allocator;

    // Act
    const result = authPath(gpa, "");

    // Assert
    try std.testing.expectError(error.HomeNotSet, result);
}

test "authPath constructs platform config auth.json path for given home_dir" {
    // Arrange
    const gpa = std.testing.allocator;
    const home_dir = "/tmp/test-home";

    // Act
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);

    // Assert
    const want_suffix = if (os.is_windows) "AppData/Roaming/zay/auth.json" else ".config/zay/auth.json";
    const expected = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ home_dir, want_suffix });
    defer gpa.free(expected);

    try std.testing.expect(paths.pathsEqual(path, expected));
    try std.testing.expectEqualStrings("auth.json", paths.lastPathSegment(path));
}

test "authPath handles home_dir with trailing slashes consistently" {
    // Arrange
    const gpa = std.testing.allocator;
    const home_dir = "/tmp/test-home";
    const home_dir_trailing = "/tmp/test-home/";

    // Act
    const path = try authPath(gpa, home_dir);
    defer gpa.free(path);
    const path_trailing = try authPath(gpa, home_dir_trailing);
    defer gpa.free(path_trailing);

    // Assert
    try std.testing.expect(paths.pathsEqual(path, path_trailing));
    try std.testing.expectEqualStrings("auth.json", paths.lastPathSegment(path_trailing));
}

test "writeBlobChecked and deleteBlobChecked refuse stale writes after concurrent keychain modification" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home_dir = "/tmp/zay-auth-keychain-cas-test";
    defer deleteBlob(gpa, io, home_dir) catch {};

    const InMemoryKeyring = struct {
        gpa: std.mem.Allocator,
        blob: ?[]u8 = null,

        fn deinit(self: *@This()) void {
            if (self.blob) |b| self.gpa.free(b);
            self.blob = null;
        }

        fn load(ctx: *anyopaque, alloc: std.mem.Allocator, _: []const u8, _: []const u8) keyring.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const b = self.blob orelse return null;
            return try alloc.dupe(u8, b);
        }

        fn save(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, secret: []const u8) keyring.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = try self.gpa.dupe(u8, secret);
            if (self.blob) |old| self.gpa.free(old);
            self.blob = copy;
        }

        fn delete(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) keyring.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.blob) |old| {
                self.gpa.free(old);
                self.blob = null;
                return true;
            }
            return false;
        }
    };

    var mock: InMemoryKeyring = .{ .gpa = gpa };
    defer mock.deinit();
    keyring.mock_backend = .{
        .ctx = &mock,
        .loadFn = InMemoryKeyring.load,
        .saveFn = InMemoryKeyring.save,
        .deleteFn = InMemoryKeyring.delete,
    };
    defer keyring.mock_backend = null;

    // Seed keychain blob and capture pre-read identity.
    try writeBlob(gpa, io, home_dir, "{\"apiKeys\":{\"a\":\"1\"}}");
    const identity = try statBlobFile(gpa, io, home_dir);

    // Simulate a concurrent process updating the keychain entry.
    try writeBlob(gpa, io, home_dir, "{\"apiKeys\":{\"b\":\"2\"}}");

    // Stale write and stale delete must both fail closed with AuthChangedOnDisk (#673).
    try std.testing.expectError(
        error.AuthChangedOnDisk,
        writeBlobChecked(gpa, io, home_dir, "{\"apiKeys\":{\"c\":\"3\"}}", identity),
    );
    try std.testing.expectError(
        error.AuthChangedOnDisk,
        deleteBlobChecked(gpa, io, home_dir, identity),
    );

    // The concurrent writer's keychain value survives intact.
    const surviving = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(surviving);
    try std.testing.expectEqualStrings("{\"apiKeys\":{\"b\":\"2\"}}", surviving);

    // Re-reading a fresh identity allows the write to succeed.
    const fresh = try statBlobFile(gpa, io, home_dir);
    try writeBlobChecked(gpa, io, home_dir, "{\"apiKeys\":{\"d\":\"4\"}}", fresh);
    const updated = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(updated);
    try std.testing.expectEqualStrings("{\"apiKeys\":{\"d\":\"4\"}}", updated);
}

test "writeBlobChecked and deleteBlobChecked return KeyringUnavailable on keyring read error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const home_dir = try std.fs.path.join(gpa, &.{ cwd_abs, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(home_dir);

    const FailingLoadKeyring = struct {
        gpa: std.mem.Allocator,
        blob: ?[]u8 = null,
        load_err: ?keyring.Error = null,

        fn deinit(self: *@This()) void {
            if (self.blob) |b| self.gpa.free(b);
            self.blob = null;
        }

        fn load(ctx: *anyopaque, alloc: std.mem.Allocator, _: []const u8, _: []const u8) keyring.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.load_err) |err| return err;
            const b = self.blob orelse return null;
            return try alloc.dupe(u8, b);
        }

        fn save(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, secret: []const u8) keyring.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = try self.gpa.dupe(u8, secret);
            if (self.blob) |old| self.gpa.free(old);
            self.blob = copy;
        }

        fn delete(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) keyring.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.blob) |old| {
                self.gpa.free(old);
                self.blob = null;
                return true;
            }
            return false;
        }
    };

    var mock: FailingLoadKeyring = .{ .gpa = gpa };
    defer mock.deinit();
    keyring.mock_backend = .{
        .ctx = &mock,
        .loadFn = FailingLoadKeyring.load,
        .saveFn = FailingLoadKeyring.save,
        .deleteFn = FailingLoadKeyring.delete,
    };
    defer keyring.mock_backend = null;

    // Seed keychain entry and capture pre-read identity.
    try writeBlob(gpa, io, home_dir, "{\"apiKeys\":{\"a\":\"1\"}}");
    const identity = try statBlobFile(gpa, io, home_dir);

    // Transient read failure during CAS check must propagate KeyringUnavailable
    // instead of treating the keychain as absent and raising AuthChangedOnDisk (#697).
    mock.load_err = error.Backend;
    try std.testing.expectError(
        error.KeyringUnavailable,
        writeBlobChecked(gpa, io, home_dir, "{\"apiKeys\":{\"b\":\"2\"}}", identity),
    );
    try std.testing.expectError(
        error.KeyringUnavailable,
        deleteBlobChecked(gpa, io, home_dir, identity),
    );
    // All read-modify-write mutators fail closed with KeyringUnavailable rather
    // than silently clobbering unreadable keychain secrets.
    try std.testing.expectError(
        error.KeyringUnavailable,
        saveProviderApiKey(gpa, io, home_dir, "c", "3"),
    );
    try std.testing.expectError(
        error.KeyringUnavailable,
        removeProviderApiKey(gpa, io, home_dir, "a"),
    );
    var creds: Credentials = .{
        .access = try gpa.dupe(u8, "acc"),
        .refresh = try gpa.dupe(u8, "ref"),
        .account_id = try gpa.dupe(u8, "acct"),
        .expires = 999,
    };
    defer creds.deinit(gpa);
    try std.testing.expectError(
        error.KeyringUnavailable,
        saveCredentials(gpa, io, home_dir, creds),
    );
    try std.testing.expectError(
        error.KeyringUnavailable,
        removeCredentials(gpa, io, home_dir),
    );
    try std.testing.expectError(
        error.KeyringUnavailable,
        pruneOrphanKeys(gpa, io, home_dir, &.{"valid"}, null),
    );

    // Even when auth.json also exists on disk, a failing keychain fails closed.
    try writeBlobFile(gpa, io, home_dir, "{\"apiKeys\":{\"disk\":\"1\"}}");
    try std.testing.expectError(error.KeyringUnavailable, statBlobFile(gpa, io, home_dir));
    try std.testing.expectError(error.KeyringUnavailable, saveProviderApiKey(gpa, io, home_dir, "c", "3"));

    // OutOfMemory propagates directly rather than masking as KeyringUnavailable.
    mock.load_err = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, statBlobFile(gpa, io, home_dir));
    try std.testing.expectError(error.OutOfMemory, saveProviderApiKey(gpa, io, home_dir, "c", "3"));

    // Once the keychain recovers, the original secret is intact and the write succeeds.
    mock.load_err = null;
    const surviving = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(surviving);
    try std.testing.expectEqualStrings("{\"apiKeys\":{\"a\":\"1\"}}", surviving);

    try writeBlobChecked(gpa, io, home_dir, "{\"apiKeys\":{\"b\":\"2\"}}", try statBlobFile(gpa, io, home_dir));
    const updated = (try readBlob(gpa, io, home_dir)) orelse return error.TestUnexpectedResult;
    defer gpa.free(updated);
    try std.testing.expectEqualStrings("{\"apiKeys\":{\"b\":\"2\"}}", updated);
}
