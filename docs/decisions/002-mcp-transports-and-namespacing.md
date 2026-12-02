# ADR-002: MCP stdio and Streamable HTTP transports with `mcp__<server>__<tool>` namespacing

## Status

Accepted

## Date

2026-12-02

## Context

Zay integrates external Model Context Protocol (MCP) servers alongside built-in tools and Lua plugin tools. Multiple servers can expose tools with identical names (such as `search` or `read`), and servers may run either locally as child processes or remotely over HTTP.

## Decision

Support both `stdio` and Streamable HTTP MCP transports, and namespace every discovered MCP tool as `mcp__<server>__<tool>` in the model tool catalog.

## Alternatives considered

- **Unprefixed tool names**: Simpler names, but causes collisions across servers and between MCP tools and built-in tools.
- **Stdio-only transport**: Covers local CLI servers, but prevents connecting to hosted or shared remote MCP endpoints.

## Consequences

- **Positive**: Zero tool-name collisions across servers, clear provenance in tool calls and logs, and uniform support for both local and remote MCP servers.
- **Negative**: Longer tool identifiers in prompts and tool schemas, and server names must be normalized to valid identifier characters.
