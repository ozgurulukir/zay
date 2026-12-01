//! Plugin prompt injection — optional `prompt.md` per plugin.
//!
//! Each plugin directory MAY ship a `prompt.md` describing how the model
//! should use that plugin's tools. The body (frontmatter stripped) is
//! injected into the AI model's system prompt as a `<plugin_prompts>` block,
//! mirroring the `SKILL.md` → `<available_skills>` flow. The scan is pure
//! text — no Lua state is created here — so it runs early in `initSession`,
//! before the full `PluginManager` exists.

const std = @import("std");

const assert = std.debug.assert;

const paths = @import("paths.zig");
const skill_mod = @import("skill.zig");
const package = @import("plugin_package.zig");
const plugin_config = @import("config/plugin.zig");

const log = std.log.scoped(.plugin_prompt);

/// Per-plugin limit on a `prompt.md` body (32 KB per plugin).
pub const max_body_bytes: u32 = 32 * 1024;

/// Maximum aggregate bytes of all plugin prompt bodies combined (64 KB).
pub const max_aggregate_prompt_bytes: usize = 64 * 1024;

/// One plugin's prompt text, ready to render into the system prompt.
///
/// `name` is the plugin directory name (the key the user sees in
/// `~/.config/zay/plugins/<name>`). `body` is the markdown with any
/// frontmatter fence stripped. All fields are owned by the caller's `gpa`
/// and freed via `deinit`.
pub const PluginPrompt = struct {
    name: []u8,
    body: []u8,
    path: []u8,
    associated_plugin: bool = false,

    const Self = @This();

    pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.body);
        gpa.free(self.path);
        self.* = undefined;
    }
};

/// Discover and load every plugin's `prompt.md` across the plugin roots.
///
/// Scans the global root first — the same directory the plugin manager
/// loads from, resolved the same way — then `<cwd>/plugins/<plugin>/prompt.md`.
/// The former `.zay/plugins/` root is also scanned as a legacy fallback; the
/// visible root wins when both contain the same plugin. Plugins without a
/// `prompt.md`, or whose body is empty after frontmatter stripping, are
/// silently skipped — a missing or blank prompt is not an error.
pub fn loadAll(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    cwd: []const u8,
) ![]PluginPrompt {
    return loadConfigured(gpa, io, home_dir, cwd, &.{});
}

pub fn loadConfigured(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    cwd: []const u8,
    configs: []const plugin_config.PluginConfig,
) ![]PluginPrompt {
    var prompts: std.ArrayList(PluginPrompt) = .empty;
    defer prompts.deinit(gpa);
    errdefer for (prompts.items) |*prompt| prompt.deinit(gpa);

    // One global root, chosen exactly as `PluginManager` chooses it. On
    // Windows that is the AppData directory when it exists and the XDG tree
    // otherwise. Scanning both, as this used to, let `.config` prompts
    // override `%APPDATA%` ones and published prompts for plugins that were
    // never loaded.
    if (home_dir.len > 0) {
        const global = try paths.globalPluginsDir(gpa, io, home_dir);
        defer gpa.free(global);
        try scanDirectory(gpa, io, global, configs, &prompts);
    }

    const legacy_project_parts = [_][]const u8{ ".zay", "plugins" };
    const project_parts = [_][]const u8{"plugins"};
    try scanRoot(gpa, io, cwd, &legacy_project_parts, configs, &prompts);
    try scanRoot(gpa, io, cwd, &project_parts, configs, &prompts);

    return prompts.toOwnedSlice(gpa);
}

