# AGENTS.md

## Mission

`computer-history-mcp` (`v0.9.0`) is a host-agnostic local desktop context daemon. It captures user-authorized desktop text and window layout snapshots into a cross-platform AEAD segment store, serves a Web Control Panel (and macOS Menu Bar host app) for human control, and exposes a scoped MCP endpoint for AI agents (Antigravity, Claude Code, Cursor).

## Directory Map

- `src/shared/` — Canonical wire protocol (`Observation`, `ActionRequest`), REST DTOs (`api-types.ts`, `chat-stream.ts`, `history-layout.ts`), gap classification, and cross-platform policy SSOT (`policy/policy-catalog.json` -> `policy/generated-policy.ts` & `app-policy.ts`, including `isOpaqueWindowDiscoveryCandidate`).
- `src/storage/` — Cross-platform AEAD `SegmentStore` (`seg-*.cah`) supporting v1 full frames, v2 UTF-16 text delta frames (`text-delta.ts`, `text-patch-v1`), and v3 surface node delta frames (`surface-delta.ts`, `surface-node-patch-v1`), plus `StorageLock` and `KeyProvider` (Keychain / DPAPI).
- `src/host/` — `CollectorSupervisor`, `EvidenceCorrelator`, `HistoryService`, `service/chat-stream.ts` (`history_chat_stream` WeChat/QQ projector), `service/history-layout.ts`, `service/capture-state.ts`, `service/permissions.ts`, and `service/source-navigation.ts`.
- `src/server/` — `127.0.0.1` HTTP server (`http-server.ts`), Admin/Client `AuthStore` (`auth-store.ts`), bounded zero-content `AuditStore` (`audit-store.ts`), macOS LaunchAgent service CLI (`macos-service.ts`), shared update-channel state (`update-channel.ts`), `/mcp` handler (`mcp-handler.ts`, `MCP_SERVER_INFO.version = '0.9.0'`), and `stdio` proxy CLI (`cli.ts`, `stdio-proxy.ts`).
- `src/web/` — React 18 + Base UI control panel built into `dist/web/` with 5 tabs (`Overview & Permissions`, `Capture Scope & Adapters`, `MCP Access`, `Permissions & Audit`, `History & Forget`), segmented List/Visual layout inspector, Arco Design warm orange-red light/dark palette, and top-header version (`v0.9.0`) + update-channel (`Stable`/`Canary`) badges backed by `StatusApiResponse.appInfo`.
- `layout-guides/` — 11 declarative cross-platform per-app Markdown guides (`SKILL.md`-style frontmatter, including `blender.md`) served over MCP (`history_layout_guide` and `computer-history://layout-guides/{id}`) with user override support in `<dataDir>/layout-guides/`.
- `locale/` — Paired `zh.json` and `en.json` UI dictionaries (checked by `node scripts/sync-client-locales.mjs --check`).
- `plugin/harness/deepseek-harness/` — TypeScript DeepSeek Harness bundle (`dsh-computer-history-harness`), built to `dist/` with `pnpm build`: registers the local MCP server through DSH's MCP manager, resolves the client token via DSH credentials, contributes the on-demand `computer-history` skill, and provides the owner-only **Settings → 计算机使用历史** page for HTTP / stdio / Advanced MCP-config setup. No always-on prompt; raw MCP results pass through unchanged.
- `native/storage-lock/` — C Node-API exclusive file lock (`flock` on POSIX; `LockFileEx`/`UnlockFileEx` via `uv_get_osfhandle` on Windows, compiled offline with clang or MSVC).
- `native/macos/` — Unified Swift 6.0 / macOS 15+ SwiftPM workspace (`Package.swift`) containing `HistoryContract` (embedded wire schema, zero `.bundle`), `computer-history-key-store` (Keychain helper), `CCollectorSupport` (POSIX shm progress fence), `CollectorCore` (`policy-catalog.json` SSOT, `CollectorEngine`, `SnapshotDeduplicator`, `OpaqueSurfaceClassifier` & `TileHashGrid` in `VisualSurfaceFallback.swift`, staged `WeightedSurfaceTraversal`, split `AppAdapter` kernel + data-table `DeclarativeAdapter` + `WeChatAdapter`/`FigmaAdapter`), `CollectorRuntime` / `computer-history-collector` (event-driven daemon, Dual-Worker `InputSessionWorker` + `SurfaceReadWorker`, opt-in `ScreenCaptureKit` + `Vision` `VisualSurfaceCapture` emitting `vision.ocr`, `PassiveEventTap` RAII, `AXSessionObserver`), and `HostCore` / `ComputerHistoryHost` (`LSUIElement` Menu Bar host `.app`, `NodeWorkerSupervisor` stdin lifeline pipe, `LaunchAgentManager`, and Sparkle 2 `2.11.1` `stable`/`canary` updater via `HostUpdatePolicy` / `HostUpdaterController`).
- `native/windows/` — Rust (`windows-rs`) Cargo workspace mirroring `native/macos/` (`contract` wire validator, native Win32 DPAPI `key-store`, and `collector` with out-of-process MTA COM UIA worker + Job Object isolation); Phases 0–5 (storage lock, native DPAPI helper, core UIA capture, `--permissions`, `--navigate-source`, all 10 Windows adapters including custom `WeChatAdapter` & `FigmaAdapter` plus 11 cross-platform `layout-guides/`, Win32 Raw Input `input.activity`, UIA `menu.action`, and live `input.text` `win32.unicode` with modern TSF/UIA `IUIAutomation3::AddTextEditTextChangedEventHandler` CJK IME capture, bounded `<= 25ms` `SendMessageTimeoutW` (`SMTO_ABORTIFHUNG`) `IMC_GETOPENSTATUS`/`IMC_GETCONVERSIONMODE` (`IME_CMODE_NATIVE`) legacy non-TSF IMM32 suppression with `text.snapshot` commit capture, & `ReadRecovery`) are shipped, leaving macOS-specific `textMarkers` (`not-applicable-windows`) and macOS Layer 1 `vision.ocr` disabled on Windows.
- `docs/` — Architecture, data model, adapter guide, security model, provenance/licenses, and roadmap.
- `tests/` — Contract, privacy, storage, server/MCP, and integration tests.

