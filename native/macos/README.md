# macOS Native Package (`native/macos/`)

Single unified SwiftPM workspace (`native/macos/Package.swift`, Swift 6.0 strict concurrency, macOS 15+):

- `HistoryContract` (`Sources/HistoryContract/`, `Sources/ContractCheck/` / `contract-check`) — Foundation-only wire protocol validator and JSON framing library with compile-time embedded `GeneratedWireSchema.swift` (zero runtime `.bundle` resources).
- `KeyStoreRequest` / `computer-history-key-store` (`Sources/KeyStoreRequest/`, `Sources/ComputerHistoryKeyStore/`) — Command-driven macOS Keychain helper managing the 32-byte AES-256 master key (`service: com.computer-history.mcp`) over `stdin`/`stdout` with `LAContext` non-interactive auth and explicit secret buffer zeroing (`memset_s`).
- `CCollectorSupport` (`Sources/CCollectorSupport/`) — POSIX shared-memory progress fence (`/chmcp-*`, magic `CHMPRG02`) and audit-session C helpers.
- `CollectorCore` (`Sources/CollectorCore/`) — Pure Swift `Sendable` policy SSOT (`Policy/AppPolicy.swift` + `Policy/GeneratedPolicyCatalog.swift` generated from `src/shared/policy/policy-catalog.json`), `CollectorEngine` state machine (`Engine/`), staged `WeightedSurfaceTraversal`, and the split `AppAdapter` framework (`Adapters/ReadBudget.swift`, `AppAdapterSpec.swift`, `SafeAXContext.swift`, `SurfaceCaptureRunner.swift`, `BuiltInAdapters.swift`, data-table `DeclarativeAdapters.swift`, `AXSubtreeHelper.swift`, `WeChatAdapter.swift`, `FigmaAdapter.swift`).
- `CollectorRuntime` / `computer-history-collector` (`Sources/CollectorRuntime/`, `Sources/ComputerHistoryCollector/`) — Event-driven (`DispatchSourceRead`/`Write`/`Process`) parent daemon, isolated AX/input workers, `AppIdentityGate`, `AXValueCodec`, `PassiveEventTap` RAII wrappers, `AXSessionObserver`, and `AXSurfaceBackendSession`.

Cross-platform file locking lives one level up in [native/storage-lock/](../storage-lock/README.md).

## Building & Testing

```bash
# Run all macOS Swift package tests (KeyStoreRequest, HistoryContract, CollectorCore, CollectorRuntime) and fixture model tests
pnpm test:swift

# Direct SwiftPM test invocation
swift test --package-path native/macos
swift test --package-path fixtures/macos/app

# Build release binaries into native-bin/ (zero .bundle resources; updates native-bin/manifest.json)
pnpm build:native

# Verify generated wire schema and policy catalog SSOT artifacts
pnpm schema:check

# Run native process/navigation/fixture integration tests (pure Node + Swift, no python3 required)
node scripts/test-native-p1.mjs

# Run full offline acceptance pipeline
node scripts/test-acceptance.mjs
```
