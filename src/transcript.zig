const std = @import("std");

const parts_mod = @import("tools/parts.zig");
const tools_common = @import("tools/common.zig");
const terminal_markdown = @import("terminal_markdown");
const token_scan = @import("tui/token_scan.zig");

const assert = std.debug.assert;

/// How a tool's display body should be drawn in the TUI.
///   - `.plain`: single muted-gray body.
///   - `.diff`: per-line diff styling with `+` green, `-` red, others gray.
///   - `.shell`: highlights diagnostic prefixes and `path:line[:col]` tokens.
/// Failure overrides everything to red at draw time.
pub const Render = enum { plain, diff, shell };

pub const GroupItem = struct {
    title: []u8,
    body: []u8,
    stderr: ?[]u8 = null,
    failed: bool = false,
    render: Render = .plain,
    duration_ms: u32 = 0,
    exit_code: u8 = 0,
};

/// Tag of a transcript message. Kept as a separate enum (not the union
/// tag directly) so non-Message sites can name a kind without depending
/// on the union payload layout.
pub const MessageKind = enum {
    user,
    agent,
    skill,
    logo,
    thinking,
    tool,
    status,
    notice,
    success,
    info,

    fn selectable(self: MessageKind) bool {
        return self != .logo and self != .status;
    }

    pub fn dimmable(self: MessageKind) bool {
        return switch (self) {
            .user, .agent, .skill, .thinking, .tool, .notice, .success, .info => true,
            .logo, .status => false,
        };
    }
};

/// Memoized row count for a message at a given width. Computing it scans the
/// whole (possibly multi-KB, streaming) body, and the draw loop asks for it
/// several times per frame, so we cache the last result. Width is part of the
/// key (resize changes wrapping); content changes invalidate via
/// `Message.invalidateRowCache`, called by every `Transcript` mutator. Because the
/// only layout-affecting writes go through those mutators, width is the only
/// thing the lookup itself has to re-check.
pub const RowCache = struct {
    valid: bool = false,
    width: u16 = 0,
    rows: u16 = 0,
};

/// Memoized token-scan spans for a message body, invalidated on mutation and
/// freed with the message so `draw` never re-scans unchanged bodies.
pub const ScanCache = struct {
    path_valid: bool = false,
    path_text_ptr: usize = 0,
    path_text_len: usize = 0,
    path_tokens: []const token_scan.PathLineToken = &.{},
    shell_valid: bool = false,
    shell_text_ptr: usize = 0,
    shell_text_len: usize = 0,
    shell_tokens: []const token_scan.Token = &.{},

    pub fn ensurePathTokens(self: *ScanCache, gpa: std.mem.Allocator, text: []const u8) []const token_scan.PathLineToken {
        const ptr = if (text.len > 0) @intFromPtr(text.ptr) else 0;
        if (self.path_valid and self.path_text_ptr == ptr and self.path_text_len == text.len) {
            return self.path_tokens;
        }
        if (self.path_tokens.len > 0) gpa.free(self.path_tokens);
        self.path_tokens = token_scan.scanPathLineTokens(gpa, text, 64) catch &.{};
        self.path_text_ptr = ptr;
        self.path_text_len = text.len;
        self.path_valid = true;
        return self.path_tokens;
    }

    pub fn ensureShellDiagnostics(self: *ScanCache, gpa: std.mem.Allocator, text: []const u8) []const token_scan.Token {
        const ptr = if (text.len > 0) @intFromPtr(text.ptr) else 0;
        if (self.shell_valid and self.shell_text_ptr == ptr and self.shell_text_len == text.len) {
            return self.shell_tokens;
        }
        if (self.shell_tokens.len > 0) gpa.free(self.shell_tokens);
        self.shell_tokens = token_scan.scanShellDiagnostics(gpa, text, 64) catch &.{};
        self.shell_text_ptr = ptr;
        self.shell_text_len = text.len;
        self.shell_valid = true;
        return self.shell_tokens;
    }

    pub fn cachedPathTokens(self: *const ScanCache, arena: std.mem.Allocator, text: []const u8) []const token_scan.PathLineToken {
        const ptr = if (text.len > 0) @intFromPtr(text.ptr) else 0;
        if (self.path_valid and self.path_text_ptr == ptr and self.path_text_len == text.len) {
            return self.path_tokens;
        }
        return token_scan.scanPathLineTokens(arena, text, 64) catch &.{};
    }

    pub fn cachedShellDiagnostics(self: *const ScanCache, arena: std.mem.Allocator, text: []const u8) []const token_scan.Token {
        const ptr = if (text.len > 0) @intFromPtr(text.ptr) else 0;
        if (self.shell_valid and self.shell_text_ptr == ptr and self.shell_text_len == text.len) {
            return self.shell_tokens;
        }
        return token_scan.scanShellDiagnostics(arena, text, 64) catch &.{};
    }

    pub fn invalidate(self: *ScanCache) void {
        self.path_valid = false;
        self.shell_valid = false;
    }

    pub fn deinit(self: *ScanCache, gpa: std.mem.Allocator) void {
        if (self.path_tokens.len > 0) gpa.free(self.path_tokens);
        if (self.shell_tokens.len > 0) gpa.free(self.shell_tokens);
        self.* = .{};
    }
};

/// Payload shared by every non-tool transcript variant (user, agent,
/// skill, logo, thinking, status, notice, success, info). The fields
/// that were previously always-present on `Message` — title, body,
/// expanded — live here; tool-only fields live in `ToolView`. `failed`
/// is set when the source of the message reported a failure (skill
/// result); other variants leave it false.
pub const Basic = struct {
    title: []u8,
    body: []u8,
    expanded: bool = true,
    failed: bool = false,
    /// When true, a long body renders in full instead of head+tail (#745).
    /// Only meaningful for `.thinking` (other variants ignore it).
    body_expanded_in_place: bool = false,
    /// Wall-clock seconds when the message was appended (0 when unknown).
    timestamp_s: i64 = 0,
    row_cache: RowCache = .{},
    render_inc: terminal_markdown.Incremental = .{},
    scan_cache: ScanCache = .{},
};

/// Tool-specific payload. `running` flips between append (start) and
/// finishTool; `render` drives per-line styling; `failed` overrides
/// body color; `stderr_body`/`expanded_title` are optional.
pub const ToolView = struct {
    title: []u8,
    body: []u8,
    expanded: bool = false,
    running: bool = true,
    render: Render = .plain,
    failed: bool = false,
    stderr: ?[]u8 = null,
    expanded_title: ?[]u8 = null,
    /// Structured display parts derived at finish/append time (see AD-3). The
    /// renderer and metrics path both consume this; empty means fall back to
    /// `body` + `render`.
    parts: []parts_mod.Part = &.{},
    /// Beautified expanded title (name + pretty-printed JSON args). The raw
    /// `expanded_title` is kept intact because `toolDisplayMatches` compares it,
    /// so this is what draw/metrics display when expanded.
    expanded_title_formatted: ?[]u8 = null,
    /// Wall time the finished call took (0 = unknown, e.g. resumed sessions).
    duration_ms: u32 = 0,
    /// Monotonic start timestamp (ms) for running tools to display live elapsed time (#503).
    started_ms: i64 = 0,
    /// Process exit code carried by shell-type tools (0 for success/other).
    exit_code: u8 = 0,
    /// When true, long tool output renders in full instead of head+tail (#499).
    body_expanded_in_place: bool = false,
    /// Consecutive same-tool collapsed calls merged into one group (#500).
    group_items: []GroupItem = &.{},
    row_cache: RowCache = .{},
    render_inc: terminal_markdown.Incremental = .{},
    scan_cache: ScanCache = .{},
    /// The collapsed-title suffix for a finished tool: " · 1.2s" (duration
    /// when known) and " · exit 2" for non-zero exit codes, or live elapsed
    /// time for a running tool when `now_ms > started_ms > 0` (#503).
    pub fn titleSuffixAt(self: *const ToolView, buf: []u8, now_ms: i64) ?[]const u8 {
        if (self.running) {
            if (self.started_ms <= 0 or now_ms <= self.started_ms) return null;
            const elapsed: u32 = @intCast(@min(now_ms - self.started_ms, std.math.maxInt(u32)));
            var duration_buf: [24]u8 = undefined;
            const duration = formatToolDuration(&duration_buf, elapsed);
            return std.fmt.bufPrint(buf, " · {s}", .{duration}) catch null;
        }
        if (self.duration_ms == 0 and (self.exit_code == 0 or !self.failed)) return null;
        var duration_buf: [24]u8 = undefined;
        const duration = formatToolDuration(&duration_buf, self.duration_ms);
        if (self.failed and self.exit_code != 0) {
            return std.fmt.bufPrint(buf, " · exit {d} · {s}", .{ self.exit_code, duration }) catch null;
        }
        return std.fmt.bufPrint(buf, " · {s}", .{duration}) catch null;
    }

    pub fn titleSuffix(self: *const ToolView, buf: []u8) ?[]const u8 {
        return self.titleSuffixAt(buf, 0);
    }

    /// `base` with `titleSuffixAt` appended; returns `base` unchanged when no
    /// suffix applies or the buffer is too small.
    pub fn titledWithSuffixAt(self: *const ToolView, buf: []u8, base: []const u8, now_ms: i64) []const u8 {
        var suffix_buf: [48]u8 = undefined;
        const suffix = self.titleSuffixAt(&suffix_buf, now_ms) orelse return base;
        return std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix }) catch base;
    }

    pub fn titledWithSuffix(self: *const ToolView, buf: []u8, base: []const u8) []const u8 {
        return self.titledWithSuffixAt(buf, base, 0);
    }
};