/// Render loaded plugin prompts into a system-prompt fragment.
///
/// Returns an empty string when there are no prompts so callers can append
/// unconditionally. The output opens with a one-line preamble and wraps each
/// prompt in `<plugin_prompts>` / `<plugin>` tags, parallel to
/// `skill_mod.formatForPrompt`. Enforces the aggregate plugin prompt budget (64 KB).
pub fn formatForPrompt(gpa: std.mem.Allocator, prompts: []const PluginPrompt) ![]u8 {
    if (prompts.len == 0) return gpa.alloc(u8, 0);

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();

    try out.writer.writeAll("\n\nThe following plugins provide tools. Use their instructions to call the tools correctly.\n\n");
    try out.writer.writeAll("<plugin_prompts>\n");
    var total_bytes: usize = 0;
    for (prompts) |prompt| {
        assert(prompt.name.len > 0);
        assert(prompt.body.len > 0);
        const escaped_body_len = skill_mod.xmlEscapedLen(prompt.body);
        if (total_bytes + escaped_body_len <= max_aggregate_prompt_bytes) {
            try out.writer.writeAll("  <plugin name=\"");
            try skill_mod.writeXmlEscaped(&out.writer, prompt.name);
            try out.writer.writeAll("\">\n");
            // The body is untrusted (a plugin author's prompt.md); escape it so a
            // `</plugin>` / `</plugin_prompts>` inside cannot break out of the block.
            try skill_mod.writeXmlEscaped(&out.writer, prompt.body);
            try out.writer.writeAll("\n  </plugin>\n");
            total_bytes += escaped_body_len;
        } else {
            // Omit only this plugin; do NOT pin total_bytes to the cap (#449),
            // which used to freeze the cumulative budget so every later
            // plugin after one oversized body showed only the error marker.
            // Greedy in scan order: a small plugin after a huge one is still
            // included while the running total has room.
            try out.writer.writeAll("  <plugin name=\"");
            try skill_mod.writeXmlEscaped(&out.writer, prompt.name);
            try out.writer.writeAll("\" error=\"aggregate plugin prompt budget exhausted (64 KB)\"></plugin>\n");
        }
    }
    try out.writer.writeAll("</plugin_prompts>");
    return out.toOwnedSlice();
}

pub fn deinitAll(gpa: std.mem.Allocator, prompts: []PluginPrompt) void {
    for (prompts) |*prompt| prompt.deinit(gpa);
    gpa.free(prompts);
}

/// Deep-copy a prompt slice for lane isolation (a sub-lane gets its own
/// copy so teardown of one lane never frees another's strings). Mirrors
/// `skill_mod.cloneAll`.
pub fn cloneAll(gpa: std.mem.Allocator, prompts: []const PluginPrompt) ![]PluginPrompt {
    if (prompts.len == 0) return &.{};

    var out = try gpa.alloc(PluginPrompt, prompts.len);
    errdefer gpa.free(out);
    var built: usize = 0;
    errdefer for (out[0..built]) |*p| p.deinit(gpa);

    for (prompts, 0..) |prompt, i| {
        const name = try gpa.dupe(u8, prompt.name);
        errdefer gpa.free(name);
        const body = try gpa.dupe(u8, prompt.body);
        errdefer gpa.free(body);
        const path = try gpa.dupe(u8, prompt.path);
        out[i] = .{
            .name = name,
            .body = body,
            .path = path,
            .associated_plugin = prompt.associated_plugin,
        };
        built = i + 1;
    }
    return out;
}

/// Scan one plugin root (`<root>/<parts...>/<plugin>/prompt.md`) and append
/// any loaded prompts to `out`. A plugin whose directory name already has a
/// prompt in `out` overrides the earlier entry (project shadows global),
/// freeing the displaced one.
fn scanRoot(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    parts: []const []const u8,
    configs: []const plugin_config.PluginConfig,
    out: *std.ArrayList(PluginPrompt),
) !void {
    if (root.len == 0) return;

    var dir_path_buf: std.ArrayList(u8) = .empty;
    defer dir_path_buf.deinit(gpa);
    try dir_path_buf.appendSlice(gpa, root);
    for (parts) |part| {
        try dir_path_buf.append(gpa, std.fs.path.sep);
        try dir_path_buf.appendSlice(gpa, part);
    }
    try scanDirectory(gpa, io, dir_path_buf.items, configs, out);
}

