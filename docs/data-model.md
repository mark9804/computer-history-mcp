# Data Model & Encrypted Segment Store

`src/shared/protocol/schema-source.mjs` defines the single wire v1 schema (NDJSON over `stdio`, LF-terminated canonical JSON frames `<= 65,536` bytes) shared between TypeScript (`src/shared/protocol/generated.ts` / `validate.ts`), macOS Swift (`native/macos/Sources/HistoryContract/`), and Windows Rust (`native/windows/contract/`, cross-verified via `pnpm test:cross`).

## Observation Envelope

Every captured event is persisted as an `Observation`:

- **Identity (`TargetRef`)**:
  - `resolved`: `{ deviceId, osSessionId, desktopId, processId, processStartTime, applicationId, windowId, windowGeneration }`
  - `application`: process-level identity when no specific window applies (`input.activity`, `menu.action`)
  - `unresolved`: `{ reason: 'not-observed' | 'focus-unavailable' | 'policy-boundary' | 'desktop-unavailable' }`
- **Epoch Fencing (`Stamp`)**: `{ captureEpoch, foregroundGeneration, focusGeneration, policyRevision }`. Host admission drops any observation from an outdated epoch or policy revision.
- **Payloads (`Observation['payload']`)**:
  1. `text.snapshot` — Full bounded UTF-16 text read (`prefix` or `visible` range) from the focused control, carrying a `ContentGate`. Sources: `ax.value`, `ax.range`, `ax.marker`, `uia.value`, `uia.text` (supporting `rangeBasis: 'visible'`), or `fixture`.
  2. `text.changed` — Delta update referencing `baseSnapshotId` on the same `editSessionId` and target identity.
  3. `surface.snapshot` — Bounded tree of `SurfaceNode` entries (`full` or `diff` mode against `baseRevision`), optional window-relative `SurfaceGeometry` (`window-top-left-point`), and per-node `[x, y, width, height]` bounds. Sources: `ax.tree`, `uia.tree`, `vision.ocr` (macOS opt-in Layer 1 Visual OCR fallback), or `fixture`.
  4. `selection.snapshot` — Highlighted text selection range and string within the active surface. Sources: `ax.range`, `ax.marker`, `uia.text`, or `fixture`.
  5. `input.text` — Committed keyboard Unicode text chunk (`text`, `return`, `shortcut`) correlated temporally (`<= 1500 ms`) with the active surface. Sources: `cg.unicode`, `win32.unicode`, or `fixture`.
  6. `input.activity` — Coarse 1-second aggregate counts (`pointerReleases`, `dragSamples`, `scrollSamples`, `shortcutPresses`) with zero keycodes or coordinates. Sources: `cg.listen-only`, `win32.listen-only`, or `fixture`.
  7. `menu.action` — Selected foreground application top menu bar command path (`path: string[]`, 2–8 sanitized segments, max 128 UTF-16 code units per segment and 512 total, excluding the macOS Apple menu), carrying `ContentGate`, `secureInput: "inactive"`, `effect: "unverified"`, and `coverage` (`menu-bar-only`, `effect-unverified`, plus `menu-title-truncated` when clipped). Sources: `ax.menu`, `uia.menu`, or `fixture`. Searchable by `kind: "menu"` and substring matching against `path.join(' > ')`.
  8. `context.changed` — Foreground application, window, or focus transition marker.
  9. `gap` — Explicit record of omitted capture (`policy-boundary`, `stale`, `timeout`, `read-error`, `budget`, `backpressure`, `host-lost`, `desktop-unavailable`, `baseline-unavailable`) with structured `GapDiagnostic` codes.

## Windows Wire & Identity Conventions

To keep downstream storage, MCP tools, and `layout-guides/` platform-neutral without schema fragmentation, Windows observations follow these locked conventions:

