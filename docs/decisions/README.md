# Architecture decision records

This directory records significant architectural decisions for Zay. Each record uses sequential numbering (`ADR-001` onward) and follows a fixed heading set: Status, Date, Context, Decision, Alternatives considered, and Consequences.

| ID | Title | Status |
| --- | --- | --- |
| [ADR-001](001-lua-plugin-sandbox.md) | Lua 5.4 plugin sandbox and `zay.*` bridge | Accepted |
| [ADR-002](002-mcp-transports-and-namespacing.md) | MCP stdio and Streamable HTTP transports with `mcp__<server>__<tool>` namespacing | Accepted |
| [ADR-003](003-sqlite-default-and-companion-backends.md) | Local SQLite default with optional Turso, D1, and PostgreSQL backends | Accepted |
| [ADR-004](004-parallel-lanes-worktree-cap.md) | Parallel git lanes with a 3-worker worktree cap | Accepted |
| [ADR-005](005-opt-in-openai-strict-outputs-and-union-enums.md) | Opt-in OpenAI strict structured outputs and `union(enum)` type discipline | Accepted |