/// Scan one plugin root directory. A missing root is not an error.
fn scanDirectory(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    configs: []const plugin_config.PluginConfig,
    out: *std.ArrayList(PluginPrompt),
) !void {
    var dir = std.Io.Dir.openDir(.cwd(), io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer dir.close(io);

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;

        const plugin_dir = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(plugin_dir);
        const prompt_path = try std.fs.path.join(gpa, &.{ plugin_dir, "prompt.md" });
        defer gpa.free(prompt_path);

        var manifest = package.readManifest(gpa, io, plugin_dir) catch |err| switch (err) {
            error.FileNotFound => null,
            error.OutOfMemory, error.Canceled => return err,
            else => {
                log.warn("skipping plugin prompt {s}: invalid manifest {s}", .{ prompt_path, @errorName(err) });
                continue;
            },
        };
        defer if (manifest) |*value| value.deinit(gpa);
        const name = if (manifest) |value| value.name else entry.name;
        var enabled = true;
        for (configs) |config| {
            if (std.mem.eql(u8, config.name, name)) {
                enabled = config.enabled;
                break;
            }
        }
        if (!enabled) continue;

        if (loadOne(gpa, io, prompt_path, name)) |loaded| {
            var prompt = loaded;
            prompt.associated_plugin = manifest != null;
            // Keep physical candidates until runtime reconciliation: a failed
            // project override can leave the global instance active.
            const appended = if (prompt.associated_plugin)
                out.append(gpa, prompt)
            else
                replaceOrAppend(gpa, out, prompt);
            appended catch |err| {
                var mut = prompt;
                mut.deinit(gpa);
                return err;
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory, error.Canceled => return err,
            else => log.warn("skipping plugin prompt {s}: {s}", .{ prompt_path, @errorName(err) }),
        }
    }
}

/// Read one `prompt.md`, strip frontmatter, and return a `PluginPrompt`
/// named after its directory. `error.FileNotFound` lets the caller skip
/// plugins that ship no prompt. An empty body after stripping is treated
/// as "nothing to say" and returns `error.FileNotFound` so the caller's
/// skip path stays uniform.
fn loadOne(gpa: std.mem.Allocator, io: std.Io, path: []const u8, plugin_name: []const u8) !PluginPrompt {
    const raw = package.readFile(gpa, io, path, max_body_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.FileTooBig,
        else => return err,
    };
    defer gpa.free(raw);
    if (raw.len == 0) return error.FileNotFound;

    const body = skill_mod.stripFrontmatter(raw);
    if (body.len == 0) return error.FileNotFound;

    const body_owned = try gpa.dupe(u8, body);
    errdefer gpa.free(body_owned);

    const name = try gpa.dupe(u8, plugin_name);
    errdefer gpa.free(name);

    return .{
        .name = name,
        .body = body_owned,
        .path = try gpa.dupe(u8, path),
    };
}

/// If `out` already holds a prompt with the same name, free and replace it
/// (project root shadows global); otherwise append. Keeps the caller's
/// override semantics in one place.
fn replaceOrAppend(gpa: std.mem.Allocator, out: *std.ArrayList(PluginPrompt), prompt: PluginPrompt) !void {
    for (out.items) |*existing| {
        if (std.mem.eql(u8, existing.name, prompt.name)) {
            existing.deinit(gpa);
            existing.* = prompt;
            return;
        }
    }
    try out.append(gpa, prompt);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "plugin prompt policy resolves manifest identity and excludes disabled packages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = ".zig-cache/plugin-prompt-policy-test";
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try package.atomicWrite(io, root ++ "/plugins/directory-alias/plugin.lua", "return {name='actual', version='1.0.0'}");
    try package.atomicWrite(io, root ++ "/plugins/directory-alias/prompt.md", "Associated tool instructions.");
    try package.atomicWrite(io, root ++ "/plugins/standalone/prompt.md", "Standalone project instructions.");
    try package.atomicWrite(io, root ++ "/plugins/broken/plugin.lua", "return os.execute('false')");
    try package.atomicWrite(io, root ++ "/plugins/broken/prompt.md", "Unavailable tool instructions.");
    var name = [_]u8{ 'a', 'c', 't', 'u', 'a', 'l' };
    const configs = [_]plugin_config.PluginConfig{.{ .name = &name, .enabled = false }};
    const disabled = try loadConfigured(gpa, io, "", root, &configs);
    defer deinitAll(gpa, disabled);
    try std.testing.expectEqual(@as(usize, 1), disabled.len);
    try std.testing.expectEqualStrings("standalone", disabled[0].name);
    try std.testing.expect(!disabled[0].associated_plugin);

    const enabled = try loadConfigured(gpa, io, "", root, &.{});
    defer deinitAll(gpa, enabled);
    try std.testing.expectEqual(@as(usize, 2), enabled.len);
    var found = false;
    for (enabled) |prompt| {
        if (std.mem.eql(u8, prompt.name, "actual")) {
            found = true;
            try std.testing.expect(prompt.associated_plugin);
        }
    }
    try std.testing.expect(found);
    const cloned = try cloneAll(gpa, enabled);
    defer deinitAll(gpa, cloned);
    for (enabled, cloned) |original, copy| {
        try std.testing.expectEqual(original.associated_plugin, copy.associated_plugin);
        try std.testing.expectEqualStrings(original.path, copy.path);
    }
}

test "plugin prompt loadOne unwinds every allocation failure and empty body" {
    const io = std.testing.io;
    const path = ".zig-cache/plugin-prompt-allocation-test/prompt.md";
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/plugin-prompt-allocation-test");
    defer std.Io.Dir.cwd().deleteTree(io, ".zig-cache/plugin-prompt-allocation-test") catch {};
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "Use the plugin tool.");

    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, loadOne(failing.allocator(), io, path, "example"));
    }

    var prompt = try loadOne(std.testing.allocator, io, path, "example");
    defer prompt.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Use the plugin tool.", prompt.body);

    try file.setLength(io, 0);
    try std.testing.expectError(error.FileNotFound, loadOne(std.testing.allocator, io, path, "example"));
}

