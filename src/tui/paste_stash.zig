//! Paste-collapse stash for large prompt pastes (issue #509).
//!
//! Pastes exceeding `line_threshold` lines or `byte_threshold` bytes insert a
//! compact `[Pasted N lines]` placeholder into the prompt `TextField` while
//! stashing the full normalized text here. On submit (`beginSubmit` or
//! `enqueueSubmit`), `expandAndClear` swaps every placeholder back to its full
//! text so prompt history, session persistence, and the LLM receive the full
//! content.

const std = @import("std");

pub const line_threshold: usize = 10;
pub const byte_threshold: usize = 512;

pub const Entry = struct {
    placeholder: []u8,
    full_text: []u8,
    start: usize = 0,
};

pub fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 1;
    for (text) |b| {
        if (b == '\n') count += 1;
    }
    return count;
}

pub fn shouldCollapse(text: []const u8) bool {
    return lineCount(text) > line_threshold or text.len > byte_threshold;
}

pub const PasteStash = struct {
    entries: std.ArrayList(Entry) = .empty,
    next_id: usize = 1,
    /// Identity of the last text `syncWithText` reconciled against, so a
    /// repeat sync over unchanged text is an O(1) hash compare instead of
    /// an O(entries × text) `indexOfPos` scan on every key (#815.8). The
    /// address is deliberately NOT part of the key: callers dupe the prompt
    /// into a fresh transient slice for each sync, so pinning the pointer
    /// would miss on unchanged text and defeat the cache (#858.5). A
    /// wyhash+length collision would skip a needed resync until the text
    /// next changes — the same accepted risk as the codebase's other
    /// wyhash handles (`auth/store.zig`, `search.zig`). `valid` is false
    /// until the first sync and after any `stashAt`/`clear`, which change
    /// the entry set a cached verdict was computed against.
    last_sync_valid: bool = false,
    last_sync_hash: u64 = 0,
    last_sync_len: usize = 0,

    pub fn deinit(self: *PasteStash, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    pub fn clear(self: *PasteStash, gpa: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            gpa.free(entry.placeholder);
            gpa.free(entry.full_text);
        }
        self.entries.clearRetainingCapacity();
        self.last_sync_valid = false;
    }

    /// Stash `full_text` and return its borrowed placeholder slice (valid
    /// until `clear`/`deinit`).
    pub fn stash(self: *PasteStash, gpa: std.mem.Allocator, full_text: []const u8) ![]const u8 {
        return self.stashAt(gpa, full_text, "", 0);
    }

    /// Stash `full_text` at `insert_pos` in `current_text`, ensuring the
    /// generated placeholder does not collide with any existing stash entry or
    /// literal text already present in `current_text`.
    pub fn stashAt(
        self: *PasteStash,
        gpa: std.mem.Allocator,
        full_text: []const u8,
        current_text: []const u8,
        insert_pos: usize,
    ) ![]const u8 {
        const lines = lineCount(full_text);
        const base = try std.fmt.allocPrint(gpa, "[Pasted {d} lines]", .{lines});
        const placeholder = if (self.hasCollision(base, current_text)) blk: {
            gpa.free(base);
            while (true) {
                const id = self.next_id;
                self.next_id += 1;
                const candidate = try std.fmt.allocPrint(gpa, "[Pasted {d} lines #{d}]", .{ lines, id });
                if (!self.hasCollision(candidate, current_text)) break :blk candidate;
                gpa.free(candidate);
            }
        } else base;
        errdefer gpa.free(placeholder);

        const owned_full = try gpa.dupe(u8, full_text);
        errdefer gpa.free(owned_full);

        for (self.entries.items) |*entry| {
            if (entry.start >= insert_pos) entry.start += placeholder.len;
        }

        try self.entries.append(gpa, .{
            .placeholder = placeholder,
            .full_text = owned_full,
            .start = insert_pos,
        });
        // A new entry invalidates any cached sync verdict: the next
        // `syncWithText` must reconcile it even over text whose hash matches.
        self.last_sync_valid = false;
        return placeholder;
    }

    fn hasCollision(self: *const PasteStash, needle: []const u8, current_text: []const u8) bool {
        if (self.hasPlaceholder(needle)) return true;
        return std.mem.indexOf(u8, current_text, needle) != null;
    }

    fn hasPlaceholder(self: *const PasteStash, needle: []const u8) bool {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.placeholder, needle)) return true;
        }
        return false;
    }

    /// Reconcile stashed entries against the current prompt `text`: evict any
    /// entry whose placeholder is no longer present in `text`, and update
    /// tracked positions for surviving entries.
    ///
    /// Hot path (#815.8): `routeKeySyncPasteStash` calls this before every
    /// key and `input_undo` on tick/undo/redo, so unchanged text — the
    /// common case while typing around a paste — short-circuits on the
    /// cached wyhash+length+address of the last synced text. Callers only
    /// invoke this when entries exist; an empty stash records no verdict.
    pub fn syncWithText(self: *PasteStash, gpa: std.mem.Allocator, text: []const u8) void {
        if (self.entries.items.len == 0) return;
        const text_hash = std.hash.Wyhash.hash(0, text);
        if (self.last_sync_valid and
            self.last_sync_hash == text_hash and
            self.last_sync_len == text.len)
        {
            return;
        }
        defer {
            self.last_sync_valid = true;
            self.last_sync_hash = text_hash;
            self.last_sync_len = text.len;
        }
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const entry = &self.entries.items[i];
            if (findClosestOccurrence(text, entry.placeholder, entry.start)) |pos| {
                entry.start = pos;
                i += 1;
            } else {
                const removed = self.entries.orderedRemove(i);
                gpa.free(removed.placeholder);
                gpa.free(removed.full_text);
            }
        }
    }

    fn findClosestOccurrence(text: []const u8, needle: []const u8, hint_pos: usize) ?usize {
        if (needle.len == 0 or needle.len > text.len) return null;
        var best: ?usize = null;
        var best_dist: usize = std.math.maxInt(usize);
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, text, search_from, needle)) |pos| {
            const dist = if (pos >= hint_pos) pos - hint_pos else hint_pos - pos;
            if (dist < best_dist) {
                best_dist = dist;
                best = pos;
            }
            search_from = pos + needle.len;
        }
        return best;
    }

    /// Replace each stashed entry's bound placeholder in `raw` with its full
    /// text and return an owned expanded slice, leaving the stash intact.
    /// Callers that may still fail after expanding (queue full, editor launch)
    /// use this so the placeholder is never lost on a failed operation (#858).
    /// Each entry expands at most once so literal placeholder text typed
    /// elsewhere is not substituted.
    pub fn expand(self: *const PasteStash, gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
        if (self.entries.items.len == 0) return gpa.dupe(u8, raw);

        const Span = struct {
            start: usize,
            end: usize,
            full_text: []const u8,
        };
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);

        for (self.entries.items) |entry| {
            const p = entry.placeholder;
            if (p.len == 0 or p.len > raw.len) continue;
            // Prefer the exact tracked position if it matches and doesn't overlap.
            var chosen: ?usize = null;
            if (entry.start + p.len <= raw.len and std.mem.eql(u8, raw[entry.start .. entry.start + p.len], p)) {
                var overlaps = false;
                for (spans.items) |s| {
                    if (entry.start < s.end and entry.start + p.len > s.start) {
                        overlaps = true;
                        break;
                    }
                }
                if (!overlaps) chosen = entry.start;
            }
            if (chosen == null) {
                var best_dist: usize = std.math.maxInt(usize);
                var search_from: usize = 0;
                while (std.mem.indexOfPos(u8, raw, search_from, p)) |pos| {
                    var overlaps = false;
                    for (spans.items) |s| {
                        if (pos < s.end and pos + p.len > s.start) {
                            overlaps = true;
                            break;
                        }
                    }
                    if (!overlaps) {
                        const dist = if (pos >= entry.start) pos - entry.start else entry.start - pos;
                        if (dist < best_dist) {
                            best_dist = dist;
                            chosen = pos;
                        }
                    }
                    search_from = pos + p.len;
                }
            }
            if (chosen) |start| {
                try spans.append(gpa, .{
                    .start = start,
                    .end = start + p.len,
                    .full_text = entry.full_text,
                });
            }
        }

        if (spans.items.len == 0) return gpa.dupe(u8, raw);

        std.mem.sort(Span, spans.items, {}, struct {
            fn lessThan(_: void, a: Span, b: Span) bool {
                return a.start < b.start;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var pos: usize = 0;
        for (spans.items) |span| {
            if (span.start < pos) continue;
            try out.appendSlice(gpa, raw[pos..span.start]);
            try out.appendSlice(gpa, span.full_text);
            pos = span.end;
        }
        try out.appendSlice(gpa, raw[pos..]);
        return out.toOwnedSlice(gpa);
    }

    /// Expand and then clear the stash. Submit paths that have committed the
    /// expanded prompt use this; every other caller uses `expand`.
    pub fn expandAndClear(self: *PasteStash, gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
        defer self.clear(gpa);
        return self.expand(gpa, raw);
    }

    /// An owned deep copy of the stash at one prompt state. Undo/redo keeps
    /// one of these per snapshot so an undone paste can be restored with its
    /// full text instead of a literal placeholder (#858.2).
    pub const Saved = struct {
        entries: []Entry,
        next_id: usize,
    };

    pub fn capture(self: *const PasteStash, gpa: std.mem.Allocator) !?Saved {
        if (self.entries.items.len == 0) return null;
        const entries = try gpa.alloc(Entry, self.entries.items.len);
        errdefer gpa.free(entries);
        var copied: usize = 0;
        errdefer for (entries[0..copied]) |entry| {
            gpa.free(entry.placeholder);
            gpa.free(entry.full_text);
        };
        for (self.entries.items, 0..) |entry, i| {
            entries[i] = .{
                .placeholder = try gpa.dupe(u8, entry.placeholder),
                .full_text = try gpa.dupe(u8, entry.full_text),
                .start = entry.start,
            };
            copied += 1;
        }
        return .{ .entries = entries, .next_id = self.next_id };
    }

    /// Replace the live stash with copies of `saved`, so the saved entries
    /// stay owned by their snapshot and can be restored repeatedly.
    pub fn restore(self: *PasteStash, gpa: std.mem.Allocator, saved: ?Saved) !void {
        self.clear(gpa);
        if (saved) |snap| {
            errdefer self.clear(gpa);
            for (snap.entries) |entry| {
                try self.entries.append(gpa, .{
                    .placeholder = try gpa.dupe(u8, entry.placeholder),
                    .full_text = try gpa.dupe(u8, entry.full_text),
                    .start = entry.start,
                });
            }
            self.next_id = snap.next_id;
        }
    }

    pub fn freeSaved(gpa: std.mem.Allocator, saved: ?Saved) void {
        if (saved) |snap| {
            for (snap.entries) |entry| {
                gpa.free(entry.placeholder);
                gpa.free(entry.full_text);
            }
            gpa.free(snap.entries);
        }
    }

    /// If `cursor` lies inside or immediately at the right edge of a stashed
    /// placeholder in `text`, return its `[start, end)` byte span so Backspace
    /// can delete the placeholder atomically.
    pub fn placeholderSpanAtBackspace(
        self: *const PasteStash,
        text: []const u8,
        cursor: usize,
    ) ?struct { start: usize, end: usize } {
        if (cursor == 0 or cursor > text.len) return null;
        var best: ?struct { start: usize, end: usize, dist: usize } = null;
        for (self.entries.items) |entry| {
            var search_from: usize = 0;
            while (std.mem.indexOfPos(u8, text, search_from, entry.placeholder)) |start| {
                const end = start + entry.placeholder.len;
                if (cursor > start and cursor <= end) {
                    const dist = if (start >= entry.start) start - entry.start else entry.start - start;
                    if (best == null or dist < best.?.dist) {
                        best = .{ .start = start, .end = end, .dist = dist };
                    }
                }
                search_from = end;
            }
        }
        if (best) |b| return .{ .start = b.start, .end = b.end };
        return null;
    }
};

test "shouldCollapse respects line and byte thresholds" {
    try std.testing.expect(!shouldCollapse("hello\nworld"));
    try std.testing.expect(!shouldCollapse("1\n2\n3\n4\n5\n6\n7\n8\n9\n10"));
    try std.testing.expect(shouldCollapse("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11"));

    const small = "a" ** 512;
    const large = "a" ** 513;
    try std.testing.expect(!shouldCollapse(small));
    try std.testing.expect(shouldCollapse(large));
}

test "PasteStash stash, expandAndClear, and placeholderSpanAtBackspace" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    const p1 = try stash.stash(gpa, "line1\nline2\nline3");
    try std.testing.expectEqualStrings("[Pasted 3 lines]", p1);
    const p2 = try stash.stash(gpa, "a\nb\nc");
    try std.testing.expectEqualStrings("[Pasted 3 lines #1]", p2);

    const raw = "prefix [Pasted 3 lines] mid [Pasted 3 lines #1] suffix";
    const span = stash.placeholderSpanAtBackspace(raw, "prefix [Pasted 3 lines]".len).?;
    try std.testing.expectEqual(@as(usize, 7), span.start);
    try std.testing.expectEqual("prefix [Pasted 3 lines]".len, span.end);

    const expanded = try stash.expandAndClear(gpa, raw);
    defer gpa.free(expanded);
    try std.testing.expectEqualStrings("prefix line1\nline2\nline3 mid a\nb\nc suffix", expanded);
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items.len);
}

