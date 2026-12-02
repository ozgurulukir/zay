# ADR-004: parallel git lanes with a 3-worker worktree cap

## Status

Accepted

## Date

2026-12-02

## Context

Running multiple concurrent agent turns in the same working tree causes file conflicts, index races, and interleaved git state. Unbounded parallel worktrees, however, exhaust disk space, file descriptors, and terminal UI clarity.

## Decision

Isolate concurrent agent turns into dedicated git worktree lanes and enforce a hard cap of 3 active worker lanes.

## Alternatives considered

- **Shared working tree with file locking**: Avoids worktree creation, but fails when builds, tests, or git operations touch overlapping files.
- **Unbounded worktree creation**: Supports arbitrary concurrency, but degrades system resources and complicates TUI lane navigation and recovery.

## Consequences

- **Positive**: Clean filesystem and git isolation per lane, predictable resource usage, and bounded TUI layout complexity.
- **Negative**: At most 3 concurrent worker lanes can run simultaneously; additional work must wait for a lane slot or run sequentially.
