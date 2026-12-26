# Provenance & Third-Party Licenses

## Bundled & Vendored Components

1. **Node-API C Headers (`native/storage-lock/`)**
   - `native/storage-lock/` vendors unmodified Node.js v24.22.1 Node-API C headers to compile `computer-history-storage-lock.node` offline without `node-gyp` or network downloads.
   - Covered by the Node.js MIT license in [native/storage-lock/LICENSE.node](../native/storage-lock/LICENSE.node) and documented in [native/storage-lock/README.md](../native/storage-lock/README.md).

2. **Web Control Panel UI (`src/web/`, `dist/web/`)**
   - Uses `@base-ui/react` (MIT), `react` / `react-dom` (MIT), and component compositions adapted from `shadcn/ui` (Copyright (c) 2023 shadcn, MIT).
   - Attribution and license texts are retained in [src/web/NOTICE.md](../src/web/NOTICE.md) and [src/web/SHADCN_LICENSE.txt](../src/web/SHADCN_LICENSE.txt). `scripts/build-client.mjs` collects all bundled package licenses into `dist/web/THIRD_PARTY_NOTICES.txt`.

3. **Core Daemon & Native macOS Packages (`src/`, `native/macos/`)**
   - Implemented directly against Node.js built-in modules (`node:crypto`, `node:http`, `node:fs`) with zero external npm runtime dependencies.
   - The unified Swift 6.0 / macOS 15+ SwiftPM workspace in [native/macos/Package.swift](../native/macos/Package.swift) builds `HistoryContract`, `ContractCheck`, `KeyStoreRequest` / `ComputerHistoryKeyStore` (`computer-history-key-store`), `CCollectorSupport`, `CollectorCore`, `CollectorRuntime` / `ComputerHistoryCollector` (`computer-history-collector`), `HostCore`, and `ComputerHistoryHost` (`ComputerHistoryHost.app`) directly against Apple macOS system frameworks and libraries (`AppKit`, `ApplicationServices`, `Carbon`, `CoreFoundation`, `CoreGraphics`, `CryptoKit`, `Darwin`, `Foundation`, `IOKit`, `LocalAuthentication`, `MachO`, `ScreenCaptureKit`, `Security`, `Synchronization`, `Vision`, and `libbsm`).

4. **macOS Auto-Updater (`ComputerHistoryHost.app/Contents/Frameworks/Sparkle.framework`)**
   - The macOS desktop host bundle (`HostCore` + `ComputerHistoryHost`) embeds **Sparkle 2** (`2.11.1`, MIT License, [https://sparkle-project.org](https://sparkle-project.org)) via a SHA-256 checksum-pinned SwiftPM binary target in [native/macos/Package.swift](../native/macos/Package.swift), powering Ed25519-signed updates across both the `stable` (`.../releases/latest/download/appcast.xml`) and `canary` (`.../releases/download/canary/appcast.xml`) appcast feeds.
   - `scripts/build-macos-app.mjs` appends Sparkle's MIT `LICENSE` text directly into `Contents/Resources/runtime/THIRD_PARTY_NOTICES.txt` inside every packaged `ComputerHistoryHost.app`.

## Reference Submodules

Any external repositories under `reference/` (if present in a developer checkout) are read-only research material and are never imported, bundled, or distributed with `computer-history-mcp`.
