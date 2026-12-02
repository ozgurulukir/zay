# ADR-005: Opt-in OpenAI strict structured outputs and `union(enum)` type discipline

## Status

Accepted

## Date

2026-12-02

## Context

OpenAI's `strict: true` structured-output mode guarantees schema-conformant JSON responses on direct OpenAI endpoints, but many OpenAI-compatible gateways and proxies reject or mis-handle `strict` schema fields. Separately, Zay's Zig codebase needs exhaustive, compiler-checked state and protocol representations.

## Decision

1. Keep OpenAI strict structured outputs opt-in via `strictOutputs` rather than enabled by default, preserving compatibility with third-party OpenAI-compatible gateways.
2. Enforce `union(enum)` tagged unions throughout the Zig codebase for protocol variants, state machines, and tool/provider payloads.

## Alternatives considered

- **Enable `strictOutputs` by default**: Improves schema guarantees on native OpenAI, but breaks requests against common gateways and local servers.
- **Untagged unions or stringly-typed dispatch**: Faster to prototype, but bypasses Zig's exhaustiveness checking and increases runtime state bugs.

## Consequences

- **Positive**: Broad provider compatibility out of the box, with strict schema enforcement available where supported; compile-time exhaustiveness across Zig state and wire types.
- **Negative**: Users who want strict structured outputs on native OpenAI must opt in via configuration.