test "PasteStash avoids colliding with literal placeholder text and evicts deleted entries" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    // User typed literal "[Pasted 3 lines]" before pasting a 3-line block.
    const existing = "[Pasted 3 lines] ";
    const p1 = try stash.stashAt(gpa, "real\nsecond\nthird", existing, existing.len);
    try std.testing.expectEqualStrings("[Pasted 3 lines #1]", p1);

    const combined = "[Pasted 3 lines] [Pasted 3 lines #1]";
    // Backspacing inside the earlier literal text must NOT trigger atomic delete.
    try std.testing.expect(stash.placeholderSpanAtBackspace(combined, "[Pasted 3 lines]".len) == null);
    // Backspacing inside the real placeholder selects only the second span.
    const span = stash.placeholderSpanAtBackspace(combined, combined.len).?;
    try std.testing.expectEqual(@as(usize, existing.len), span.start);
    try std.testing.expectEqual(combined.len, span.end);

    // Expanding leaves the literal prefix untouched and expands only the stashed entry.
    const expanded = try stash.expandAndClear(gpa, combined);
    defer gpa.free(expanded);
    try std.testing.expectEqualStrings("[Pasted 3 lines] real\nsecond\nthird", expanded);

    // Simulate Ctrl+U deleting a placeholder, then typing literal text again.
    _ = try stash.stashAt(gpa, "secret\npaste\nbody", "", 0);
    stash.syncWithText(gpa, "");
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items.len);
    const literal_after_clear = try stash.expandAndClear(gpa, "[Pasted 3 lines]");
    defer gpa.free(literal_after_clear);
    try std.testing.expectEqualStrings("[Pasted 3 lines]", literal_after_clear);
}

