# ADR-003: local SQLite default with optional Turso, D1, and PostgreSQL backends

## Status

Accepted

## Date

2026-12-02

## Context

Zay persists sessions, messages, and metadata locally by default so the CLI works offline with zero setup. Users who work across multiple machines also need optional remote or roaming session storage.

## Decision

Use local SQLite as the default storage backend, and support optional companion backends (Turso / LibSQL, Cloudflare D1, and PostgreSQL) behind a shared storage interface.

## Alternatives considered

- **Local files only (JSON/JSONL)**: Easy to inspect, but lacks transactional integrity, indexed queries, and a clean path to remote sync.
- **Required remote database**: Enables roaming out of the box, but breaks offline-first usage and adds mandatory provisioning before first run.

## Consequences

- **Positive**: Zero-configuration local persistence with a clean upgrade path to remote backends when roaming is desired.
- **Negative**: Schema migrations and query semantics must remain compatible across SQLite, LibSQL, D1, and PostgreSQL.