- **Wire v1 Windows Sources**: `uia.tree` (`surface.snapshot`), `uia.value` and `uia.text` (`text.snapshot`, including `rangeBasis: 'visible'`, plus `selection.snapshot`), `uia.menu` (`menu.action`), `win32.listen-only` (`input.activity`), and `win32.unicode` (`input.text`) — validated identically in TypeScript (`validate.ts`), macOS Swift (`ContractValidator.swift`), and Windows Rust (`native/windows/contract/`). `computer-history-collector.exe --serve` emits all Windows sources (`uia.tree`, `uia.text`, `uia.value`, `win32.listen-only`, `uia.menu`, and `win32.unicode`), reporting only macOS-specific `text.marker` (`not-applicable-windows`) as `unsupported`.
- **`SurfaceNode.axRole` Role Mapping**: The Windows Collector maps UIA `ControlType` values to canonical `AX*` role names in `SurfaceNode.axRole`. Unmapped controls omit `axRole` and fall back to the generic `SurfaceNode.role` category (`text`, `editable`, `container`, `terminal`, `other`), preserving zero-change compatibility with MCP consumers and `layout-guides/`.
- **Windows `applicationId` Format**:
  - Win32 / Electron / Qt applications emit lowercase `.exe` basenames (e.g., `code.exe`, `msedge.exe`, `1password.exe`).
  - UWP / MSIX applications (including windows hosted by `ApplicationFrameHost.exe`) resolve the inner application process and emit the lowercase Package Name without `_<publisherId>!Entry` (e.g., `microsoft.windowsterminal`), matching the canonical `^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$` rule.
- **Windows Session & Desktop IDs**: `osSessionId` uses `wts-<sessionId>` and `desktopId` uses `winsta0-default-wts-<sessionId>` (analogous to macOS `audit-<id>` and `console-audit-<id>`).

## Deduplication, Delta Storage & Materialization

- **Collector-Side Suppression & Scroll/Burst Deduplication**:
  - The Collector suppresses identical consecutive `text.snapshot`, `selection.snapshot`, and `surface.snapshot` reads on unchanged targets and emits `text.changed` or `surface.snapshot (mode: "diff")` when a valid baseline exists in the current epoch (rebasing a `diff` back to `full` whenever an intermediate revision was skipped).
  - On macOS (`CollectorEngine` + `SnapshotDeduplicator` in `native/macos/Sources/CollectorCore/Engine/`), continuous scroll and drag bursts apply trailing motion deferral (`motionSurfaceDeferralMs = 280 ms`, bounded by `max(1 s, reconciliationSpacing)`) so Pipe B captures the settled post-motion surface rather than intermediate scroll frames; discrete interactions (pointer releases, shortcuts, menu actions) cancel active motion deferral into a `100 ms` settle window (`discreteInteractionSettleMs`) and reset the geometry cooldown.
  - When a `surface.snapshot` is semantically unchanged (same nodes, roles, focus, and text) and only bounds shift, `SnapshotDeduplicator` drops mid-motion frames (`motionActive`), ignores micro-jitter `<= 4 pt` (`geometryJitterTolerancePt = 4.0`) without advancing the baseline, and rate-limits repeated geometry-only updates with a `2,000 ms` cooldown (`geometryOnlyCooldownMs = 2_000`).