test "loadAll finds prompt.md and strips frontmatter" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);

    const rel_dir = ".zig-cache/plugin-prompt-test";
    const plugins_dir = rel_dir ++ "/plugins/write-tool";
    try std.Io.Dir.createDirPath(.cwd(), io, plugins_dir);

    var file = try std.Io.Dir.createFile(.cwd(), io, plugins_dir ++ "/prompt.md", .{ .truncate = true });
    defer file.close(io);
    var buf: [256]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll("---\ndescription: Write files.\n---\nCall this tool to create or overwrite a file.\nPrefer it over bash for edits.");
    try writer.interface.flush();

    const cwd = try std.fs.path.join(gpa, &.{ root, rel_dir });
    defer gpa.free(cwd);

    const prompts = try loadAll(gpa, io, "", cwd);
    defer deinitAll(gpa, prompts);

    try std.testing.expectEqual(@as(usize, 1), prompts.len);
    try std.testing.expectEqualStrings("write-tool", prompts[0].name);
    try std.testing.expect(std.mem.indexOf(u8, prompts[0].body, "Call this tool to create") != null);
    // Frontmatter must be stripped.
    try std.testing.expect(std.mem.indexOf(u8, prompts[0].body, "description:") == null);
}

test "loadAll skips plugins without prompt.md" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);

    const rel_dir = ".zig-cache/plugin-prompt-noop-test";
    try std.Io.Dir.createDirPath(.cwd(), io, rel_dir ++ "/.zay/plugins/no-prompt");

    const cwd = try std.fs.path.join(gpa, &.{ root, rel_dir });
    defer gpa.free(cwd);

    const prompts = try loadAll(gpa, io, "", cwd);
    defer deinitAll(gpa, prompts);
    try std.testing.expectEqual(@as(usize, 0), prompts.len);
}