/// One entry in the conversation transcript. Variants make illegal
/// combinations unrepresentable: only the `.tool` variant has `running`
/// or `stderr`; only the `.user`/`.agent`/`.logo` variants start
/// `expanded`; the kind drives the draw path via a tag switch.
pub const Message = union(enum) {
    user: Basic,
    agent: Basic,
    skill: Basic,
    logo: Basic,
    thinking: Basic,
    status: Basic,
    notice: Basic,
    success: Basic,
    info: Basic,
    tool: ToolView,

    /// Map a variant back to the loose `MessageKind` enum that older
    /// call sites switch on. Kept for the renderer's switch — once the
    /// renderer is converted to a tag switch, this can go.
    pub fn kind(self: Message) MessageKind {
        return switch (self) {
            .user => .user,
            .agent => .agent,
            .skill => .skill,
            .logo => .logo,
            .thinking => .thinking,
            .tool => .tool,
            .status => .status,
            .notice => .notice,
            .success => .success,
            .info => .info,
        };
    }

    /// Convenience: a reference to the title of whichever variant
    /// holds one. Used by the selection/toggle paths.
    pub fn titlePtr(self: *Message) *[]u8 {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.title,
            .tool => |*t| &t.title,
        };
    }

    /// Convenience: a reference to the body of whichever variant
    /// holds one. Used by the streaming append paths.
    pub fn bodyPtr(self: *Message) *[]u8 {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.body,
            .tool => |*t| &t.body,
        };
    }

    /// Convenience: a reference to the expanded flag.
    pub fn expandedPtr(self: *Message) *bool {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.expanded,
            .tool => |*t| &t.expanded,
        };
    }

    /// Convenience: pointer to the `row_cache` field.
    pub fn rowCachePtr(self: *Message) *RowCache {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.row_cache,
            .tool => |*t| &t.row_cache,
        };
    }

    /// Convenience: pointer to the `render_inc` field.
    pub fn renderIncPtr(self: *Message) *terminal_markdown.Incremental {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.render_inc,
            .tool => |*t| &t.render_inc,
        };
    }

    /// Convenience: pointer to the `scan_cache` field.
    pub fn scanCachePtr(self: *Message) *ScanCache {
        return switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| &m.scan_cache,
            .tool => |*t| &t.scan_cache,
        };
    }

    pub fn deinit(self: *Message, gpa: std.mem.Allocator) void {
        switch (self.*) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |*m| {
                gpa.free(m.title);
                gpa.free(m.body);
                m.render_inc.deinit(gpa);
                m.scan_cache.deinit(gpa);
            },
            .tool => |*t| {
                gpa.free(t.title);
                gpa.free(t.body);
                if (t.stderr) |stderr| gpa.free(stderr);
                if (t.expanded_title) |title| gpa.free(title);
                if (t.expanded_title_formatted) |f| gpa.free(f);
                for (t.parts) |*part| part.deinit(gpa);
                if (t.parts.len > 0) gpa.free(t.parts); // M5: guard the empty-slice free
                for (t.group_items) |*item| {
                    gpa.free(item.title);
                    gpa.free(item.body);
                    if (item.stderr) |s| gpa.free(s);
                }
                if (t.group_items.len > 0) gpa.free(t.group_items);
                t.render_inc.deinit(gpa);
                t.scan_cache.deinit(gpa);
            },
        }
        self.* = undefined;
    }

    pub fn invalidateRowCache(self: *Message) void {
        self.rowCachePtr().valid = false;
        self.scanCachePtr().invalidate();
    }

    /// Flat read view of this `Message`. The TUI tests access fields like
    /// `message.body` directly; with the union shape, those become
    /// variant-specific, and a few read-only production sites (clipboard
    /// copy, mouse selection, link extraction) use this too rather than
    /// repeating the variant switch. Allocation-free: every slice aliases
    /// the message's own storage, so the mirror must not outlive the
    /// message or be mutated through. Prefer `kind()` and the `*Ptr`
    /// accessors for writes or new hot paths — the long-term direction
    /// (see `kind`) is a renderer tag switch, after which this view can
    /// retire.
    pub fn mirror(self: Message) Mirror {
        return switch (self) {
            inline .user, .agent, .skill, .logo, .thinking, .status, .notice, .success, .info => |m| .{
                .kind = self.kind(),
                .title = m.title,
                .body = m.body,
                .expanded = m.expanded,
                .failed = m.failed,
                .tool_running = false,
                .tool_render = .plain,
                .tool_expanded_title = null,
                .stderr_body = null,
            },
            .tool => |t| .{
                .kind = .tool,
                .title = t.title,
                .body = t.body,
                .expanded = t.expanded,
                .failed = t.failed,
                .tool_running = t.running,
                .tool_render = t.render,
                .tool_expanded_title = t.expanded_title,
                .stderr_body = t.stderr,
            },
        };
    }
};

/// A within-body text selection over the currently selected message
/// (issue #487): `[anchor, focus)` byte offsets in the message's logical
/// body. Cleared when the transcript selection moves (`select` to another
/// message, `moveSelection`); draw/copy paths clip stale ranges against the
/// live body length.
/// Direction keys for `extendBodySelection`.
pub const BodySelectionStep = enum { left, right, up, down };

pub const BodySelection = struct {
    /// Absolute message index (`base_index` + slice index). Stored across
    /// frames, so it must survive eviction of earlier rows while remaining
    /// meaningful; the draw path resolves it back through the transcript.
    message_index: u64,
    anchor: usize,
    focus: usize,

    pub fn range(self: BodySelection) [2]usize {
        const lo = @min(self.anchor, self.focus);
        const hi = @max(self.anchor, self.focus);
        return .{ lo, hi };
    }
};

/// Default retained-message cap for a transcript (issue #823). The display
/// history is allowed to forget: agent history, compaction, and session
/// persistence are unaffected — this bounds only the in-memory mirror the
/// TUI draws. Tests override `max_messages` with a small value.
pub const default_max_retained_messages: usize = 2000;

/// Eviction trims back to `retained_target_fraction_num/den` of the cap, so
/// the front-memmove runs once per ~500 appends at the default cap instead
/// of on every append past it.
pub const retained_target_fraction_num: usize = 3;
pub const retained_target_fraction_den: usize = 4;

