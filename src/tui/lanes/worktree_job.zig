//! Asynchronous background worker for heavy `git worktree add` operations.
//! Extracted from `lane_lifecycle.zig`.

const std = @import("std");
const vcs = @import("../../vcs.zig");
const tui = @import("../../tui.zig");
const lane_recovery = @import("recovery.zig");

const App = tui.App;

pub fn terminateLaneProcesses(app: *App, worktree_path: []const u8) void {
    if (app.background) |bg| {
        bg.terminateJobsInCwd(worktree_path);
    }
}

pub fn cleanupLaneWorktreeAndBranch(app: *App, repo: []const u8, path: ?[]const u8, branch: ?[]const u8) void {
    app.invalidateParkedLanesCache();
    if (path) |p| {
        // Drop the manifest row FIRST: a crash between the row delete and
        // the git teardown leaves "row gone + worktree exists" — a parked
        // lane, which is the correct outcome for a lane that was being
        // closed. Best-effort; covers every removal path (abandon/merge/
        // delete/failed-spawn rollback) through this single chokepoint.
        lane_recovery.syncLaneDeletedByPath(app, p);
        terminateLaneProcesses(app, p);
        if (vcs.worktreeRemove(app.gpa, app.io, repo, p)) |_| {} else |_| {
            // Fallback: prune git worktree metadata if file removal was partially blocked
            vcs.worktreePrune(app.gpa, app.io, repo) catch {};
        }
    }
    if (branch) |b| {
        vcs.deleteBranch(app.gpa, app.io, repo, b) catch {};
    }
}

pub fn anyAsyncWorktreeActive(app: *const App) bool {
    if (app.async_worktree_job) |job| {
        return !job.done.load(.acquire);
    }
    return false;
}

/// Asynchronous background worker for heavy `git worktree add` operations.
/// Prevents freezing the TUI event loop during lane provisioning in large repositories.
pub const WorktreeJob = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    repo: []u8,
    dest: []u8,
    branch: []u8,
    owner_req: ?*const anyopaque = null,
    /// Lifetime id of the owning request; distinguishes a reused stack address
    /// (ABA) from the original owner (#767). Zero when unknown (tests).
    owner_serial: u64 = 0,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,
    /// Cooperative cancellation: the worker checks this before starting the
    /// (uninterruptible) `git worktree add`, so a cancel issued before the
    /// spawn lands does no work. A wedged git cannot be interrupted; shutdown
    /// waits a bounded time and then detaches instead of hanging forever (#767).
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn start(
        gpa: std.mem.Allocator,
        io: std.Io,
        repo: []const u8,
        dest: []const u8,
        branch: []const u8,
        owner_req: ?*const anyopaque,
    ) !*WorktreeJob {
        const job = try gpa.create(WorktreeJob);
        errdefer gpa.destroy(job);
        const owned_repo = try gpa.dupe(u8, repo);
        errdefer gpa.free(owned_repo);
        const owned_dest = try gpa.dupe(u8, dest);
        errdefer gpa.free(owned_dest);
        const owned_branch = try gpa.dupe(u8, branch);
        errdefer gpa.free(owned_branch);

        job.* = .{
            .gpa = gpa,
            .io = io,
            .repo = owned_repo,
            .dest = owned_dest,
            .branch = owned_branch,
            .owner_req = owner_req,
        };
        job.thread = try std.Thread.spawn(.{}, runWorker, .{job});
        return job;
    }

    fn runWorker(job: *WorktreeJob) void {
        if (job.cancel_requested.load(.acquire)) {
            job.done.store(true, .release);
            return;
        }
        vcs.worktreeAdd(job.gpa, job.io, job.repo, job.dest, job.branch) catch |err| {
            job.err = err;
        };
        job.done.store(true, .release);
    }

    /// Ask the worker to skip the work if it has not started yet. Does not
    /// interrupt an in-progress `git worktree add`.
    pub fn requestCancel(self: *WorktreeJob) void {
        self.cancel_requested.store(true, .release);
    }

    pub fn join(self: *WorktreeJob) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *WorktreeJob) void {
        self.join();
        self.gpa.free(self.repo);
        self.gpa.free(self.dest);
        self.gpa.free(self.branch);
        self.gpa.destroy(self);
    }
};
