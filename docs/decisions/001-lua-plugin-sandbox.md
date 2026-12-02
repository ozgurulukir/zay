# ADR-001: Lua 5.4 plugin sandbox and `zay.*` bridge

## Status

Accepted

## Date

2026-12-02

## Context

Zay needs an extensibility mechanism for custom tools, commands, and hooks without recompiling the Zig binary or exposing the host process to unrestricted native code execution.

## Decision

Embed a sandboxed Lua 5.4 runtime for plugins. Plugins interact with Zay exclusively through the `zay.*` bridge API and are gated by explicit per-plugin permission declarations in their manifest.

## Alternatives considered

- **Native shared libraries (C ABI / `.so` / `.dylib`)**: Maximum performance, but introduces ABI fragility, platform-specific distribution, and unrestricted memory/process access.
- **External subprocess plugins (JSON-RPC over stdio)**: Strong process isolation, but adds per-call IPC latency and process-management overhead for lightweight hooks.

## Consequences

- **Positive**: Portable single-file plugins, deterministic sandboxing, and fine-grained permission enforcement at the `zay.*` boundary.
- **Negative**: Plugin authors must work within Lua 5.4 and the exposed `zay.*` bridge surface rather than arbitrary OS APIs.