pub const Transcript = struct {
    messages: std.ArrayList(Message) = .empty,
    /// Absolute index of `messages.items[0]` (issue #823). Everything that
    /// outlives a frame — `selected` stays slice-relative and is re-based by
    /// eviction, while search matches, hover state, and `TurnView` positions
    /// are absolute — resolves through `sliceIndex`.
    base_index: u64 = 0,
    /// Retained-message cap; see `default_max_retained_messages`.
    max_messages: usize = default_max_retained_messages,
    selected: ?u32 = null,
    /// Shift-arrow selection over the selected message's body (issue #487).
    body_selection: ?BodySelection = null,

    pub fn deinit(self: *Transcript, gpa: std.mem.Allocator) void {
        for (self.messages.items) |*message| {
            message.deinit(gpa);
        }
        self.messages.deinit(gpa);
        self.* = undefined;
    }

    /// Absolute index (the stable address space) for a slice position.
    pub fn absoluteIndex(self: *const Transcript, slice_index: usize) u64 {
        return self.base_index + @as(u64, @intCast(slice_index));
    }

    /// Slice position for an absolute index, or null when that message was
    /// evicted (or not yet appended).
    pub fn sliceIndex(self: *const Transcript, absolute: u64) ?usize {
        if (absolute < self.base_index) return null;
        const offset = absolute - self.base_index;
        if (offset >= self.messages.items.len) return null;
        return @intCast(offset);
    }

    /// Number of messages evicted from the front so far.
    pub fn hiddenCount(self: *const Transcript) u64 {
        return self.base_index;
    }

    pub fn append(
        self: *Transcript,
        gpa: std.mem.Allocator,
        kind: MessageKind,
        title: []const u8,
        body: []const u8,
    ) !u32 {
        assert(title.len > 0);
        const owned_title = try gpa.dupe(u8, title);
        errdefer gpa.free(owned_title);
        const owned_body = try gpa.dupe(u8, body);
        errdefer gpa.free(owned_body);

        const index: u32 = @intCast(self.messages.items.len);
        const following_tail = self.isFollowingTail();
        const expanded = kind == .user or kind == .agent or kind == .logo;
        const payload = Basic{
            .title = owned_title,
            .body = owned_body,
            .expanded = expanded,
            .timestamp_s = if (kind == .user) std.Io.Clock.now(.real, std.Io.Threaded.global_single_threaded.io()).toSeconds() else 0,
        };
        try self.messages.append(gpa, try payloadToMessage(kind, payload));
        if (kind.selectable() and following_tail) self.selected = index;
        const absolute_new = self.absoluteIndex(index);
        self.evictIfNeeded(gpa);
        // The returned index must name the new message in the CURRENT slice;
        // eviction may have shifted it toward the front.
        return @intCast(self.sliceIndex(absolute_new).?);
    }

    /// Invalidate every message's cached row height (used when layout-wide
    /// settings like `maxContentWidth`, `density`, or `showTurnTimestamps`
    /// change without a terminal resize).
    pub fn invalidateAllRowCaches(self: *Transcript) void {
        for (self.messages.items) |*msg| {
            msg.invalidateRowCache();
        }
    }

    /// True when no message is selected, or when the selection is at the last
    /// selectable message in the transcript (so streaming a new selectable message
    /// should follow). Users who have scrolled up to an earlier message stop
    /// "following the tail" and won't get yanked forward on the next append.
    ///
    /// `selected` is always a selectable index by invariant, and the only
    /// non-selectable message that ever sits at the tail is the lone status
    /// spinner — so it suffices to check the final one or two slots. O(1).
    pub fn isFollowingTail(self: *const Transcript) bool {
        const selected = self.selected orelse return true;
        const count: u32 = @intCast(self.messages.items.len);
        if (selected + 1 == count) return true;
        if (selected + 2 == count and !self.messages.items[count - 1].kind().selectable()) return true;
        return false;
    }

    /// Test-visibility probe: true when any user-, agent-, or notice-visible
    /// message body contains `needle`. The variant set is load-bearing: TUI
    /// tests assert negatives (background-job results, final-state lines,
    /// discarded results) that must never match `.tool`/`.thinking`/`.skill`
    /// bodies — model- or tool-authored text that is not a visible user-facing
    /// message. Do NOT widen this to `bodyPtr()`'s variant list.
    pub fn containsText(self: *const Transcript, needle: []const u8) bool {
        for (self.messages.items) |m| {
            const body: []const u8 = switch (m) {
                .user => |x| x.body,
                .agent => |x| x.body,
                .notice => |x| x.body,
                else => continue,
            };
            if (std.mem.indexOf(u8, body, needle) != null) return true;
        }
        return false;
    }

    pub fn appendAgentDelta(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u64,
        delta: []const u8,
    ) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .agent);
        try appendOwned(gpa, message.bodyPtr(), delta);
        message.invalidateRowCache();
    }

    pub fn appendThinkingDelta(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u64,
        delta: []const u8,
    ) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .thinking);
        try appendOwned(gpa, message.bodyPtr(), delta);
        message.invalidateRowCache();
    }

    /// Append a finished tool message (used when rehydrating from a
    /// session). Distinct from `startTool` because the tool is already
    /// done — `running` is false, `expanded` follows the diff policy.
    pub fn appendTool(
        self: *Transcript,
        gpa: std.mem.Allocator,
        title: []const u8,
        body: []const u8,
        failed: bool,
    ) !u32 {
        assert(title.len > 0);
        const owned_title = try gpa.dupe(u8, title);
        errdefer gpa.free(owned_title);
        // Display normalization at the ingestion boundary (see finishTool).
        const owned_body = try tools_common.normalizeDisplayText(gpa, body);
        errdefer gpa.free(owned_body);
        // Resume bodies are the LLM observation; JSON detection still applies.
        // Build before appending so an OOM here leaves nothing half-constructed,
        // and the ownership errdefers stay scoped to the pre-append work.
        const parts = try parts_mod.buildParts(gpa, owned_body, .text);
        errdefer {
            for (parts) |*part| part.deinit(gpa);
            if (parts.len > 0) gpa.free(parts);
        }

        const index: u32 = @intCast(self.messages.items.len);
        const following_tail = self.isFollowingTail();
        try self.messages.append(gpa, .{
            .tool = .{
                .title = owned_title,
                .body = owned_body,
                .expanded = false,
                .running = false,
                .failed = failed,
                .parts = parts,
            },
        });
        if (MessageKind.tool.selectable() and following_tail) self.selected = index;
        const absolute_new = self.absoluteIndex(index);
        self.evictIfNeeded(gpa);
        return @intCast(self.sliceIndex(absolute_new).?);
    }

    pub fn insert(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u32,
        kind: MessageKind,
        title: []const u8,
        body: []const u8,
    ) !u32 {
        assert(index <= self.messages.items.len);
        assert(title.len > 0);
        const owned_title = try gpa.dupe(u8, title);
        errdefer gpa.free(owned_title);
        const owned_body = try gpa.dupe(u8, body);
        errdefer gpa.free(owned_body);

        const expanded = kind == .user or kind == .agent or kind == .logo;
        const payload = Basic{
            .title = owned_title,
            .body = owned_body,
            .expanded = expanded,
        };
        try self.messages.insert(gpa, index, try payloadToMessage(kind, payload));
        if (self.selected) |selected| {
            if (selected >= index) self.selected = selected + 1;
        }
        const absolute_inserted = self.absoluteIndex(index);
        if (self.body_selection) |*sel| {
            // NOTE (#823): insert shifts every later row's absolute index by
            // +1, so absolute addresses held elsewhere (search matches,
            // TurnView positions) that pointed past the insertion point are
            // off by one afterwards. `insert` has no production callers
            // today; if one appears, holders must be remapped or insert
            // must be restricted to the tail.
            if (sel.message_index >= absolute_inserted) sel.message_index += 1;
        }
        self.evictIfNeeded(gpa);
        // Eviction may have dropped the just-inserted front row itself
        // (insert at slice 0 of a full transcript): fall back to the new
        // first retained row instead of panicking on the dead address.
        if (self.sliceIndex(absolute_inserted)) |slice| return @intCast(slice);
        return 0;
    }

    /// Drop the oldest messages when the retained slice exceeds
    /// `max_messages`, trimming to 3/4 of the cap in one batch so the
    /// front-memmove amortizes (issue #823). No-op at or under the cap, and
    /// when the cap is 0 (unbounded — tests that build long synthetic
    /// transcripts rely on the default instead).
    ///
    /// Boundary rule: the retained slice must never START with an orphaned
    /// continuation. `appendTool`/`startTool` rows are self-contained
    /// (a finished tool call carries label + result together), but a
    /// `.thinking` row that begins a turn reads as the tail of a reasoning
    /// sequence whose agent text/front was dropped, and `.skill` rows are
    /// the tail halves of tool calls in the turn view — so the cutoff
    /// advances past leading `.thinking`/`.skill` rows. `.tool` rows stay
    /// legal leaders (they render standalone).
    fn evictIfNeeded(self: *Transcript, gpa: std.mem.Allocator) void {
        if (self.max_messages == 0) return;
        if (self.messages.items.len <= self.max_messages) return;
        var target = (self.max_messages * retained_target_fraction_num) / retained_target_fraction_den;
        if (target == 0) target = 1;
        if (target >= self.messages.items.len) return;
        var cutoff = self.messages.items.len - target;
        while (cutoff < self.messages.items.len) : (cutoff += 1) {
            switch (self.messages.items[cutoff].kind()) {
                .thinking, .skill => continue,
                else => break,
            }
        }
        if (cutoff == self.messages.items.len) cutoff = self.messages.items.len - target;
        if (cutoff == 0) return;

        const selected_absolute: ?u64 = if (self.selected) |sel| self.absoluteIndex(sel) else null;

        for (self.messages.items[0..cutoff]) |*dropped| {
            dropped.deinit(gpa);
        }
        // Memmove survivors to the front of the SAME backing array, then
        // shrink the slice length without freeing capacity: `items.ptr`
        // stays put, so later append/deinit bookkeeping stays valid, and
        // the tail slots beyond the new length are dead bytes that
        // `shrinkRetainingCapacity` blanks.
        std.mem.copyForwards(Message, self.messages.items[0 .. self.messages.items.len - cutoff], self.messages.items[cutoff..]);
        const new_len = self.messages.items.len - cutoff;
        self.messages.shrinkRetainingCapacity(new_len);
        self.base_index += @intCast(cutoff);

        if (selected_absolute) |sel_abs| {
            if (sel_abs < self.base_index) {
                // The selected message itself was dropped: fall back to the
                // first selectable retained row (or null).
                self.selected = self.nearestSelectable(0);
            } else {
                self.selected = @intCast(self.sliceIndex(sel_abs).?);
            }
        }
        if (self.body_selection) |*sel| {
            if (sel.message_index < self.base_index) {
                self.body_selection = null;
            }
        }
    }

    pub fn select(self: *Transcript, index: u32) void {
        if (self.selected) |current| {
            if (current != index) self.body_selection = null;
        }
        assert(index < self.messages.items.len);
        assert(self.messages.items[index].kind().selectable());
        self.selected = index;
    }

    /// Start or extend the within-body selection by one grapheme in
    /// `direction` (issue #487). A fresh selection anchors at the body start
    /// (right) or end (left); vertical moves step whole lines. Returns true
    /// when the selection changed.
    pub fn extendBodySelection(self: *Transcript, direction: BodySelectionStep) bool {
        const index = self.selected orelse return false;
        if (index >= self.messages.items.len) return false;
        const body = self.messages.items[index].bodyPtr().*;
        if (body.len == 0) return false;

        const sel = self.body_selection orelse BodySelection{
            .message_index = self.absoluteIndex(index),
            .anchor = if (direction == .left) body.len else 0,
            .focus = if (direction == .left) body.len else 0,
        };
        if (sel.message_index != self.absoluteIndex(index)) {
            // Stale selection from another message: restart at the edge.
            self.body_selection = .{
                .message_index = self.absoluteIndex(index),
                .anchor = if (direction == .left) body.len else 0,
                .focus = if (direction == .left) body.len else 0,
            };
            return self.extendBodySelection(direction);
        }
        const moved_focus: usize = switch (direction) {
            .right => @min(nextCodepointBoundary(body, sel.focus), body.len),
            .left => prevCodepointBoundary(body, sel.focus),
            .up => prevLineBoundary(body, sel.focus),
            .down => nextLineBoundary(body, sel.focus),
        };
        if (moved_focus == sel.focus) return false;
        self.body_selection = .{ .message_index = self.absoluteIndex(index), .anchor = sel.anchor, .focus = moved_focus };
        return true;
    }

    pub fn selectFirst(self: *Transcript) void {
        if (self.messages.items.len == 0) {
            self.selected = null;
            return;
        }
        self.selected = self.nearestSelectable(0);
    }

    pub fn selectLast(self: *Transcript) void {
        if (self.messages.items.len == 0) {
            self.selected = null;
            return;
        }
        var index: u32 = @intCast(self.messages.items.len);
        while (index > 0) {
            index -= 1;
            if (self.messages.items[index].kind().selectable()) {
                self.selected = index;
                return;
            }
        }
        self.selected = null;
    }

    /// Drop the startup intro logo (ephemeral UI state, never persisted) once
    /// a real message is about to land. If it stayed, the ListView's upward
    /// back-fill would keep re-showing it — a blank card after suppression —
    /// above the tail until streaming content pushed it off the top.
    pub fn dropIntroLogo(self: *Transcript, gpa: std.mem.Allocator) void {
        if (self.messages.items.len > 0 and self.messages.items[0] == .logo) {
            self.remove(gpa, 0);
        }
    }

    pub fn remove(self: *Transcript, gpa: std.mem.Allocator, index: u32) void {
        assert(index < self.messages.items.len);
        // INVARIANT (#823): `remove` preserves the absolute addressing of
        // every surviving row — it memmoves within the slice WITHOUT
        // advancing `base_index`, so absolute index N still resolves to the
        // same message it named before the removal EXCEPT for rows after
        // the gap, whose absolute indices shift down by one. Long-lived
        // absolute holders (search matches, TurnView) pointing past the
        // removed row must be remapped by the caller; the only production
        // caller is `dropIntroLogo` (slice 0, before any holder exists).
        self.messages.items[index].deinit(gpa);
        _ = self.messages.orderedRemove(index);

        if (self.messages.items.len == 0) {
            self.selected = null;
            return;
        }

        if (self.selected) |selected| {
            self.selected = if (selected == index)
                self.nearestSelectable(@min(index, @as(u32, @intCast(self.messages.items.len - 1))))
            else if (selected > index)
                selected - 1
            else
                selected;
        }
    }

    pub fn startTool(self: *Transcript, gpa: std.mem.Allocator, command: []const u8) !u32 {
        const title = try toolTitle(gpa, command);
        defer gpa.free(title);
        const index: u32 = @intCast(self.messages.items.len);
        const following_tail = self.isFollowingTail();
        try self.messages.append(gpa, .{
            .tool = .{
                .title = try gpa.dupe(u8, title),
                .body = try gpa.dupe(u8, ""),
                .expanded = false,
                .running = true,
            },
        });
        if (MessageKind.tool.selectable() and following_tail) self.selected = index;
        const absolute_new = self.absoluteIndex(index);
        self.evictIfNeeded(gpa);
        return @intCast(self.sliceIndex(absolute_new).?);
    }

    pub fn updateTool(self: *Transcript, gpa: std.mem.Allocator, index: u64, command: []const u8) !void {
        try self.updateToolExpanded(gpa, index, command, null);
    }

    pub fn updateToolExpanded(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u64,
        command: []const u8,
        expanded_command: ?[]const u8,
    ) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .tool);

        const title = try toolTitle(gpa, command);
        errdefer gpa.free(title);
        const expanded_title = if (expanded_command) |value| try toolTitle(gpa, value) else null;
        errdefer if (expanded_title) |value| gpa.free(value);
        const expanded_title_formatted = if (expanded_command) |value|
            try parts_mod.formatExpandedTitle(gpa, value)
        else
            null;
        errdefer if (expanded_title_formatted) |value| gpa.free(value);
        const t = &message.tool;
        gpa.free(t.title);
        if (t.expanded_title) |value| gpa.free(value);
        if (t.expanded_title_formatted) |value| gpa.free(value);
        t.title = title;
        t.expanded_title = expanded_title;
        t.expanded_title_formatted = expanded_title_formatted;
        message.invalidateRowCache();
    }

    pub fn finishThinking(self: *Transcript, gpa: std.mem.Allocator, index: u64) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .thinking);
        if (std.mem.eql(u8, message.thinking.title, "Thoughts")) return;

        const title = try gpa.dupe(u8, "Thoughts");
        gpa.free(message.thinking.title);
        message.thinking.title = title;
    }

    pub fn finishTool(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u64,
        body: []const u8,
        stderr_body: ?[]const u8,
        failed: bool,
        render: Render,
        duration_ms: u32,
        exit_code: u8,
    ) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .tool);
        const t = &message.tool;
        t.running = false;
        t.duration_ms = duration_ms;
        t.exit_code = exit_code;
        // Display normalization at the ingestion boundary: tabs expand, ANSI
        // sequences and controls are cleaned, so draw, row counting, and the
        // persisted parts all see the same bytes.
        const cleaned = try tools_common.normalizeDisplayText(gpa, body);
        defer gpa.free(cleaned);
        try appendOwned(gpa, &t.body, cleaned);
        if (stderr_body) |stderr| {
            assert(stderr.len > 0);
            const owned = try tools_common.normalizeDisplayText(gpa, stderr);
            if (t.stderr) |existing| gpa.free(existing);
            t.stderr = owned;
        }
        t.failed = failed;
        t.render = render;
        // Rebuild parts from the finalized body. Free prior parts first (and
        // reset to empty so a failing build can't leave a dangling pointer).
        for (t.parts) |*part| part.deinit(gpa);
        if (t.parts.len > 0) gpa.free(t.parts);
        t.parts = &.{};
        t.parts = try parts_mod.buildParts(gpa, t.body, if (render == .diff) .diff else .text);
        message.invalidateRowCache();
    }

    /// Merge `index` into `index - 1` when both are finished, collapsed,
    /// same-tool, same-outcome calls (#500). Returns the merged index or null.
    pub fn mergeConsecutiveTool(self: *Transcript, gpa: std.mem.Allocator, index_absolute: u64) !?u32 {
        const index = self.sliceIndex(index_absolute) orelse return null;
        if (index == 0 or index + 1 != self.messages.items.len) return null;
        const prev_msg = &self.messages.items[index - 1];
        const cur_msg = &self.messages.items[index];
        if (prev_msg.* != .tool or cur_msg.* != .tool) return null;
        const prev = &prev_msg.tool;
        const cur = &cur_msg.tool;
        if (prev.running or cur.running) return null;
        if (prev.expanded or cur.expanded) return null;
        if (prev.failed != cur.failed) return null;

        const prev_name = toolGroupBaseName(prev.title);
        const cur_name = toolGroupBaseName(cur.title);
        if (prev_name.len == 0 or !std.mem.eql(u8, prev_name, cur_name)) return null;

        const cur_item: GroupItem = .{
            .title = try gpa.dupe(u8, cur.title),
            .body = try gpa.dupe(u8, cur.body),
            .stderr = if (cur.stderr) |s| try gpa.dupe(u8, s) else null,
            .failed = cur.failed,
            .render = cur.render,
            .duration_ms = cur.duration_ms,
            .exit_code = cur.exit_code,
        };
        errdefer {
            gpa.free(cur_item.title);
            gpa.free(cur_item.body);
            if (cur_item.stderr) |s| gpa.free(s);
        }

        if (prev.group_items.len == 0) {
            const first_item: GroupItem = .{
                .title = try gpa.dupe(u8, prev.title),
                .body = try gpa.dupe(u8, prev.body),
                .stderr = if (prev.stderr) |s| try gpa.dupe(u8, s) else null,
                .failed = prev.failed,
                .render = prev.render,
                .duration_ms = prev.duration_ms,
                .exit_code = prev.exit_code,
            };
            errdefer {
                gpa.free(first_item.title);
                gpa.free(first_item.body);
                if (first_item.stderr) |s| gpa.free(s);
            }
            const items = try gpa.alloc(GroupItem, 2);
            errdefer gpa.free(items);
            const new_title = try std.fmt.allocPrint(gpa, "{s} · 2 calls", .{prev_name});
            items[0] = first_item;
            items[1] = cur_item;
            gpa.free(prev.title);
            prev.title = new_title;
            prev.group_items = items;
        } else {
            const old_len = prev.group_items.len;
            const new_title = try std.fmt.allocPrint(gpa, "{s} · {d} calls", .{ prev_name, old_len + 1 });
            errdefer gpa.free(new_title);
            const new_items = try gpa.realloc(prev.group_items, old_len + 1);
            new_items[old_len] = cur_item;
            prev.group_items = new_items;
            gpa.free(prev.title);
            prev.title = new_title;
        }
        prev.duration_ms +|= cur.duration_ms;

        var removed = self.messages.pop().?;
        removed.deinit(gpa);
        prev_msg.invalidateRowCache();
        if (self.selected) |sel| {
            if (sel >= self.messages.items.len) self.selected = @intCast(index - 1);
        }
        return @intCast(index - 1);
    }

    pub fn finishSkill(
        self: *Transcript,
        gpa: std.mem.Allocator,
        index: u64,
        body: []const u8,
        failed: bool,
    ) !void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        assert(message.* == .skill);
        try appendOwned(gpa, &message.skill.body, body);
        message.skill.failed = failed;
        message.invalidateRowCache();
    }

    /// Set a message's expanded state, invalidating its cached row count. The
    /// The turn view mutates `expanded` when a tool finishes; route it
    /// through here so the cache stays correct.
    pub fn setExpanded(self: *Transcript, index: u64, value: bool) void {
        const slice = self.sliceIndex(index) orelse return;
        const message = &self.messages.items[slice];
        message.expandedPtr().* = value;
        message.invalidateRowCache();
    }

    pub fn moveSelection(self: *Transcript, direction: enum { previous, next }) void {
        self.body_selection = null;
        if (self.messages.items.len == 0) {
            self.selected = null;
            return;
        }

        const selected = self.selected orelse self.nearestSelectable(0) orelse return;
        self.selected = switch (direction) {
            .previous => self.previousSelectable(selected) orelse selected,
            .next => self.nextSelectable(selected) orelse selected,
        };
    }

    pub fn hasRunningTool(self: *const Transcript) bool {
        for (self.messages.items) |message| {
            if (message != .tool) continue;
            if (message.tool.running) return true;
        }
        return false;
    }

    pub fn stopRunningTools(self: *Transcript) bool {
        var stopped = false;
        for (self.messages.items) |*message| {
            if (message.* != .tool) continue;
            if (!message.tool.running) continue;
            message.tool.running = false;
            stopped = true;
        }
        return stopped;
    }

    pub fn toggleSelected(self: *Transcript) void {
        const selected = self.selected orelse return;
        assert(selected < self.messages.items.len);
        const message = &self.messages.items[selected];
        switch (message.*) {
            .thinking, .tool => {
                message.expandedPtr().* = !message.expandedPtr().*;
                message.invalidateRowCache();
            },
            .skill => if (message.skill.body.len > 0) {
                message.skill.expanded = !message.skill.expanded;
                message.invalidateRowCache();
            },
            .user, .agent, .logo, .status, .notice, .success, .info => {},
        }
    }

    /// Toggle expand/collapse all collapsible blocks (.thinking, .tool, .skill).
    /// If any block is currently collapsed, expand all; otherwise collapse all.
    pub fn toggleAll(self: *Transcript) void {
        var has_collapsed = false;
        for (self.messages.items) |*message| {
            switch (message.*) {
                .thinking, .tool => {
                    if (!message.expandedPtr().*) {
                        has_collapsed = true;
                        break;
                    }
                },
                .skill => if (message.skill.body.len > 0 and !message.skill.expanded) {
                    has_collapsed = true;
                    break;
                },
                else => {},
            }
        }

        const target_expanded = has_collapsed;
        for (self.messages.items) |*message| {
            switch (message.*) {
                .thinking => |*m| {
                    m.expanded = target_expanded;
                    // Expand-all also expands truncated bodies in place (#745),
                    // and collapse-all resets in-place expansion.
                    m.body_expanded_in_place = target_expanded;
                    message.invalidateRowCache();
                },
                .tool => |*t| {
                    t.expanded = target_expanded;
                    if (target_expanded) t.body_expanded_in_place = true;
                    message.invalidateRowCache();
                },
                .skill => if (message.skill.body.len > 0) {
                    message.skill.expanded = target_expanded;
                    message.invalidateRowCache();
                },
                else => {},
            }
        }
    }

    fn nearestSelectable(self: *const Transcript, index: u32) ?u32 {
        assert(self.messages.items.len > 0);
        assert(index < self.messages.items.len);
        if (self.messages.items[index].kind().selectable()) return index;
        if (self.nextSelectable(index)) |next| return next;
        return self.previousSelectable(index);
    }

    fn previousSelectable(self: *const Transcript, index: u32) ?u32 {
        assert(index < self.messages.items.len);
        var current = index;
        while (current > 0) {
            current -= 1;
            if (self.messages.items[current].kind().selectable()) return current;
        }
        return null;
    }

    fn nextSelectable(self: *const Transcript, index: u32) ?u32 {
        assert(index < self.messages.items.len);
        var current = index + 1;
        while (current < self.messages.items.len) : (current += 1) {
            if (self.messages.items[current].kind().selectable()) return @intCast(current);
        }
        return null;
    }
};

