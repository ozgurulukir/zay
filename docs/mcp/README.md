# Model context protocol (MCP) integration guide

Zay Agent features production-grade support for the **Model Context Protocol (MCP)**,
allowing your LLM models to dynamically discover and invoke external tools, databases,
APIs, and file services.

---

## 1. overview & transports

Zay Agent supports two standard MCP transports:

1. **Stdio (`stdio`)**: Child processes launched locally by Zay Agent (e.g. via `npx`,
   `python`, `uv`, or precompiled binaries).
2. **Streamable HTTP (`sse`)**: Remote MCP servers reached over HTTP. Each JSON-RPC
   request is a `POST` with `Accept: application/json, text/event-stream`; the response
   is either a single `application/json` body or a `text/event-stream` searched for the
   matching response id. Sessions are tracked via the `Mcp-Session-Id` header
   (Streamable HTTP, protocol `2025-03-26`). The config key is still named `sse` for
   backward compatibility, but the wire protocol is the modern Streamable HTTP transport.

A server carries **exactly one** transport: a `command` makes it stdio, a `url` makes it
remote. Providing both (or neither) is rejected at parse time.

---

## 2. configuration (`config.json` / `mcpServers` or `mcp_servers`)

MCP servers are configured inside global `~/.config/zay/config.json` or project-local
`<cwd>/.zay/config.json` under the `"mcpServers"` (Claude Desktop / Cursor format) or
`"mcp_servers"` key; the legacy top-level `"mcp"` alias is also parsed for backward
compatibility. `camelCase` wins when several spellings are present, and the next save
rewrites the config as `"mcpServers"`.

### Example configuration

```json
{
  "version": "2.0.0",
  "mcpServers": {
    "codebase-memory-mcp": {
      "command": "/path/to/codebase-memory-mcp",
      "args": []
    },
    "github": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-github"],
      "enabled": true
    },
    "tavily": {
      "url": "https://mcp.tavily.com/mcp/?tavilyApiKey={env:TAVILY_API_KEY}",
      "enabled": true
    },
    "context7": {
      "url": "https://mcp.context7.com/mcp",
      "headers": {
        "CONTEXT7_API_KEY": "{env:CONTEXT7_API_KEY}"
      }
    }
  }
}
```

### Server configuration options