test "loadAll: project overrides global with same plugin name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);

    const rel_dir = ".zig-cache/plugin-prompt-override-test";
    // Global plugin dir.
    const global_plugins = rel_dir ++ "/global/.config/zay/plugins/shared";
    try std.Io.Dir.createDirPath(.cwd(), io, global_plugins);
    var gfile = try std.Io.Dir.createFile(.cwd(), io, global_plugins ++ "/prompt.md", .{ .truncate = true });
    defer gfile.close(io);
    var gbuf: [128]u8 = undefined;
    var gw = gfile.writer(io, &gbuf);
    try gw.interface.writeAll("Global instructions.");
    try gw.interface.flush();

    // Project plugin dir with the same name.
    const proj_plugins = rel_dir ++ "/project/.zay/plugins/shared";
    try std.Io.Dir.createDirPath(.cwd(), io, proj_plugins);
    var pfile = try std.Io.Dir.createFile(.cwd(), io, proj_plugins ++ "/prompt.md", .{ .truncate = true });
    defer pfile.close(io);
    var pbuf: [128]u8 = undefined;
    var pw = pfile.writer(io, &pbuf);
    try pw.interface.writeAll("Project instructions override.");
    try pw.interface.flush();

    const global_home = try std.fs.path.join(gpa, &.{ root, rel_dir, "global" });
    defer gpa.free(global_home);
    const cwd = try std.fs.path.join(gpa, &.{ root, rel_dir, "project" });
    defer gpa.free(cwd);

    const prompts = try loadAll(gpa, io, global_home, cwd);
    defer deinitAll(gpa, prompts);

    try std.testing.expectEqual(@as(usize, 1), prompts.len);
    try std.testing.expectEqualStrings("Project instructions override.", prompts[0].body);
}

test "loadAll reads one global root, the one the plugin manager loads from" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);

    const rel_dir = ".zig-cache/plugin-prompt-global-root-test";
    // The same plugin in both global candidate roots, saying different things.
    const xdg_body = "XDG instructions.";
    const appdata_body = "AppData instructions.";
    for ([_][]const u8{ rel_dir ++ "/home/.config/zay/plugins/shared", rel_dir ++ "/home/AppData/Roaming/zay/plugins/shared" }, [_][]const u8{ xdg_body, appdata_body }) |dir, body| {
        try std.Io.Dir.createDirPath(.cwd(), io, dir);
        const prompt_path = try std.fmt.allocPrint(gpa, "{s}/prompt.md", .{dir});
        defer gpa.free(prompt_path);
        var file = try std.Io.Dir.createFile(.cwd(), io, prompt_path, .{ .truncate = true });
        defer file.close(io);
        var buf: [128]u8 = undefined;
        var writer = file.writer(io, &buf);
        try writer.interface.writeAll(body);
        try writer.interface.flush();
    }

    const home = try std.fs.path.join(gpa, &.{ root, rel_dir, "home" });
    defer gpa.free(home);
    const cwd = try std.fs.path.join(gpa, &.{ root, rel_dir, "project" });
    defer gpa.free(cwd);
    try std.Io.Dir.createDirPath(.cwd(), io, cwd);

    // Windows resolves to AppData when that directory exists; everywhere
    // else the XDG tree is the only global root.
    const global_root = try paths.globalPluginsDir(gpa, io, home);
    defer gpa.free(global_root);
    const expected = if (std.mem.indexOf(u8, global_root, "AppData") != null) appdata_body else xdg_body;

    const prompts = try loadAll(gpa, io, home, cwd);
    defer deinitAll(gpa, prompts);

    // One prompt, from the root the manager scans. Scanning both roots let
    // the other copy override it — or publish prompts for plugins that were
    // never loaded.
    try std.testing.expectEqual(@as(usize, 1), prompts.len);
    try std.testing.expectEqualStrings(expected, prompts[0].body);
}

