# Code discovery and graph tools

## Which tool when

Use `codebase-memory-mcp` for general code discovery (`search_graph`, `trace_path`, `get_code_snippet`, `query_graph`). Use GitNexus for impact analysis (`impact`), symbol context (`context`), and change detection (`detect_changes`) before edits and commits. Use text search for literals, configuration, documentation, or when graph coverage is insufficient.

Each tool indexes this repository under a different identifier:

- `codebase-memory-mcp`: project id `home-aristo-Projects-zay`
- GitNexus: repository name `zay`

## Codebase memory

Prefer `codebase-memory-mcp` graph tools for code discovery: `search_graph`, `trace_path`, `get_code_snippet`, then `query_graph`. List projects before initial use; index the repository if it is missing. Always pass `home-aristo-Projects-zay` as the project id, not `zay`.

## GitNexus code intelligence

This project is indexed by GitNexus as **zay** (inspect live index stats and freshness via `gitnexus://repo/zay/context`).

> Index stale? Run `node .gitnexus/run.cjs analyze --index-only` from the project root; it auto-selects an available runner. No `.gitnexus/run.cjs` yet? Bootstrap with `npx`, `bunx`, or `pnpm dlx`, for example `bunx gitnexus@latest analyze`.

### Always do

- **MUST run impact analysis before editing.** Use `impact({target: "symbolName", direction: "upstream"})` (MCP) or `node .gitnexus/run.cjs impact "symbolName" --direction upstream --repo .` (CLI fallback); report callers, processes, and risk. Never substitute grep for graph analysis.
- **MUST analyze graph changes before committing.** Use `detect_changes({scope: "all"})` (MCP) or `node .gitnexus/run.cjs detect-changes --scope all --repo .` (CLI fallback). `partial: true` or `truncated: true` is not a clean check: a zero means unseen, not unaffected; re-run it. For regression review: `detect_changes({scope: "compare", base_ref: "main"})` or `node .gitnexus/run.cjs detect-changes --scope compare --base-ref "main" --repo .`.
- **MUST warn the user** if impact analysis returns HIGH or CRITICAL risk before proceeding with edits.
- **MUST treat `risk: UNKNOWN` as unresolved, not as low.** An empty caller set is not evidence the symbol is unused: it can also mean the callers are not resolvable by the index (plain-object property access, dynamic dispatch, cross-language calls). `impact` pairs `UNKNOWN` with a `riskNote` saying so. Confirm with a text search before treating the symbol as safe to change or delete; do not proceed on the strength of a zero.
- When exploring unfamiliar code, use `query({search_query: "concept"})` to find execution flows instead of grepping. It returns process-grouped results ranked by relevance.
- When you need full context on a specific symbol (callers, callees, and which execution flows it participates in), use `context({name: "symbolName"})`.
- For security review, `explain({target: "fileOrSymbol"})` lists taint findings (source-to-sink flows; needs `analyze --pdg`).

### Never do

- NEVER edit a function, class, or method before MCP/CLI impact analysis.
- NEVER ignore HIGH or CRITICAL risk warnings from impact analysis, and never read `UNKNOWN` as an all-clear: it means the walk could not answer, which is the one verdict that requires confirming by other means.
- NEVER rename symbols with find-and-replace; use `rename`, which understands the call graph.
- NEVER commit before MCP/CLI graph change analysis.

### Resources

| Resource | Use for |
| --- | --- |
| `gitnexus://repo/zay/context` | Codebase overview, check index freshness |
| `gitnexus://repo/zay/clusters` | All functional areas |
| `gitnexus://repo/zay/processes` | All execution flows |
| `gitnexus://repo/zay/process/{name}` | Step-by-step execution trace |

### CLI

| Task | Read this skill file |
| --- | --- |
| Understand architecture / "How does X work?" | `.claude/skills/gitnexus-exploring/SKILL.md` |
| Blast radius / "What breaks if I change X?" | `.claude/skills/gitnexus-impact-analysis/SKILL.md` |
| Trace bugs / "Why is X failing?" | `.claude/skills/gitnexus-debugging/SKILL.md` |
| Rename / extract / split / refactor | `.claude/skills/gitnexus-refactoring/SKILL.md` |
| Tools, resources, schema reference | `.claude/skills/gitnexus-guide/SKILL.md` |
| Index, status, clean, wiki CLI commands | `.claude/skills/gitnexus-cli/SKILL.md` |
