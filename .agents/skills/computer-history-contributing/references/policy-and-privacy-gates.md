# Policy SSOT, Privacy Gates, Adapters & Server Pitfalls

Cross-platform invariants covering `src/shared/`, `native/macos/`, `native/windows/`, `layout-guides/`, and `src/server/`.

## 1. Single Source of Truth (SSOT) & Wire Schema Parity

- **Policy catalog SSOT**:
  - Canonical file: `src/shared/policy/policy-catalog.json`.
  - Generated outputs: `src/shared/policy/generated-policy.ts` and `native/macos/Sources/CollectorCore/Policy/GeneratedPolicyCatalog.swift`.
  - After any policy catalog edit (mandatory excluded apps, System UI IDs, browser IDs, built-in adapter summaries), regenerate with `node scripts/generate-policy.mjs` and verify with `pnpm schema:check` and `tests/contract/policy-catalog-parity.test.ts` + `PolicyCatalogParityTests`.
- **Wire protocol SSOT**:
  - Canonical schemas live under `src/shared/protocol/`.
  - `node scripts/generate-protocol.mjs` embeds the wire schema directly into `native/macos/Sources/HistoryContract/GeneratedWireSchema.swift` (zero runtime `.bundle` lookup required, keeping standalone binaries relocatable).
  - Always verify cross-language agreement with `pnpm test:cross` (validates 310+ shared valid/invalid fixtures and canonical roundtrips across TypeScript and Swift).
- **Reason allowlist lockstep**:
  - Every native failure/pause reason emitted by `CollectorSupervisor` (`NATIVE_REASONS`) must remain whitelisted in `HistoryService` (`SAFE_REASONS`), verified by contract tests.
- **Locale key parity**:
  - `locale/en.json` and `locale/zh.json` must have identical key sets; run `node scripts/sync-client-locales.mjs --check` when editing UI strings.

## 2. Privacy Gate Precedence & Boundary Invariants

- **Strict precedence: `locked > desktop/AX > secure-input`**:
  - Never trigger `secureInputEvent()` speculatively before `desktopAssessment()` + `AXIsProcessTrusted()` complete (PR #20 R2 P2-1). Doing so:
    1. Overwrites `"screen-locked"` / `"permission-denied"` with `"secure-input-active"` during `.paused(.readRecovery)`.
    2. Converts plain-AX mode's auto-recoverable `.paused(.transientDesktop)` into a permanent `.paused(.latched)` pause (because `CollectorEngine.desktopChanged` latches whenever `wasSecure == true` transitions to desktop/AX failure).
- **Mandatory exclusions & System UI**:
  - Password manager families and Safari (macOS) are denied even under allowlist or browser opt-in. System UI overlays are silently skipped without emitting attributed context or gaps.
- **Private browser windows & excluded apps (`CollectorEngine.swift`, PR #18)**:
  - On `application-excluded`, always advance `captureEpoch` through `boundary("policy-boundary", endInput: false, retireInput: ticket.policy.inputText == true)` so a later allowed app can never inherit the prior app's `applicationAnchor` epoch.
  - On `browserExcluded` (e.g., Incognito / Private window), advance epoch through `boundary(..., retireInput: true)` AND set `privateWindowActivitySuppressed = true`.
  - Never clear `privateWindowActivitySuppressed` on raw `InputActivitySample` callbacks (a missed `NSWorkspace` activation into an Incognito browser would let clicks falsely clear suppression). Only clear it on `isVerifiedNonPrivateResult(...)` with desktop unlocked and Secure Input inactive.
  - In browser chrome inspection (`AXFieldProvider` / `AXSurfaceBackendSession`), cache chrome classification strictly per window identity and latch sensitive window signals so a sensitive window cannot flip back to readable mid-read.
- **Typed keystroke buffer hygiene (`InputTextCapture.swift`, Windows `uia_events.rs`)**:
  - Keystrokes are captured only after exact focused-field + PID + freshness + Secure Input gates; temporary UTF-16/UTF-8 buffers must be zeroized (`memset_s` on macOS, zeroize on Windows) in `defer`/drop before returning.
  - `InputTextCapture` intentionally fails closed on BOTH `.tapDisabledByTimeout` and `.tapDisabledByUserInput` (never add timeout auto-recovery to exact keystroke capture; dropped keystrokes break text integrity and field-safety sync).

## 3. Adapters, Budgets & Layout Guides (PR #15, #17, #18)

- **macOS adapter architecture** (`native/macos/Sources/CollectorCore/Adapters/`):
  - Keep shared capture mechanics in the adapter kernel (`AppAdapterSpec.swift`, `SurfaceCaptureRunner.swift`, `SafeAXContext.swift`, `AXSubtreeHelper.swift`, `ReadBudget.swift`).
  - Prefer declarative entries in `DeclarativeAdapters.swift` over new imperative adapter classes; reserve custom adapters strictly for apps with structural quirks (`WeChatAdapter.swift`, `FigmaAdapter.swift`).
  - `ReadBudget` enforces cumulative call limits across initial sampling and final validation (`transitioningToFinalValidation(hardDeadlineMs:)` keeps cumulative `calls` intact while unlocking the reserved hard deadline).
- **Layout guides** (`layout-guides/*.md`, `src/server/layout-guides.ts`):
  - Keep built-in guides synchronized with adapter output structure and `scripts/check-bundle.mjs` (`requiredFiles`).
  - User override loading in `<dataDir>/layout-guides/` must reject symlinks, path traversal, and oversized files.

## 4. Server, MCP & Debug Trace Hardening (PR #18)

- **Admin vs MCP client separation**:
  - External MCP client tokens (`ClientLease`) are hashed and restricted to `read`, optional `pause`, and opt-in `reload`. `history_reload` must never start stopped/paused capture or widen capture policy.
  - `restart-resume.json` handoff enforces `0600` permissions, symlink rejection, short TTL, and immediate unlink upon read.
  - MCP tool responses enforce a strict 64 KiB (`65536` UTF-8 bytes) ceiling without splitting Unicode code points, pruning `textDeltas` to kept records and stripping stale `nextCursor` when truncated.
- **Debug trace redaction & atomicity** (`CollectorDebugTrace.swift`, `src/host/collectors/debug-trace.ts`):
  - Native `CollectorDebugTrace.record` must emit only closed reason codes, numeric counters, flags, and bounded safe strings (never content, window titles, URLs, or keystrokes).
  - Keep each native stderr JSON line within Darwin `PIPE_BUF` (512 bytes fallback) by trimming optional stack frames and application names so parent and worker stderr writes never interleave mid-line.
  - TypeScript `parseStderrTrace` enforces scalar-only details, rejects forbidden keys (`text`, `value`, `url`, `title`, `description`, `secret`), and caps field count/length.
- **Windows parity awareness**:
  - Do not modify `native/windows/` when working on macOS-only tasks unless cross-platform wire/policy contracts change. If touching `native/windows/`, verify with `cargo test --manifest-path native/windows/Cargo.toml --workspace` and `cargo clippy --manifest-path native/windows/Cargo.toml --workspace --all-targets -- -D warnings`, and note that live UIA tests must run serialized to avoid global timeout races in CI.