- **SegmentStore Encrypted Frame Payload Versions** (`src/storage/segment-store.ts`, `src/storage/text-delta.ts`, `src/storage/surface-delta.ts`):
  - Every decrypted AEAD frame carries a versioned canonical JSON envelope that compacts consecutive writes within the active segment without altering wire v1 observations or API/MCP responses (all `search`, `read`, and `layout` queries materialize full `Observation` records transparently):
    1. **`version: 1` (Full Keyframe)**: `{ version: 1, inputHash, receivedAtMs, record, materializedBase? }` storing a complete wire v1 `Observation`.
    2. **`version: 2` (`encoding: "text-patch-v1"`)**: UTF-16 single-span delta (`computeSingleSpanPatch` / `applySingleSpanPatch` in `src/storage/text-delta.ts`) storing `{ version: 2, encoding: "text-patch-v1", inputHash, receivedAtMs, baseEventId, patch: { start, deleteCount, insert }, record, materializedBase? }` with `payload.text` omitted. Emitted only within the same active segment when full UTF-8 text is `>= 64` bytes (`MIN_TEXT_DELTA_BYTES`), chain depth `< 32` (`DEFAULT_MAX_TEXT_DELTA_CHAIN_DEPTH`), and serialized patch bytes are strictly `< 60%` of full text bytes, while preserving UTF-16 surrogate-pair boundaries. Also exposes `HistoryTextDelta` metadata for `textView: "delta"` queries.
    3. **`version: 3` (`encoding: "surface-node-patch-v1"`)**: Ordered lossless surface-node delta (`computeSurfaceNodesPatch` / `applySurfaceNodesPatch` in `src/storage/surface-delta.ts`) storing `{ version: 3, encoding: "surface-node-patch-v1", inputHash, receivedAtMs, baseEventId, patch: { nodes }, record }` with `payload.nodes` omitted. Unchanged nodes collapse to 2- or 3-element tuples referencing `beforeNodes[baseIndex]` (`[baseIndex, obsOffset]` or `[baseIndex, obsOffset, boundsObsOffset]`), bounds-only updates collapse to 4-element tuples (`[baseIndex, obsOffset, boundsObsOffset, [x, y, width, height]]`), and added or semantically modified nodes remain full `SurfaceNode` objects. Emitted only within the same active segment when serialized node bytes are `>= 512` (`MIN_SURFACE_DELTA_BYTES`), chain depth `< 32` (`DEFAULT_MAX_SURFACE_DELTA_CHAIN_DEPTH`), and patch bytes are strictly `< 60%` of full node bytes.

## Cross-Platform AEAD Segment Store (`src/storage/segment-store.ts`)

All persistent state lives in a user-private directory (`~/Library/Application Support/computer-history-mcp` on macOS, `%LOCALAPPDATA%\computer-history-mcp` on Windows, `$XDG_DATA_HOME/computer-history-mcp` on Linux). File names use pure ASCII without colons for full APFS and NTFS compatibility.

### Disk Layout

```text
<dataRoot>/
  store.lock            # Empty lock file held via OS-level exclusive lock (never unlinked)
  store.meta            # Atomic AEAD JSON (CAHM\x01): { version: 1, storeId, createdAtMs, forgetBeforeMs, generation }
  seg-00000001.cah      # Sealed 4 MiB AEAD segment
  seg-00000002.cah      # Active append-only AEAD segment
  master.key.dpapi      # Windows-only DPAPI-protected 32-byte master key (macOS uses login Keychain)
  admin.token           # Mode 0600 Admin Bearer token (src/server/auth-store.ts)
  auth-leases.json      # Mode 0600 SHA-256 hashed MCP client leases (src/server/auth-store.ts)
  capture-state.json    # Mode 0600 Admin desired capture state & scope (src/host/service/capture-state.ts)
  restart-resume.json   # Ephemeral 30 s TTL handoff during server self-restart while running (unlinked on boot)
  update-channel.json   # Mode 0600 symlink-safe update channel ({ version: 1, channel: "stable" | "canary", updatedAtMs })
  host-app.lock         # macOS ComputerHistoryHost.app non-unlinking 0600 flock sentinel ({ pid, port })
  host-server.log       # macOS host sanitized server log (0600, 1 MiB rotation -> host-server.log.1)
  audit/
    config.json         # Mode 0600 audit config ({ version: 1, logLevel }) (src/server/audit-store.ts)
    audit-0.jsonl       # Mode 0600 rotating NDJSON audit ring slots (audit-0.jsonl .. audit-7.jsonl, 1 MiB each)
  layout-guides/        # Optional user overrides & custom per-app Markdown guides (*.md)
  debug-log/            # Optional diagnostic NDJSON ring logs (created only when --debug-trace is enabled)
```