test "formatForPrompt emits plugin_prompts block" {
    const gpa = std.testing.allocator;

    var prompts = try gpa.alloc(PluginPrompt, 1);
    prompts[0] = .{
        .name = try gpa.dupe(u8, "write-tool"),
        .body = try gpa.dupe(u8, "Always confirm overwrite."),
        .path = try gpa.dupe(u8, "/tmp/prompt.md"),
    };
    defer deinitAll(gpa, prompts);

    const text = try formatForPrompt(gpa, prompts);
    defer gpa.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin_prompts>") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"write-tool\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Always confirm overwrite.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "</plugin_prompts>") != null);
}

test "formatForPrompt returns empty for no prompts" {
    const gpa = std.testing.allocator;
    const text = try formatForPrompt(gpa, &.{});
    defer gpa.free(text);
    try std.testing.expectEqual(@as(usize, 0), text.len);
}

test "plugin prompt body cannot break out of the plugin block" {
    const gpa = std.testing.allocator;

    var prompts = try gpa.alloc(PluginPrompt, 1);
    prompts[0] = .{
        .name = try gpa.dupe(u8, "write-tool"),
        .body = try gpa.dupe(u8, "before </plugin> after"),
        .path = try gpa.dupe(u8, "/tmp/prompt.md"),
    };
    defer deinitAll(gpa, prompts);

    const text = try formatForPrompt(gpa, prompts);
    defer gpa.free(text);
    // The breakout sequence from the body must be escaped, never raw.
    try std.testing.expect(std.mem.indexOf(u8, text, "&lt;/plugin&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "before </plugin> after") == null);
}

test "cloneAll produces independent copies" {
    const gpa = std.testing.allocator;

    var src = try gpa.alloc(PluginPrompt, 1);
    src[0] = .{
        .name = try gpa.dupe(u8, "p"),
        .body = try gpa.dupe(u8, "body"),
        .path = try gpa.dupe(u8, "/p/prompt.md"),
    };
    defer deinitAll(gpa, src);

    const clone = try cloneAll(gpa, src);
    defer deinitAll(gpa, clone);

    try std.testing.expectEqual(@as(usize, 1), clone.len);
    try std.testing.expectEqualStrings("p", clone[0].name);
    try std.testing.expect(clone[0].body.ptr != src[0].body.ptr);
}

test "loadOne rejects prompt.md exceeding max_body_bytes (32 KB)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(root);

    const rel_dir = ".zig-cache/plugin-prompt-oversized-test";
    const plugins_dir = rel_dir ++ "/.zay/plugins/big-plugin";
    try std.Io.Dir.createDirPath(.cwd(), io, plugins_dir);

    const prompt_path = plugins_dir ++ "/prompt.md";
    var file = try std.Io.Dir.createFile(.cwd(), io, prompt_path, .{ .truncate = true });
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    const chunk = "a" ** 1024;
    var written: usize = 0;
    while (written <= max_body_bytes) : (written += chunk.len) {
        try writer.interface.writeAll(chunk);
    }
    try writer.interface.flush();
    file.close(io);

    const full_path = try std.fs.path.join(gpa, &.{ root, prompt_path });
    defer gpa.free(full_path);

    try std.testing.expectError(error.FileTooBig, loadOne(gpa, io, full_path, "big-plugin"));
}

test "formatForPrompt enforces 64 KB aggregate cap and emits omission notice" {
    const gpa = std.testing.allocator;

    var prompts = try gpa.alloc(PluginPrompt, 3);
    defer deinitAll(gpa, prompts);

    // Plugin 1: 30 KB
    const body1 = try gpa.alloc(u8, 30 * 1024);
    @memset(body1, 'a');
    prompts[0] = .{
        .name = try gpa.dupe(u8, "plugin-1"),
        .body = body1,
        .path = try gpa.dupe(u8, "/tmp/p1.md"),
    };

    // Plugin 2: 30 KB (cumulative = 60 KB <= 64 KB)
    const body2 = try gpa.alloc(u8, 30 * 1024);
    @memset(body2, 'b');
    prompts[1] = .{
        .name = try gpa.dupe(u8, "plugin-2"),
        .body = body2,
        .path = try gpa.dupe(u8, "/tmp/p2.md"),
    };

    // Plugin 3: 10 KB (cumulative would be 70 KB > 64 KB -> omitted with error)
    const body3 = try gpa.alloc(u8, 10 * 1024);
    @memset(body3, 'c');
    prompts[2] = .{
        .name = try gpa.dupe(u8, "plugin-3"),
        .body = body3,
        .path = try gpa.dupe(u8, "/tmp/p3.md"),
    };

    const text = try formatForPrompt(gpa, prompts);
    defer gpa.free(text);

    // Plugin 1 and Plugin 2 are rendered with content
    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"plugin-1\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"plugin-2\">") != null);
    // Plugin 3 is omitted with error attribute
    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"plugin-3\" error=\"aggregate plugin prompt budget exhausted (64 KB)\"></plugin>") != null);
}