fn payloadToMessage(kind: MessageKind, payload: Basic) !Message {
    return switch (kind) {
        .user => .{ .user = payload },
        .agent => .{ .agent = payload },
        .skill => .{ .skill = payload },
        .logo => .{ .logo = payload },
        .thinking => .{ .thinking = payload },
        .status => .{ .status = payload },
        .notice => .{ .notice = payload },
        .success => .{ .success = payload },
        .info => .{ .info = payload },
        .tool => error.InvalidToolRole,
    };
}

/// Compact wall-time label: "890ms", "1.2s", "1m05s", "12m". Falls back to
/// "0s" for unknown (0) durations.
pub fn toolGroupBaseName(title: []const u8) []const u8 {
    const prefix = "🛠  ";
    const trimmed = if (std.mem.startsWith(u8, title, prefix)) title[prefix.len..] else title;
    const before_dot = if (std.mem.indexOf(u8, trimmed, " · ")) |dot_idx| trimmed[0..dot_idx] else trimmed;
    const end = std.mem.indexOfAny(u8, before_dot, " \t(") orelse before_dot.len;
    return before_dot[0..end];
}

pub fn formatToolDuration(buf: []u8, duration_ms: u32) []const u8 {
    if (duration_ms == 0) return "0s";
    if (duration_ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{duration_ms}) catch "0s";
    const seconds: u64 = duration_ms / 1000;
    if (seconds < 60) {
        const tenths: u64 = (duration_ms % 1000) / 100;
        if (tenths == 0) return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch "0s";
        return std.fmt.bufPrint(buf, "{d}.{d}s", .{ seconds, tenths }) catch "0s";
    }
    const minutes: u64 = seconds / 60;
    const rem: u64 = seconds % 60;
    if (minutes < 60) return std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ minutes, rem }) catch "0s";
    return std.fmt.bufPrint(buf, "{d}h{d:0>2}m", .{ minutes / 60, minutes % 60 }) catch "0s";
}