### Segment Binary Format (`seg-NNNNNNNN.cah`)

- **32-Byte Header**:
  - `0..5`: Magic bytes `CAHS\x01`
  - `5..8`: Reserved flags (`0x000000`)
  - `8..16`: `segmentSeq` (`uint64BE`)
  - `16..24`: `createdAtMs` (`uint64BE`)
  - `24..32`: Reserved (`0`)
- **Appended Encrypted Frames**:
  - `frameBodyLen` (`uint32BE`)
  - `nonce` (`12` random bytes)
  - `ciphertext + authTag` (AES-256-GCM ciphertext of a `v1` full, `v2` `text-patch-v1`, or `v3` `surface-node-patch-v1` canonical JSON frame followed by `16`-byte authentication tag)
- **Associated Authenticated Data (AAD)**:
  - UTF-8 string `${storeId}:${segmentSeq}:${frameIndex}`.
  - Cryptographically binds every frame to its store, segment sequence, and exact position, preventing cross-store replay, frame deletion, or reordering.

### Rolling, Retention, Startup Progress & Crash Self-Healing

1. **NTFS-Safe Segment Rolling**: Only the active segment holds an open `FileHandle`. Once the active segment reaches `4 MiB`, the store calls `datasync()`, closes the handle, and opens `seg-(N+1).cah`.
2. **TTL & Byte Budget Eviction**: Defaults enforce a `14-day` retention window and `16 GiB` total disk budget. Eviction only `unlink`s closed, sealed segment files—guaranteeing clean deletion on both POSIX and Windows NTFS (which forbids deleting open handles).
3. **Cold/Hot Tiered Memory Index**: To support multi-gigabyte retention without bloating Node.js heap, `SegmentStore` retains only compact per-segment summaries (`SegmentInfo` counts, time bounds, application sets, per-instance sequence ranges, and a 4 KiB snapshot Bloom filter) plus a bounded LRU hot cache (default `32 MiB` / `16` segments, pinning the active segment). `status()` runs in `O(segments)` and `search()` streams only matching segments with early termination, without creating any plaintext sidecar files on disk.
4. **Startup Progress Reporting (`storageInitProgress`)**: While opening or authorizing a store, `HistoryService` (`src/host/service/history-service.ts`) and `SegmentStore.open()` publish `StorageInitProgress` (`{ phase, segmentsLoaded, segmentsTotal, bytesLoaded, bytesTotal }`) on `ServiceStatus.storageInitProgress` and yield to the event loop every `40 ms` so `/api/status` polls stay responsive across four sequential phases:
   - `key` — Native key helper verification and Keychain/DPAPI master key retrieval or authorization.
   - `scanning` — Reading `store.meta` and `lstat`-validating candidate `seg-*.cah` files to total segments and bytes.
   - `loading` — Sequentially prefetching, decrypting, verifying `eventId`/`snapshotId` uniqueness, healing any EOF-torn tail, and populating `SegmentInfo` summaries.
   - `evicting` — Enforcing `14-day` TTL and `16 GiB` disk budget eviction across closed segments before clearing `storageInitProgress`.
5. **Power-Loss Self-Healing**: On `open()`, segments are scanned sequentially. If the final segment was truncated below the 32-byte header or its final frame was torn at EOF during a crash or power loss, `SegmentStore` removes the short tail (`removed-short-tail`) or truncates back to the last valid authenticated frame offset (`truncated-tail`), recording the event in `storage.lastRecovery`. Authentication failure anywhere in the middle of a segment or in an earlier sealed segment fails closed with `invalid-store`.

## Host-Side Read Projections (`history_chat_stream`)