The `mcpServers` entry fields (`command`, `args`, `url`, `headers`, `enabled`, `requestTimeoutMs`) are part of the config schema - the authoritative field table lives in the [Configuration Guide](../config/providers-mcp-and-plugins.md#mcp-server-configuration). A `"type"` key may be present for compatibility with other MCP clients but is **ignored**: Zay infers the transport solely from `command` (stdio) vs `url` (Streamable HTTP). The two auth shapes and the `{env:VAR}` expansion behavior are specific to MCP and covered below.

### Environment variable expansion (`{env:VAR}`)

`command`, `args`, `url`, and `headers` values support `{env:VAR}` placeholders, expanded
against the process environment. This keeps secrets (API keys, tokens) out of
`config.json` - store them in the environment instead. A placeholder whose variable is
unset expands to an empty string and logs a warning, so a missing secret surfaces rather
than silently producing a broken command or URL.

> [!IMPORTANT]
> **Secrets stay out of config.json.** Placeholders are stored verbatim in the parsed
> config and expanded only at connect time, into an in-memory copy held by the MCP
> client. When Zay rewrites `config.json` (e.g. on a settings save) it writes the
> `{env:VAR}` placeholder back - never the resolved value - so a secret is never
> persisted to disk.

The same `{env:VAR}` mechanism (raw placeholders on disk, expansion at use time,
secrets never written back) also covers AI provider headers
(`providers.<name>.headers`), expanded once per client attach - see
[Configuration Guide - Provider Configuration](../config/providers-mcp-and-plugins.md#provider-configuration).

> [!NOTE]
> **Header validation (CR/LF injection guard).** SSE header names must be
> non-empty single-line tokens (no `:`, whitespace, or line breaks) and header
> values must not contain line breaks - checked *after* `{env:VAR}` expansion.
> An entry that fails validation is dropped at load with a warning naming the
> server and header; an empty post-expansion value (e.g. an unset
> `{env:VAR}`) is allowed. See the
> [Configuration Guide - MCP Server Configuration](../config/providers-mcp-and-plugins.md#mcp-server-configuration) `headers` row.

**Project-layer trust parity.** When an `mcpServers` entry (or a provider
header) comes from the *project* config (`<cwd>/.zay/config.json`) and its
`url`/`headers` carry `{env:VAR}` placeholders, Zay logs a warning at load
naming the server, destination, and header names - never the values - and the
expansion still applies at connect time. This mirrors the provider-header
policy: project-layer expansion is visible, not blocked; see
[Configuration Guide - Project-Layer Trust](../config/README.md#project-layer-trust--environment-expansion).

Two common auth shapes for remote servers:

```json
// API key in the URL query string (e.g. Tavily)
"tavily": {
  "url": "https://mcp.tavily.com/mcp/?tavilyApiKey={env:TAVILY_API_KEY}"
}

// API key in a request header (e.g. Context7)
"context7": {
  "url": "https://mcp.context7.com/mcp",
  "headers": { "CONTEXT7_API_KEY": "{env:CONTEXT7_API_KEY}" }
}
```

---

## 3. lifecycle and limits

### Stream bounds

SSE and stdio line buffers are bounded while reading (not only after a line is
buffered complete). A server that sends an unterminated line beyond the bound
fails the stream with `McpStreamTooLarge` instead of growing memory without
limit.

### Crash and session-expiry recovery

An expired HTTP session (`McpSessionExpired`, HTTP 404) transitions the
client's lifecycle state to `failed` - clearing its advertised tools - and
attempts **one** re-`initialize`: if it succeeds the client comes back and the
request is retried; if it fails, the client stays `failed` with the error
surfaced, rather than remaining wedged as `connected` while every tool call
dies. A crashed server (`McpServerCrashed`) goes straight to `failed`
(clearing tools) with no inline re-initialize - recovery happens via config
reconciliation (`syncFromConfigEx`) or an explicit reconnect (TUI toggle or
`reconnectClient`). For background `notifications/tools/list_changed` refreshes,
failures are split by severity: transient errors (`McpInvalidToolsResponse`,
timeouts, `McpResponseTooLarge`, `McpStreamTooManyEvents`, `OutOfMemory`) keep
the client `connected` and retain the previous tool cache, while terminal
transport failures (`McpServerCrashed`, `McpSessionExpired`, `NotConnected`,
`EndOfStream`, `ReadFailed`, `WriteFailed`, `ConnectionResetByPeer`,
`ConnectionRefused`, `BrokenPipe`) mark the client `failed` so reconciliation
relaunches it. Tool calls against a failed client return the underlying error to
the model.

### Edits recreate the client

Changing a server's transport settings (`url`, `command`, `args`,
`requestTimeoutMs`, headers) in the `/mcp` overlay retires the existing client
and creates a fresh one. A monotonic per-slot generation counter correlates the
async connect with the slot it was launched from, so a stale connect result can
never install into a recreated client. Disconnect-first disable
transitions follow the same discipline; rediscovery replaces rather than
appends tool entries.

### Thread-safety and frame integrity

Client-list access and in-flight request accounting are synchronized under the
manager lock, closing a retire-time use-after-free window. Worker-side
session-expiry recovery updates error state safely via `setErrorFromWorker`.
`callTool` validates and compact-serializes `arguments` JSON before framing
(`InvalidArgumentsJson` on malformed JSON), and `formatRequest` /
`formatNotification` reject raw `\r` or `\n` bytes in `params` (`InvalidFrame`),
preventing NDJSON frame injection.