/// Byte offset of the next boundary after `offset` (or `text.len`). Steps by
/// UTF-8 code point — combining-mark clusters move per-mark, which is
/// acceptable for a transient selection overlay.
fn nextCodepointBoundary(text: []const u8, offset: usize) usize {
    if (offset >= text.len) return text.len;
    var next = offset + 1;
    while (next < text.len and (text[next] & 0xC0) == 0x80) : (next += 1) {}
    return next;
}

/// Byte offset of the previous boundary before `offset` (or 0).
fn prevCodepointBoundary(text: []const u8, offset: usize) usize {
    if (offset == 0) return 0;
    var candidate = offset - 1;
    while (candidate > 0 and (text[candidate] & 0xC0) == 0x80) : (candidate -= 1) {}
    return candidate;
}

/// Byte offset of the start of the previous line. From a line start, moves
/// to the start of the line ABOVE (the newline ending it is excluded from
/// the search); from mid-line, to the current line's start.
fn prevLineBoundary(text: []const u8, offset: usize) usize {
    var limit = @min(offset, text.len);
    if (limit > 0 and text[limit - 1] == '\n') limit -= 1;
    const newline = std.mem.lastIndexOfScalar(u8, text[0..limit], '\n') orelse return 0;
    return newline + 1;
}

/// Byte offset just past the current line's `\n` (or `text.len`).
fn nextLineBoundary(text: []const u8, offset: usize) usize {
    const newline = std.mem.indexOfScalarPos(u8, text, @min(offset, text.len), '\n') orelse return text.len;
    return newline + 1;
}