test "PasteStash syncWithText skips unchanged text and resyncs on change (#815.8)" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    _ = try stash.stashAt(gpa, "one\ntwo\nthree", "", 0);
    const base = "[Pasted 3 lines] tail";
    stash.syncWithText(gpa, base);
    try std.testing.expect(stash.last_sync_valid);
    try std.testing.expectEqual(@as(usize, 1), stash.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items[0].start);

    // Unchanged text (same slice) short-circuits: starts are preserved and
    // no entry is evicted, even though a full scan would find the same.
    stash.syncWithText(gpa, base);
    try std.testing.expectEqual(@as(usize, 1), stash.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items[0].start);

    // Changed text (placeholder shifted right) resyncs the tracked start.
    const shifted = "xx [Pasted 3 lines] tail";
    stash.syncWithText(gpa, shifted);
    try std.testing.expectEqual(@as(usize, 3), stash.entries.items[0].start);

    // Changed text without the placeholder evicts the entry.
    stash.syncWithText(gpa, "no placeholder here");
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items.len);

    // A fresh stash invalidates the cached verdict: syncing the SAME text
    // that was just synced must still reconcile the new entry.
    _ = try stash.stashAt(gpa, "a\nb\nc", "", 0);
    try std.testing.expect(!stash.last_sync_valid);
    stash.syncWithText(gpa, "no placeholder here");
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items.len);
}

