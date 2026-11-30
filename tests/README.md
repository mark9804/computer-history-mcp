# Test Suite (`tests/`)

## Suites

- `tests/contract/` — Wire protocol schema validation, framing, application policy rules, `policy-catalog.json` <-> TS/Swift SSOT parity, and cross-field invariants.
- `tests/privacy/` — `SegmentStore` AEAD encryption, 4 MiB segment rolling, 14-day TTL and 16 GiB eviction, EOF torn-frame crash recovery, AAD tamper detection, `StorageLock` contention, and `KeyProvider` behavior.
- `tests/storage/` — Gap disposition classification, menu action persistence, segment-scoped v2 text-delta compression, and cold/hot tiered LRU segment caching.
- `tests/server/` — Admin Token authentication, `Host`/`Origin` hardening, `ClientLease` creation/hashing/expiry/revocation, cross-platform `layout-guides/` loading/SSOT parity/overrides, MCP JSON-RPC (`initialize`, `tools/list`, `tools/call`, `resources/*`, 64 KiB cap), and `stdio-proxy` round-trips.
- `tests/integration/` — `CollectorSupervisor`, `EvidenceCorrelator`, `HistoryService`, layout pagination, source navigation, native synthetic fixture subprocess lifecycle (`fixture-process.test.ts`), negative navigation CLI checks (`source-navigation-negative.test.ts`), and end-to-end HTTP + MCP server flows.

## Running Tests

```bash
# Schema and policy catalog SSOT checks
pnpm schema:check

# Node test suites
pnpm test

# Cross-language TypeScript <-> Swift / Rust wire contract parity
pnpm test:cross

# Native Swift package tests (macOS 15+ / Swift 6.0)
pnpm test:swift
swift test --package-path native/macos

# Native process/navigation/fixture integration suites (pure Node + Swift, no python3 required)
node scripts/test-native-p1.mjs

# Full 15-stage offline acceptance pipeline
node scripts/test-acceptance.mjs
```

Standard test commands run entirely offline against temporary directories, synthetic inputs, and `MemoryKeyProvider` without touching your real Keychain, desktop session, or retained history.