fn appendOwned(gpa: std.mem.Allocator, target: *[]u8, suffix: []const u8) !void {
    if (suffix.len == 0) return;
    // `realloc` grows the buffer in place when the allocator's size class has
    // room, so streaming deltas don't recopy the whole (ever-growing) body on
    // every append. A fresh alloc + memcpy here is O(N) per delta — O(N²) over
    // a long response, the main driver of mid-stream slowdown.
    const old_len = target.len;
    const joined = try gpa.realloc(target.*, old_len + suffix.len);
    @memcpy(joined[old_len..], suffix);
    target.* = joined;
}

pub fn toolTitle(gpa: std.mem.Allocator, command: []const u8) ![]u8 {
    return try std.fmt.allocPrint(gpa, "🛠  {s}", .{command});
}

/// Test-only flat view of a `Message`. The TUI tests access fields like
/// `message.body` directly; with the union shape, those become
/// variant-specific. The mirror reconstructs the flat view for tests that
/// don't care which variant they're inspecting. Not for production use.
pub const Mirror = struct {
    kind: MessageKind,
    title: []const u8,
    body: []const u8,
    expanded: bool,
    failed: bool,
    tool_running: bool,
    tool_render: Render,
    tool_expanded_title: ?[]const u8,
    stderr_body: ?[]const u8,
};

test "containsText searches only user/agent/notice bodies" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .user, "user", "NEEDLE from user");
    _ = try transcript.append(gpa, .agent, "agent", "agent NEEDLE body");
    _ = try transcript.append(gpa, .notice, "notice", "notice NEEDLE body");
    try std.testing.expect(transcript.containsText("NEEDLE"));

    // Every other variant must be invisible to the probe — widening the
    // variant set flips negative assertions across the TUI tests.
    _ = try transcript.append(gpa, .thinking, "thinking", "NEEDLE_THINKING");
    _ = try transcript.append(gpa, .skill, "skill", "NEEDLE_SKILL");
    _ = try transcript.append(gpa, .status, "status", "NEEDLE_STATUS");
    _ = try transcript.append(gpa, .success, "success", "NEEDLE_SUCCESS");
    _ = try transcript.append(gpa, .info, "info", "NEEDLE_INFO");
    _ = try transcript.append(gpa, .logo, "logo", "NEEDLE_LOGO");
    _ = try transcript.appendTool(gpa, "tool", "NEEDLE_TOOL", false);

    try std.testing.expect(!transcript.containsText("NEEDLE_THINKING"));
    try std.testing.expect(!transcript.containsText("NEEDLE_SKILL"));
    try std.testing.expect(!transcript.containsText("NEEDLE_STATUS"));
    try std.testing.expect(!transcript.containsText("NEEDLE_SUCCESS"));
    try std.testing.expect(!transcript.containsText("NEEDLE_INFO"));
    try std.testing.expect(!transcript.containsText("NEEDLE_LOGO"));
    try std.testing.expect(!transcript.containsText("NEEDLE_TOOL"));
    // Positives still hold after the excluded variants were appended.
    try std.testing.expect(transcript.containsText("NEEDLE"));
}

test "thinking and tool messages are compact until toggled" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .thinking, "thinking", "one two three four");
    try std.testing.expect(!transcript.messages.items[0].thinking.expanded);
    transcript.toggleSelected();
    try std.testing.expect(transcript.messages.items[0].thinking.expanded);
}

test "selectLast selects last selectable before status tail" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .agent, "agent", "one");
    _ = try transcript.append(gpa, .status, "status", "loading");
    transcript.selected = null;

    transcript.selectLast();

    try std.testing.expectEqual(@as(?u32, 0), transcript.selected);
}