## Four Non-Negotiable Invariants

1. **Process Isolation**: Node daemon, native Collector control loop, and AX/UIA read workers (including macOS Dual-Worker `InputSessionWorker` + `SurfaceReadWorker` and Windows Job Object `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` + shared-memory progress fence in `native/windows/collector/`) run in separate fault boundaries; hung workers are killed and reaped without wedging the daemon. On macOS `.app` installs, `ComputerHistoryHost.app` supervises the bundled Node worker via direct `Foundation.Process` + stdin lifeline pipe (`COMPUTER_HISTORY_PARENT_LIFELINE=1`).
2. **Pre-Read Privacy Gates & Epoch Fencing**: Mandatory excluded families (macOS: 1Password, Apple Passwords, Keychain Access, Bitwarden, Dashlane, LastPass, NordPass, Proton Pass, Safari; Windows: `1password.exe`, `bitwarden.exe`, `keepass.exe`, `keepassxc.exe`, `dashlane.exe`, `lastpass.exe`, `nordpass.exe`, `protonpass.exe`), silent System UI skips (macOS and Windows shell/auth overlays), private browser windows, locked screens, Secure Input, and protected fields (`AXSecureTextField`, `containsProtectedContent`, and Windows `UIA_IsPasswordPropertyId` / `ES_PASSWORD`) block reads before text extraction or opt-in `vision.ocr` capture. Stale `Stamp` epochs drop on pause, stop, or policy change.
3. **Cross-Platform AEAD Segment Integrity**: `store.lock` holds an OS lock (`flock` / `LockFileEx`) without unlinking the file. Frames in `seg-NNNNNNNN.cah` (v1 full, v2 `text-patch-v1`, v3 `surface-node-patch-v1`) use AES-256-GCM with AAD `${storeId}:${segmentSeq}:${frameIndex}`; segments close at 4 MiB so 14-day TTL and 16 GiB eviction only unlink closed files (APFS & NTFS safe), with cold/hot tiered indexing keeping RAM bounded.
4. **Admin vs MCP Client Separation**: Only `admin.token` initializes keys, starts/resumes capture, edits policy, configures/clears `AuditStore`, runs Forget, or issues tokens. External agents receive hashed `ClientLease` tokens restricted to `read`, optional `pause`, and opt-in `reload` (never starts stopped/paused capture or widens scope), and audit logs never store captured desktop text.

## Build & Test Commands

Source files and TypeScript build output use LF line endings (enforced via `.gitattributes` and `tsconfig.build.json` `"newLine": "lf"`).

```bash
# Cross-platform (macOS 15+ / Swift 6.0 & Windows; Windows requires VS 2022/2026 C++ Build Tools + Windows 11 SDK for build:storage-lock, plus Rust stable-msvc for build:native)
pnpm build:storage-lock
pnpm schema:check   # validates both wire protocol and policy-catalog.json generated artifacts
pnpm typecheck
pnpm build
pnpm test

# Native packages & cross-language contract/fixture tests (macOS Swift & Windows Rust; zero python3 required)
pnpm build:native
pnpm test:cross
node scripts/test-native-p1.mjs
node scripts/test-acceptance.mjs

# macOS Swift package tests
pnpm test:swift
swift test --package-path native/macos

# macOS Desktop App packaging, signed/notarized Sparkle release, and LaunchAgent service CLI
pnpm build:macos-app -- --install                  # default channel: stable; pass --channel canary for local dogfood builds
pnpm release:macos -- --tag v0.9.0 --channel stable
pnpm service:install                               # installs & starts LaunchAgent com.computer-history.mcp.host
pnpm service:status
pnpm service:uninstall

# Windows Rust workspace tests & lint
cargo test --manifest-path native/windows/Cargo.toml --workspace
cargo clippy --manifest-path native/windows/Cargo.toml --workspace --all-targets -- -D warnings
```