test "PasteStash sync cache ignores the transient buffer address (#858.5)" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    const placeholder = try stash.stashAt(gpa, "one\ntwo\nthree", "", 0);
    try std.testing.expectEqualStrings("[Pasted 3 lines]", placeholder);

    // Callers dupe a fresh slice on every sync. Same bytes at a different
    // address must still hit the cache instead of rescanning.
    const first = try gpa.dupe(u8, placeholder);
    defer gpa.free(first);
    stash.syncWithText(gpa, first);
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items[0].start);

    const second = try gpa.dupe(u8, placeholder);
    defer gpa.free(second);
    try std.testing.expect(first.ptr != second.ptr);
    stash.syncWithText(gpa, second);
    try std.testing.expectEqual(@as(usize, 1), stash.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items[0].start);
}

test "PasteStash expand leaves the stash intact for a retry" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    _ = try stash.stashAt(gpa, "full\nbody\nhere", "", 0);
    const expanded = try stash.expand(gpa, "[Pasted 3 lines]");
    defer gpa.free(expanded);
    try std.testing.expectEqualStrings("full\nbody\nhere", expanded);
    try std.testing.expectEqual(@as(usize, 1), stash.entries.items.len);

    // A second expand still finds the placeholder — the failed-enqueue path
    // can retry without losing the paste (#858.3).
    const again = try stash.expand(gpa, "prefix [Pasted 3 lines] suffix");
    defer gpa.free(again);
    try std.testing.expectEqualStrings("prefix full\nbody\nhere suffix", again);
}

test "PasteStash capture/restore round-trips entries across undo" {
    const gpa = std.testing.allocator;
    var stash: PasteStash = .{};
    defer stash.deinit(gpa);

    _ = try stash.stashAt(gpa, "alpha\nbeta\ngamma", "", 0);
    const saved = (try stash.capture(gpa)).?;
    defer PasteStash.freeSaved(gpa, saved);

    // Simulate undo to a text with no placeholder: eviction clears the stash.
    stash.syncWithText(gpa, "before paste");
    try std.testing.expectEqual(@as(usize, 0), stash.entries.items.len);

    // Redo restores the snapshot's entries with their full text.
    try stash.restore(gpa, saved);
    try std.testing.expectEqual(@as(usize, 1), stash.entries.items.len);
    const expanded = try stash.expandAndClear(gpa, "x[Pasted 3 lines]y");
    defer gpa.free(expanded);
    try std.testing.expectEqualStrings("xalpha\nbeta\ngammay", expanded);
}