test "consecutive tools remain separate messages" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const first = try transcript.startTool(gpa, "ls");
    try transcript.finishTool(gpa, transcript.absoluteIndex(first), "ls\n", null, false, .plain, 0, 0);
    const second = try transcript.startTool(gpa, "pwd");
    try std.testing.expect(first != second);
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.items.len);
    try std.testing.expectEqualStrings("🛠  ls", transcript.messages.items[0].tool.title);
    try std.testing.expectEqualStrings("🛠  pwd", transcript.messages.items[1].tool.title);
    try std.testing.expect(!transcript.messages.items[0].tool.expanded);
    try std.testing.expect(!transcript.messages.items[1].tool.expanded);
}

test "remove keeps selection in range" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .user, "you", "one");
    _ = try transcript.append(gpa, .agent, "agent", "two");
    transcript.remove(gpa, 1);

    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    try std.testing.expectEqual(@as(u32, 0), transcript.selected.?);
}

test "finishTool builds a json part and sets render" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "curl");
    try transcript.finishTool(gpa, transcript.absoluteIndex(index), "{\"a\":1}", null, false, .plain, 0, 0);
    const t = &transcript.messages.items[index].tool;
    try std.testing.expectEqual(Render.plain, t.render);
    try std.testing.expectEqual(@as(usize, 1), t.parts.len);
    try std.testing.expect(parts_mod.PartKind.json == t.parts[0].kind);
    // JSON body is pretty-printed into the part text.
    try std.testing.expect(std.mem.indexOf(u8, t.parts[0].text, "\n") != null);
}

test "diff render yields a single diff part" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "git diff");
    try transcript.finishTool(gpa, transcript.absoluteIndex(index), "+ added\n- removed", null, false, .diff, 0, 0);
    const t = &transcript.messages.items[index].tool;
    try std.testing.expectEqual(Render.diff, t.render);
    try std.testing.expectEqual(@as(usize, 1), t.parts.len);
    try std.testing.expect(parts_mod.PartKind.diff == t.parts[0].kind);
}

test "updateToolExpanded formats JSON args into expanded_title_formatted" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.startTool(gpa, "greet");
    try transcript.updateToolExpanded(gpa, transcript.absoluteIndex(index), "greet", "greet {\"name\":\"x\"}");
    const t = &transcript.messages.items[index].tool;
    try std.testing.expect(t.expanded_title_formatted != null);
    try std.testing.expect(std.mem.startsWith(u8, t.expanded_title_formatted.?, "greet {"));
    try std.testing.expect(std.mem.indexOf(u8, t.expanded_title_formatted.?, "\n") != null);
    // The raw expanded_title is deliberately untouched (toolDisplayMatches reads it).
    try std.testing.expectEqualStrings("🛠  greet {\"name\":\"x\"}", t.expanded_title.?);
}

test "dropIntroLogo removes only a leading logo and keeps later messages stable" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .logo, "logo", "");
    _ = try transcript.append(gpa, .user, "you", "hello");
    _ = try transcript.append(gpa, .agent, "agent", "hi");

    transcript.dropIntroLogo(gpa);
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.items.len);
    try std.testing.expect(transcript.messages.items[0] == .user);
    try std.testing.expectEqualStrings("hello", transcript.messages.items[0].user.body);
    try std.testing.expect(transcript.messages.items[1] == .agent);

    // A transcript without a leading logo is a no-op, however many times called.
    transcript.dropIntroLogo(gpa);
    transcript.dropIntroLogo(gpa);
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.items.len);
}

test "appendTool builds a json part from a JSON resume body" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.appendTool(gpa, "curl", "{\"ok\":true}", false);
    const t = &transcript.messages.items[index].tool;
    try std.testing.expectEqual(@as(usize, 1), t.parts.len);
    try std.testing.expect(parts_mod.PartKind.json == t.parts[0].kind);
}

test "toggleAll expands and collapses all tool and thinking blocks" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.appendTool(gpa, "curl", "{\"ok\":true}", false);
    _ = try transcript.append(gpa, .thinking, "thinking", "reasoning");

    // Initially both are collapsed
    try std.testing.expect(!transcript.messages.items[0].tool.expanded);
    try std.testing.expect(!transcript.messages.items[1].thinking.expanded);

    // toggleAll expands all
    transcript.toggleAll();
    try std.testing.expect(transcript.messages.items[0].tool.expanded);
    try std.testing.expect(transcript.messages.items[1].thinking.expanded);

    // toggleAll again collapses all
    transcript.toggleAll();
    try std.testing.expect(!transcript.messages.items[0].tool.expanded);
    try std.testing.expect(!transcript.messages.items[1].thinking.expanded);
}

test "formatToolDuration formats compact labels" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0s", formatToolDuration(&buf, 0));
    try std.testing.expectEqualStrings("890ms", formatToolDuration(&buf, 890));
    try std.testing.expectEqualStrings("1.2s", formatToolDuration(&buf, 1200));
    try std.testing.expectEqualStrings("2s", formatToolDuration(&buf, 2000));
    try std.testing.expectEqualStrings("1m05s", formatToolDuration(&buf, 65_000));
    try std.testing.expectEqualStrings("1h05m", formatToolDuration(&buf, 3_900_000));
}

test "tool title suffix shows duration and non-zero exit" {
    const title = try std.testing.allocator.dupe(u8, "bash");
    const body = try std.testing.allocator.dupe(u8, "");
    defer std.testing.allocator.free(title);
    defer std.testing.allocator.free(body);
    var view: ToolView = .{ .title = title, .body = body };
    var buf: [128]u8 = undefined;

    // Running tools and unknown durations carry no suffix.
    try std.testing.expectEqual(@as(?[]const u8, null), view.titleSuffix(&buf));
    view.running = false;
    try std.testing.expectEqual(@as(?[]const u8, null), view.titleSuffix(&buf));

    view.duration_ms = 1200;
    try std.testing.expectEqualStrings(" · 1.2s", view.titleSuffix(&buf).?);
    try std.testing.expectEqualStrings("bash · 1.2s", view.titledWithSuffix(&buf, "bash"));

    view.failed = true;
    view.exit_code = 2;
    try std.testing.expectEqualStrings(" · exit 2 · 1.2s", view.titleSuffix(&buf).?);
}

test "body selection extends by code point and line and clears on navigation" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .agent, "agent", "first line\nsecond line");
    transcript.select(index);

    // Shift+Right: anchor at 0, focus advances by one code point.
    try std.testing.expect(transcript.extendBodySelection(.right));
    const selection = transcript.body_selection.?;
    try std.testing.expectEqual(@as(usize, 0), selection.anchor);
    try std.testing.expectEqual(@as(usize, 1), selection.focus);

    // CJK moves two bytes per step.
    try std.testing.expect(transcript.extendBodySelection(.right));
    var selection2 = transcript.body_selection.?;
    try std.testing.expectEqual(@as(usize, 2), selection2.range()[1]);

    // Shift+Down jumps to the next line start; Shift+Up returns to 0.
    try std.testing.expect(transcript.extendBodySelection(.down));
    const selection3 = transcript.body_selection.?;
    try std.testing.expectEqual(@as(usize, "first line\n".len), selection3.range()[1]);
    try std.testing.expect(transcript.extendBodySelection(.up));
    try std.testing.expectEqual(@as(usize, 0), transcript.body_selection.?.range()[1]);

    // Navigating away clears the selection.
    transcript.moveSelection(.next);
    try std.testing.expect(transcript.body_selection == null);
}

test "extendBodySelection anchors from the end when stepping left" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const index = try transcript.append(gpa, .user, "user", "tail");
    transcript.select(index);
    try std.testing.expect(transcript.extendBodySelection(.left));
    const selection = transcript.body_selection.?;
    try std.testing.expectEqual(@as(usize, "tail".len), selection.anchor);
    try std.testing.expectEqual(@as(usize, "tail".len - 1), selection.focus);
    try std.testing.expectEqualStrings("l", bodySlice(transcript, index, selection));
}

fn bodySlice(transcript: Transcript, index: u32, selection: BodySelection) []const u8 {
    const range = selection.range();
    const body = transcript.messages.items[index].bodyPtr().*;
    return body[range[0]..range[1]];
}

