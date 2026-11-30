# Protocol & Synthetic Fixtures (`fixtures/`)

- `contract/` — Shared valid and invalid wire protocol test cases consumed by Node (`tests/contract/`), macOS Swift, and Windows Rust (`scripts/test-cross-language.mjs`) to verify identical validation semantics.
- `macos/` — Synthetic AppKit fixture application (`fixtures/macos/app`, Swift 6.0 / macOS 15+, bundle ID `com.dsh.computer-history.fixture`) providing controlled plain text, empty, slow-tree, visible-tree, and password fields for opt-in local Accessibility smoke tests without reading personal applications.