test "formatForPrompt omission does not pin the budget for later plugins (#449)" {
    const gpa = std.testing.allocator;

    var prompts = try gpa.alloc(PluginPrompt, 2);
    defer deinitAll(gpa, prompts);

    // Plugin 1: alone over the 64 KB aggregate budget — omitted with the
    // error attribute, and the cumulative budget must NOT freeze at the cap.
    const body1 = try gpa.alloc(u8, 70 * 1024);
    @memset(body1, 'a');
    prompts[0] = .{
        .name = try gpa.dupe(u8, "huge-plugin"),
        .body = body1,
        .path = try gpa.dupe(u8, "/tmp/huge.md"),
    };

    // Plugin 2: 100 bytes — used to show only the error marker because the
    // omitted plugin pinned total_bytes to the cap; now it is included.
    const body2 = try gpa.alloc(u8, 100);
    @memset(body2, 'b');
    prompts[1] = .{
        .name = try gpa.dupe(u8, "small-plugin"),
        .body = body2,
        .path = try gpa.dupe(u8, "/tmp/small.md"),
    };

    const text = try formatForPrompt(gpa, prompts);
    defer gpa.free(text);

    // The oversized plugin is omitted with the error attribute.
    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"huge-plugin\" error=\"aggregate plugin prompt budget exhausted (64 KB)\"></plugin>") != null);
    // The small plugin after it renders its body with no error attribute.
    const small_start = std.mem.indexOf(u8, text, "<plugin name=\"small-plugin\">").?;
    const small_close = std.mem.indexOfPos(u8, text, small_start, "</plugin>").?;
    const small_block = text[small_start..small_close];
    try std.testing.expect(std.mem.indexOf(u8, small_block, "error=") == null);
    try std.testing.expect(std.mem.indexOf(u8, small_block, "bbbbbbbbbb") != null);
}

test "loadOne rejects symlinked prompt.md (#629)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "top secret" });
    try tmp.dir.symLink(io, "secret.txt", "prompt.md", .{});

    const link_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "prompt.md" });
    defer gpa.free(link_path);

    try std.testing.expectError(error.SymLinkLoop, loadOne(gpa, io, link_path, "evil"));
}

test "formatForPrompt counts XML-escaped length against aggregate budget (#684)" {
    const gpa = std.testing.allocator;

    var prompts = try gpa.alloc(PluginPrompt, 1);
    defer deinitAll(gpa, prompts);

    // 20 KiB of '<' is well under the 64 KiB raw cap, but expands to 80 KiB
    // of "&lt;" after XML escaping — must be rejected by the 64 KiB budget.
    const body = try gpa.alloc(u8, 20 * 1024);
    @memset(body, '<');
    prompts[0] = .{
        .name = try gpa.dupe(u8, "xml-heavy"),
        .body = body,
        .path = try gpa.dupe(u8, "/tmp/xml-heavy.md"),
    };

    const text = try formatForPrompt(gpa, prompts);
    defer gpa.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "<plugin name=\"xml-heavy\" error=\"aggregate plugin prompt budget exhausted (64 KB)\"></plugin>") != null);
    try std.testing.expect(text.len < max_aggregate_prompt_bytes);
}