test "mergeConsecutiveTool groups consecutive collapsed same-tool same-outcome calls" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    const idx0 = try transcript.startTool(gpa, "bash ls");
    try transcript.finishTool(gpa, transcript.absoluteIndex(idx0), "ok", null, false, .shell, 100, 0);
    transcript.setExpanded(transcript.absoluteIndex(idx0), false);

    const idx1 = try transcript.startTool(gpa, "bash pwd");
    try transcript.finishTool(gpa, transcript.absoluteIndex(idx1), "/tmp", null, false, .shell, 200, 0);
    transcript.setExpanded(transcript.absoluteIndex(idx1), false);

    const merged = try transcript.mergeConsecutiveTool(gpa, transcript.absoluteIndex(idx1));
    try std.testing.expectEqual(@as(?u32, idx0), merged);
    try std.testing.expectEqual(@as(usize, 1), transcript.messages.items.len);
    const tv = transcript.messages.items[0].tool;
    try std.testing.expectEqual(@as(usize, 2), tv.group_items.len);
    try std.testing.expectEqual(@as(u32, 300), tv.duration_ms);
    try std.testing.expect(std.mem.indexOf(u8, tv.title, "2 calls") != null);
}

test "toggleAll expands truncated bodies in place when expanding" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{};
    defer transcript.deinit(gpa);

    _ = try transcript.append(gpa, .thinking, "thinking", "a\nb\nc");
    // Thinking is appended collapsed; ensure a known starting state.
    transcript.messages.items[0].thinking.expanded = false;
    transcript.messages.items[0].thinking.body_expanded_in_place = false;

    // Expanding all also expands truncated bodies in place (#745).
    transcript.toggleAll();
    try std.testing.expect(transcript.messages.items[0].thinking.expanded);
    try std.testing.expect(transcript.messages.items[0].thinking.body_expanded_in_place);
}

test "eviction drops front whole messages and tracks base_index" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);

    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expectEqual(@as(usize, 8), transcript.messages.items.len);
    try std.testing.expectEqual(@as(u64, 0), transcript.hiddenCount());

    // Append past the cap: one batch trim to 6 (3/4 of 8), dropping the
    // three oldest rows; the dropped bodies are freed (leak-checked).
    _ = try transcript.append(gpa, .agent, "agent", "msg8");
    try std.testing.expectEqual(@as(usize, 6), transcript.messages.items.len);
    try std.testing.expectEqual(@as(u64, 3), transcript.base_index);
    try std.testing.expectEqual(@as(u64, 3), transcript.hiddenCount());
    try std.testing.expectEqualStrings("msg3", transcript.messages.items[0].mirror().body);
    try std.testing.expectEqual(@as(u64, 8), transcript.absoluteIndex(5));
    try std.testing.expectEqual(@as(?usize, 0), transcript.sliceIndex(3));
    try std.testing.expectEqual(@as(?usize, null), transcript.sliceIndex(2));
    try std.testing.expectEqual(@as(?usize, null), transcript.sliceIndex(9));
}

test "eviction never leaves an orphaned thinking or skill row at the front" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);

    // Sequences mimic a turn: agent text, thinking, then a skill tail.
    _ = try transcript.append(gpa, .agent, "agent", "a0");
    _ = try transcript.append(gpa, .thinking, "Thoughts", "t1");
    _ = try transcript.append(gpa, .thinking, "Thoughts", "t2");
    _ = try transcript.append(gpa, .skill, "[SKILL] x", "");
    _ = try transcript.append(gpa, .agent, "agent", "a4");
    _ = try transcript.append(gpa, .user, "you", "u5");
    _ = try transcript.append(gpa, .agent, "agent", "a6");
    _ = try transcript.append(gpa, .agent, "agent", "a7");

    _ = try transcript.append(gpa, .agent, "agent", "a8");
    // Raw cutoff would land on thinking t2 (len 9 - target 6 = 3 keeps
    // skill; boundary advances past skill to a4).
    try std.testing.expect(transcript.messages.items[0].kind() != .thinking);
    try std.testing.expect(transcript.messages.items[0].kind() != .skill);
    try std.testing.expectEqualStrings("a4", transcript.messages.items[0].mirror().body);
    try std.testing.expectEqual(@as(u64, 4), transcript.hiddenCount());
}

test "eviction re-bases selected and clears dropped body selection" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);

    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    transcript.select(5);
    try std.testing.expect(transcript.extendBodySelection(.right));
    try std.testing.expect(transcript.body_selection != null);
    try std.testing.expectEqual(@as(u64, 5), transcript.body_selection.?.message_index);

    _ = try transcript.append(gpa, .agent, "agent", "msg8");
    // Selected (absolute 5) survives the drop of 0..2 and shifts to slice 2.
    try std.testing.expectEqual(@as(?u32, 2), transcript.selected);
    try std.testing.expectEqualStrings("msg5", transcript.messages.items[2].mirror().body);
    // Body selection is absolute, so it survives untouched.
    try std.testing.expectEqual(@as(u64, 5), transcript.body_selection.?.message_index);
    try std.testing.expect(transcript.isFollowingTail() == false);

    // Now select the front row and push it out: selection falls back to the
    // first selectable retained row and the body selection clears.
    transcript.select(0);
    try std.testing.expect(transcript.extendBodySelection(.right));
    for (9..13) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.hiddenCount() > 3);
    try std.testing.expect(transcript.selected != null);
    try std.testing.expectEqual(@as(u64, transcript.hiddenCount()), transcript.absoluteIndex(transcript.selected.?));
    try std.testing.expect(transcript.body_selection == null);
}

test "following-tail selection survives eviction of the tail" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);

    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try std.testing.expect(transcript.isFollowingTail());
    _ = try transcript.append(gpa, .agent, "agent", "msg8");
    try std.testing.expect(transcript.isFollowingTail());
    try std.testing.expectEqualStrings("msg8", transcript.messages.items[transcript.selected.?].mirror().body);
}

test "absolute patch APIs hit the right message after eviction and no-op when evicted" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);

    const tool_idx = try transcript.startTool(gpa, "ls");
    const tool_abs = transcript.absoluteIndex(tool_idx);
    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    // The tool row (absolute 0) was evicted by the batch trim: patching it
    // is a safe no-op, and appending deltas to a dead agent index is too.
    try std.testing.expect(transcript.sliceIndex(tool_abs) == null);
    try transcript.updateToolExpanded(gpa, tool_abs, "pwd", null);
    try transcript.finishTool(gpa, tool_abs, "out", null, false, .plain, 0, 0);
    try transcript.appendAgentDelta(gpa, 0, "late");

    // A surviving tool patched by absolute index lands on the right row even
    // after further front eviction.
    const tool2_idx = try transcript.startTool(gpa, "pwd");
    const tool2_abs = transcript.absoluteIndex(tool2_idx);
    for (0..3) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "tail{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    try transcript.finishTool(gpa, tool2_abs, "done", null, false, .plain, 0, 0);
    const slice2 = transcript.sliceIndex(tool2_abs).?;
    try std.testing.expectEqualStrings("done", transcript.messages.items[slice2].tool.body);
}

test "insert at the front never panics when eviction drops the inserted row (#823)" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .{ .max_messages = 8 };
    defer transcript.deinit(gpa);
    for (0..8) |i| {
        var buf: [16]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "msg{d}", .{i});
        _ = try transcript.append(gpa, .agent, "agent", body);
    }
    // Inserting at slice 0 makes len 9 > cap: the batch trim drops the
    // front rows including the just-inserted one. This must not panic on
    // resolving the inserted row's post-eviction slice index.
    const idx = try transcript.insert(gpa, 0, .agent, "agent", "inserted");
    // The trim dropped 3 front rows (inserted + msg0 + msg1): base advanced
    // by 3, the inserted row is gone, and the fallback names slice 0.
    try std.testing.expectEqual(@as(u64, 3), transcript.base_index);
    try std.testing.expect(transcript.sliceIndex(@as(u64, 0)) == null);
    try std.testing.expectEqual(@as(u32, 0), idx);
    try std.testing.expectEqualStrings("msg2", transcript.messages.items[idx].mirror().body);
}