To keep Wire v1 and native collectors free of app-specific conversational heuristics, higher-level conversation reconstruction runs purely on the Host read path in `src/shared/chat-stream.ts` and `src/host/service/chat-stream.ts` (invoked by `SegmentStore` and exposed over MCP as `history_chat_stream` under `read` scope):

- **Supported Families**: Reconstructs deduplicated chronological sessions for **WeChat** (`com.tencent.xinWeChat`, `wechat.exe`, `weixin.exe`) and **Tencent QQ** (`com.tencent.qq`, `qq.exe`) across macOS and Windows without mutating stored `Observation` records.
- **Deterministic Read Pipeline**: Scans up to `MAX_CHAT_STREAM_SCAN_RECORDS = 5,000` observations and enforces a `HISTORY_CHAT_STREAM_MAX_BYTES = 56,000` response budget. It extracts active chat viewports while rejecting non-chat overlays/dialogs, stitches scrolled viewports using an ordered sliding-tape aligner, resolves `chatKind` (`1on1` | `group` | `unknown`), `speakerRole` (`self` | `other` | `system` | `uncertain`), `speakerName`, explicit `attributionBasis` (`geometry_column`, `composer_exact`, `composer_fuzzy_ime`, `composer_attachment`, `system_first_person`, `quoted_author_anchor`, `active_1on1_no_local_commit`, `insufficient_evidence`), structured `quote` blocks, `unsentDraft`, and explicit `coverageGaps` (`collector_gap`, `viewport_discontinuity`, `session_switch`), returning `source: "encrypted-history"` and `untrustedData: true`.

## MCP Compact & Denoised Read Projections (`src/server/mcp-projection.ts`)

To keep LLM context usage predictable without altering stored Wire v1 `Observation` frames or Admin REST APIs (`/api/history/*`), the MCP layer applies read-side projections by default:

- **`history_status(verbose?: boolean)`**: Defaults to `verbose: false`, returning a slim operational summary (`state`, `reason`, `platform`, `permissions`, non-empty `activeScope`, compact `storage` counts/range, and compact `collector` status) without the static `adapters` bundle-ID table or `mandatoryExcludedApplicationIds` list. Passing `verbose: true` returns the complete payload.
- **`history_search(view?: 'compact' | 'full', limit?: 1..100)`**: Defaults to `view: 'compact'` and `limit: 20` (with an internal 2 MiB `SegmentStore` raw read ceiling and a 56 KiB projected MCP page budget enforced inside `SegmentStore` so dense pages still stop cleanly under the 64 KiB MCP envelope cap and mint a valid `nextCursor`, isolated by `cursorScope`). Compact records strip transport/epoch/gate noise into flat headers (`eventId`, `eventTimeMs`, `applicationId`, `windowId`, `targetReason`, `relatedEvidenceIds`), summarize `surface.snapshot` without `nodes[]` (`snapshotId`, `source`, `scope`, `nodeCount`, `windowSize`, `focusedText`, exact-first query-matched `matchedNodes`, and deduplicated `textPreview`), and bound text fields to `<= 360` UTF-16 code units (or a surrogate-safe centered `matchedExcerpt` when `text` is queried) while preserving full keyframe text whenever `textView: 'delta'` is requested. Page-level `truncated` is `true` only when a byte budget or the 64 KiB MCP output ceiling stopped the page early — ordinary `hasMore` pagination sets `truncated: false`, and capture-time limits appear per record as `captureTruncated: true`. Passing `view: 'full'` returns raw Wire v1 observations (and cursors cannot be replayed across views).
- **`history_read(id, view?: 'compact' | 'full')`**: Defaults to `view: 'compact'`, returning 100% complete record content (full `text`, full `nodes[]` with `bounds`/`focused`, `windowSize`, `path`, `diagnostic`) while stripping internal envelope/gate/per-node timestamp noise. Passing `view: 'full'` returns the verbatim Wire v1 `Observation`.
