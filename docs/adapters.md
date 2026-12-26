# Application Adapter Guide

Desktop applications expose Accessibility (AX) trees with very different quirks: Electron editors require explicit AX activation, IM clients often report zero-length `AXStaticText` while holding text in bounded ranges, and complex apps bury primary content inside deep container chains.

`computer-history-mcp` handles these differences with a **thin security kernel + two-tier `AppAdapter` meta-framework** in `native/macos/Sources/CollectorCore/` (macOS Swift 6) and `native/windows/collector/src/` (Windows Rust).

## Kernel Guarantees (Never Re-Implemented in Adapters)

Every adapter runs inside `SafeAXContext`. Privacy checks, metadata sanitization, and budget accounting are enforced automatically by the kernel on every AX query:

1. **Application & Desktop Gates**: Mandatory excluded families (1Password, Apple Passwords, Keychain Access, Bitwarden, Dashlane, LastPass, NordPass, Proton Pass, and Safari), silent System UI skips, user allowlist/denylist, unlocked desktop state, and inactive Secure Input.
2. **Private Window Blocking**: When `blockPrivateWindows` is enabled (default for `browser-family` and known browsers), the kernel checks the root window `AXTitle` in memory against all 28 multi-locale private/incognito indicators from `policy-catalog.json` plus native incognito chrome attributes before traversal, failing closed if the browser window title is unavailable (`nil`) and aborting with `.securityExcluded` without reading content or recording the blocked title.
3. **Protected Field Rejection & Batched Metadata**: `AXMetadataBatch` fetches 10 attributes (`AXRole`, `AXSubrole`, `containsProtectedContent`, `AXEnabled`, `AXTitle`, `AXDescription`, `AXURL`, `AXPosition`, `AXSize`, and `AXIdentifier`) in one public `AXUIElementCopyMultipleAttributeValues` call (never `AXValue`), caching node geometry and identifiers with zero extra IPCs. Whenever `AXSecureTextField`, a sensitive subrole, or `containsProtectedContent == true` is detected, field extraction aborts and `safeIdentifier`/`safeRect`/`safeTitle`/`safeDescription`/`safeURL` return `nil`.
4. **Display Text Extraction, `AXStaticText` Fast Path & Pruning**: Non-sensitive display roles (`AXHeading`, `AXLink`, `AXButton`, `AXTabButton`, `AXRadioButton`, `AXCell`, `AXWebArea`) reuse bounded `safeTitle` / `safeDescription` / `safeURL` directly from the metadata batch with zero extra IPC calls; empty disabled leaves (`enabled == false`, `childCount == 0`) are pruned. For `AXStaticText` nodes under `.boundedRangeProbe` whose `AXNumberOfCharacters` is missing or zero (common in QQ Electron and WeChat Qt), the kernel first reuses batched `safeTitle`/`safeDescription` (zero extra IPCs) or performs one safety-verified bounded `AXValue` read under the text budget, falling back to `AXStringForRange` binary probing (`maximumAttempts = 9` over `[1..256]`) only when `AXValue` is unavailable.
5. **Safe `AXParent` Chain Window Ownership Proof**: When an element's `AXWindow` and `AXTopLevelUIElement` both return absent (`attributeUnsupported` / `noValue`) and the adapter allows top-level fallback (`.allowTopLevelFallback` or `.allowUnfocusedWindow`), `WindowOwnership` walks `AXParent` up to 16 hops with cycle detection and per-hop PID verification to prove the focused element belongs to `AXFocusedWindow`.
6. **Unified `ReadBudget`**: Hard round `deadlineMs` (with final validation reserve), `maxCalls`, and `maxTextUnits` are metered directly on each underlying AX query.
7. **Low-Latency Fast Paths & Causal Ordering**:
   - **Single-Shot `StaticText` Fast Path**: `AXStaticText` leaves without reported lengths resolve in 0–1 IPC via `StaticTextFallback` (`safeTitle`/`safeDescription` -> bounded `AXValue`), with 9-attempt binary-search `StaticTextRangeProbe` fallback covering every length in `1...256`.
   - **`Return`-Triggered Fast Focused Read**: Pressing `Return` seals the input buffer immediately and signals a serial `.focusedFast` read (focused field + drained input only, skipping selection and surface tree traversal), then schedules a 200 ms `.full` surface refresh to capture the rendered update.
   - **Causal Input Drain Barrier**: Every verified `Session.read()` drain seals buffered `input.text` for the same verified context ahead of the enclosing `text.snapshot` / `surface.snapshot` via `InputTextReadGate.drainAtBarrier`, eliminating cross-read debounce timestamp inversions.
   - **Geometry-Guided Pane Header Preservation**: When an adapter opts in via `AppAdapterSpec.paneHeaderBand` (e.g. `PaneHeaderBandPolicy.chatHeader` on `qq` and `feishu`) and a focused tall content pane (`height >= 200`) sits `24–120 pt` below its split parent container, `WeightedSurfaceTraversal` runs a tightly bounded head-first lane (`<= 12` probes, `<= 2` title hits, skipping `AXToolbar`) to retain the active chat/pane header title ahead of deep message lists without app-specific DOM selectors.

## Built-In Adapters

Ten built-in adapters ship under `native/macos/Sources/CollectorCore/Adapters/` (macOS Swift: `ReadBudget.swift`, `AppAdapterSpec.swift`, `SafeAXContext.swift`, `SafeAXControlValue.swift`, `SurfaceCaptureRunner.swift`, data-table `DeclarativeAdapters.swift`, `AXSubtreeHelper.swift`, `WeChatAdapter.swift`, `FigmaAdapter.swift`, registered in `BuiltInAdapters.swift`) and `native/windows/collector/src/adapters/` (Windows Rust: `declarative.rs`, `wechat.rs`, `figma.rs`, kernel in `kernel.rs`, registered in `mod.rs`), with TypeScript (`BUILT_IN_ADAPTERS` in `src/shared/app-policy.ts`) and macOS Swift (`GeneratedPolicyCatalog`) generated from `src/shared/policy/policy-catalog.json` and mirrored in Windows Rust across both macOS bundle IDs and Windows application IDs (`.exe` basenames and UWP/MSIX Package Names):

| ID | Display Name | Mode | Target App Families (macOS & Windows) / Key Settings |
|---|---|---|---|
| `generic` | Generic Desktop Adapter | `fallback` | Fallback for unmatched apps (macOS: `.allowUnfocusedWindow`, `collapseEmptyContainers: true`, `surfaceMode: .axWithVisualFallback`, `pageSize: 16`, `maxNodeTextUnits: 256`; Windows: `FocusedOnly`, `pageSize: 8`, `maxNodeTextUnits: 128`) |
| `vscode-family` | VSCode & Electron Editors | `declarative` | macOS: `com.google.antigravity`, `com.google.antigravity-ide`, VSCode, VSCode Insiders, Cursor, Windsurf; Windows: `antigravity.exe`, `antigravityide.exe`, `code.exe`, `code-insiders.exe`, `cursor.exe`, `windsurf.exe` (`.manualAccessibility`, `.allowUnfocusedWindow`, `.boundedRangeProbe(maxUnits: 256)`, `ignoredSubroles: ["AXApplicationStatus"]`, `collapseEmptyContainers: true`, PUA Codicon glyph filtering, `pageSize: 16`) |
| `browser-family` | Web Browsers (Chromium & Firefox) | `declarative` | macOS: Chrome, Chrome Canary, Chromium, Brave, Edge, Arc, Dia, Vivaldi, Opera, Firefox, Nightly, Zen, Floorp, Comet, Atlas, Helium; Windows: `chrome.exe`, `chromium.exe`, `msedge.exe`, `brave.exe`, `vivaldi.exe`, `opera.exe`, `firefox.exe`, `zen.exe`, `floorp.exe`, `arc.exe`, `dia.exe`, `comet.exe` — plus dotted-prefix variants and automatic fallback for other non-excluded `browserFamilies` such as Orion, Tor, Waterfox, and LibreWolf (`.manualAccessibility`, `.allowUnfocusedWindow`, `blockPrivateWindows: true`, `collapseEmptyContainers: true`) |
| `terminal-family` | Terminals & CLI | `declarative` | macOS: Terminal, iTerm2, Ghostty, Warp, Kitty, WezTerm, Rio, Wave; Windows: `windowsterminal.exe`, `microsoft.windowsterminal`, `wt.exe`, `wezterm-gui.exe`, `alacritty.exe`, `warp.exe`, `waveterm.exe`, `rio.exe`, `conhost.exe`, `mintty.exe` (`.none`, macOS `.allowUnfocusedWindow` / Windows `AllowTopLevelFallback`, `maxNodeTextUnits: 1024`) |
| `qq` | Tencent QQ | `declarative` | `com.tencent.qq`, `qq.exe` (`.manualAccessibility`, `.allowUnfocusedWindow`, `.boundedRangeProbe(maxUnits: 256)`, macOS `paneHeaderBand: .chatHeader`, `chatPaneViewport: .multiColumnChat`) |
| `feishu` | Feishu / Lark | `declarative` | `com.electron.lark`, `com.bytedance.feishu`, `feishu.exe`, `lark.exe` (`.manualAccessibility`, `.allowUnfocusedWindow`, `.boundedRangeProbe(maxUnits: 256)`, `collapseEmptyContainers: true`, `paneHeaderBand: .chatHeader`) |
| `wechat` | WeChat | `custom` | `com.tencent.xinWeChat`, `wechat.exe`, `weixin.exe` (`.none`, `.allowUnfocusedWindow`, custom `extractSurface` matching Qt 4.x `AXIdentifier` / Windows dotted `AutomationId` with tail-first `chat_message_list` and declarative fallback) |
| `slack` | Slack | `declarative` | `com.tinyspeck.slackmacgap`, `slack.exe`, `91750d7e.slack` (`.manualAccessibility`, `.allowUnfocusedWindow`, `.boundedRangeProbe(maxUnits: 256)`, `collapseEmptyContainers: true`) |
| `typora` | Typora | `declarative` | `abnerworks.Typora`, `typora.exe` (`.enhancedUI`, `.allowUnfocusedWindow`, `pageSize: 16`, `maxNodeTextUnits: 512`) |
| `figma` | Figma | `custom` | `com.figma.Desktop`, `figma.exe` (`.enhancedUI`, `.allowUnfocusedWindow`, `.boundedRangeProbe(maxUnits: 256)`, `collapseEmptyContainers: true`, custom `extractSurface` prioritizing Tab Bar, `AXLandmarkMain` canvas selection, Right Inspector, and clipped Left Sidebar with declarative fallback on Home/File Browser) |

---

## Tier 1: Adding a Declarative Adapter as a Data Entry

Over 80% of application differences only require adding a `DeclarativeAdapter` static spec entry in `native/macos/Sources/CollectorCore/Adapters/DeclarativeAdapters.swift`, registering it in `BuiltInAdapters.swift`, and listing its bundle IDs in `src/shared/policy/policy-catalog.json` (regenerated via `node scripts/generate-policy.mjs`).

### Example: Adding a Linear Adapter

```swift
// In native/macos/Sources/CollectorCore/Adapters/DeclarativeAdapters.swift

public static let linear = DeclarativeAdapter(spec: AppAdapterSpec(
    id: "linear",
    displayName: GeneratedPolicyCatalog.displayName(forAdapter: "linear", fallback: "Linear Desktop"),
    matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "linear"),
    activation: .manualAccessibility,              // Wake Chromium/Electron AX tree
    windowAnchor: .allowTopLevelFallback,          // Keep window surface if focus transiently clears
    staticTextProbe: .standard,                    // Use .boundedRangeProbe(maxUnits: 256) if AXNumberOfCharacters lies
    preferredRoles: ["AXWebArea", "AXTextArea", "AXStaticText"],
    ignoredRoles: ["AXMenuBar", "AXToolbar"],
    pageSize: 16,
    maxNodeTextUnits: 512
))
```

Then register `DeclarativeAdapter.linear` in `BuiltInAdapters.specialized` (`Adapters/BuiltInAdapters.swift`) and add its entry to `src/shared/policy/policy-catalog.json` followed by `node scripts/generate-policy.mjs`.

### `AppAdapterSpec` Fields Reference

| Field | Options | When to Use |
|---|---|---|
| `activation` | `.none`, `.manualAccessibility`, `.enhancedUI` | Use `.manualAccessibility` for Electron / Chromium / VSCode forks whose AX trees stay dormant until requested. |
| `windowAnchor` | `.focusedOnly`, `.allowTopLevelFallback`, `.allowUnfocusedWindow` | Use `.allowTopLevelFallback` or `.allowUnfocusedWindow` when clicking message panes or WebAreas leaves `AXFocusedUIElement` unset (also enables safe `AXFocusedWindow` -> `AXMainWindow` fallback). |
| `staticTextProbe` | `.standard`, `.boundedRangeProbe(maxUnits: Int)` | Use `.boundedRangeProbe` when an app (such as QQ, Feishu, WeChat, or Slack) reports `AXNumberOfCharacters == 0` on non-empty `AXStaticText` nodes; reads up to `maxUnits` in a single shot with binary-search shrink fallback. |
| `preferredRoles` | `Set<String>` | Boost priority of document/chat roles during weighted traversal so deep content is reached before sidebars. |
| `ignoredRoles` | `Set<String>` | Prune noisy chrome (`AXMenuBar`, `AXToolbar`, scroll bars) without wasting AX IPC calls. |
| `ignoredSubroles` | `Set<String>` (default `[]`) | Prune noisy subrole subtrees such as VSCode's bottom extension status bar (`AXApplicationStatus`) without wasting AX IPC calls. |
| `collapseEmptyContainers` | `Bool` (default `false`) | Collapse empty, unfocused wrapper containers (`AXGroup`, `AXScrollArea`, `AXSplitGroup`, `AXLayoutArea`) in output and re-parent retained descendants to the nearest retained ancestor (used by `generic`, `vscode-family`, `browser-family`, `feishu`, `slack`, and `figma` on macOS). |
| `surfaceMode` | `.axOnly`, `.axWithVisualFallback`, `.visualPreferred` (default `.axOnly`) | Non-authorizing adapter hint controlling whether macOS Layer 1 Visual OCR fallback may activate on opaque windows when the user explicitly opts the application in (`generic` uses `.axWithVisualFallback`). |
| `paneHeaderBand` | `PaneHeaderBandPolicy?` (default `nil`) | Opt-in geometry band (such as `.chatHeader` on `qq` and `feishu`) that prioritizes a split-pane top header band above tall content panes. |
| `chatPaneViewport` | `ChatPaneViewportPolicy?` (default `nil`) | Opt-in multi-column chat geometry policy (such as `.multiColumnChat` on `qq`) that prunes left/right auxiliary sidebars and `<= 4 pt` collapsed virtualized stubs while retaining top profile chrome and the active chat column. |
| `extraRolePolicies` | `[String: WeightedSurfaceRolePolicy]` (default `[:]`) | Opt-in non-text role policies (`.wrapper`, `.semantic`, `.composite`) for additional AX control roles (e.g., `AXSlider`) without affecting `generic`, granting `.text`, or weakening security role blocks. |
| `extraObservedNotifications` | `[ObservedAXNotification]` (default `[]`) | Opt-in extra AX notifications (`.application`, `.window`, or `.focusedField` scope, capped at 8, excluding reserved focus/text/menu notifications) that strictly mark the session dirty under the shared observer deadline without reading values. |
| `pageSize` | `Int` | Child pagination batch size per container query (typically `8`–`24`). |
| `maxNodeTextUnits` | `Int` | Per-node UTF-16 truncation limit for value text and batched `AXTitle`/`AXDescription`/`AXURL` display text. |
| `blockPrivateWindows` | `Bool` (default `false`) | Set `true` for browsers (also enforced automatically for known browser bundle families) to refuse private/incognito window titles before traversal. |

---

## Tier 2: Custom `extractSurface` Hook

Implement `extractSurface(context:)` on `AppAdapter` only when declarative weighted traversal cannot express an application's structure (for example, Qt split panes where recent messages sit at the tail of a virtualized `AXList` identified by `AXIdentifier`).

### Example: Built-In `WeChatAdapter` (Qt 4.x)

`WeChatAdapter` uses `AXNodeInfo.identifier` (populated directly from `AXMetadataBatch` with zero extra IPCs) to skip the left navigation bar and `session_list`, extract the active chat header (`current_chat_name_label`), read the tail of `chat_message_list` (filtering out zero-size `virtual_cell` placeholders), and read `chat_input_field`:

```swift
public struct WeChatAdapter: AppAdapter {
    public let spec = AppAdapterSpec(
        id: "wechat",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "wechat", fallback: "WeChat"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "wechat"),
        activation: .none,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: ["AXList", "AXTable", "AXRow", "AXScrollArea", "AXStaticText", "AXTextArea", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256
    )

    public func extractSurface(context: SafeAXContext) -> CustomSurfaceResult? {
        // 1. Walk shallowly from `context.root`, pruning `session_list` and left-nav buttons.
        // 2. Locate `current_chat_name_label` (chat header), `chat_message_list` (read tail
        //    children via `children(of:offset:limit:)`, skipping `virtual_cell`), and
        //    `chat_input_field` (marking `isFocused` when matching `context.focus`).
        // 3. Return `nil` if neither `chat_message_list` nor `chat_input_field` is found so
        //    `SurfaceCaptureRunner` automatically falls back to standard declarative traversal.
        ...
    }
}
```

## Testing Your Adapter

Add a unit test in `native/macos/Tests/CollectorCoreTests/AppAdapterTests.swift` verifying:
1. `AppAdapterRegistry` resolves your target bundle ID to your adapter's `id`.
2. Synthetic AX trees exercise your `windowAnchor`, `staticTextProbe`, or custom `extractSurface` path while respecting `ReadBudget` and protected-field rejection.

Run:

```bash
swift test --package-path native/macos
```

## Visual OCR Fallback for Opaque GPU / 3D Applications (macOS)

GPU-drawn applications (such as Blender, `org.blenderfoundation.blender`, documented in [layout-guides/blender.md](../layout-guides/blender.md)) render their entire interior workspace through OpenGL, Metal, or Vulkan without exposing interior AX child controls. `computer-history-mcp` complements Accessibility adapters with a two-layer pipeline that never replaces AX for normal UIs or native OS dialogs:

1. **Layer 0: Passive Opaque Window Discovery (`OpaqueSurfaceClassifier` & `isOpaqueWindowDiscoveryCandidate`)**:
   - In the macOS Collector (`native/macos/Sources/CollectorCore/VisualSurfaceFallback.swift`), `OpaqueSurfaceClassifier.shouldUseVisualFallback` marks a window as structurally opaque only when `surfaceMode != .axOnly`, `focusAbsent == true`, window bounds are at least `200 x 150 pt`, zero interior semantic AX nodes exist beyond the root `AXWindow` and duplicate titlebar `AXStaticText` (`y <= 44 pt`), and traversal had zero security-pruning or budget-abort reasons (only benign `bounded-ax-tree` / `tree-role-unsupported`). Native OS dialogs (`NSSavePanel` / `NSOpenPanel`) expose focused controls and interior AX nodes, so they remain automatically on pure AX with zero OCR.
   - On the Host, `isOpaqueWindowDiscoveryCandidate` (`src/shared/app-policy.ts`) mirrors this structural predicate over admitted full-window `ax.tree` / `uia.tree` snapshots (excluding mandatory-excluded apps, System UI, browsers, and apps with dedicated built-in adapters). `CollectorSupervisor` collects up to `16` unique application IDs (`MAX_OPAQUE_DISCOVERY_APPS`) in `status.collector.opaqueApplicationIds` so the Web Control Panel can offer one-click opt-in without touching pixels or extending Wire v1.
2. **Layer 1: Opt-In Single-Window Visual OCR (`VisualSurfaceCapture` & `VisualSurfaceCache`)**:
   - Activates on macOS only when the application ID is explicitly authorized in `visualFallbackApplicationIds` (with `captureScope: "window"`, `fieldSecurity: "denylist"`, and macOS `Screen Recording` permission granted).
   - `VisualSurfaceCapture` (`native/macos/Sources/CollectorRuntime/Surface/VisualSurfaceCapture.swift`) uniquely resolves the layer-0 `SCWindow` via fail-closed `CGWindowIdResolver` (matching PID, bundle ID, window bounds, and title), captures a single window-scoped, shadow-free, child-window-free in-memory `CGImage` via `ScreenCaptureKit` (`SCScreenshotManager.captureImage`), hashes it into a `128 x 128 pt` 64-bit FNV-1a `TileHashGrid` (~2–4 KB, zero retained pixel bytes) to skip unchanged frames or isolate localized dirty ROIs (`<= 30%` area), and runs offline Apple `Vision` (`VNRecognizeTextRequest` with `recognitionLevel = .accurate`, `usesLanguageCorrection = false`, `minimumTextHeight = 0.008`, and non-blocking per-CDHash ANE warmup) using `visualOcrLanguages` (1–4 unique tags selected from `en-US`, `zh-Hans`, `zh-Hant`, `ja-JP`, `ko-KR`; default `["en-US"]`).
   - `VisualSurfaceCache` performs spatial line grouping and same-row label+value coalescing (`4 pt` `x`/`y`/`width` and `2 pt` `height` quantization; `<= 36 pt` general gap, or `<= 104 pt` when a lettered label precedes a compact numeric/unit readout `<= 140 pt` wide), assigns deterministic spatial IDs (`ocr-r<row>-c<col>` where `row = round(y / 12)` and `col = round(x / 16)`), ranks freshly dirtied ROI items ahead of Tier-2 alphanumeric parameter readouts under `maxTreeNodes`, and emits standard `surface.snapshot` frames with `source: "vision.ocr"`, keeping node `0` as the AX root `AXWindow` (including `AXDocument` file URIs for apps like Blender).

## Per-App Layout Guides (`layout-guides/`) & `history_chat_stream`

Collector adapters capture raw evidence only; they do not inject semantic guesses (such as speaker identity or chat type) into stored records. When an application has useful spatial layout semantics or AX/UIA/OCR virtualization boundaries (such as QQ's two-column bubble alignment, Feishu/WeChat's single-column/full-width constraints, Figma's four-zone selection hierarchy in [figma.md](../layout-guides/figma.md), Blender's dual-mode AX chrome vs. Layer 1 Vision OCR tiled workspace in [blender.md](../layout-guides/blender.md), or VSCode/Antigravity's multi-pane workbench and pruned status bar in [vscode-family.md](../layout-guides/vscode-family.md)), document them in a plain Markdown guide under `layout-guides/<id>.md` with YAML frontmatter (`id`, `name`, `bundleIds`, `platform`, `summary`). All eleven built-in guides (`_generic.md`, `blender.md`, `browser-family.md`, `feishu.md`, `figma.md`, `qq.md`, `slack.md`, `terminal-family.md`, `typora.md`, `vscode-family.md`, and `wechat.md`) ship with `platform: all` and cover both macOS bundle IDs and Windows executable / MSIX package IDs. Users can also hot-drop overrides or custom app guides into `<dataDir>/layout-guides/*.md`.

The MCP server exposes these guides and chat projections without bloating `history_layout` responses:
- `initialize` advertises `capabilities.resources` and concise `instructions`.
- `history_layout` appends a lightweight `layoutGuide` pointer (`{ available, id, uri }` or `_generic` fallback).
- `history_layout_guide` (tool, `read` scope) lists available guides or returns the matched guide alongside `_generic`.
- `history_chat_stream` (tool, `read` scope; implemented in `src/shared/chat-stream.ts` and `src/host/service/chat-stream.ts`) provides a read-only Host-side projection reconstructing deduplicated chronological **WeChat** and **QQ** conversations directly from stored history without Wire v1 or native collector changes, aligned with [wechat.md](../layout-guides/wechat.md) and [qq.md](../layout-guides/qq.md):
  - **WeChat (`com.tencent.xinWeChat`, `wechat.exe`, `weixin.exe`)**: buckets sessions by `current_chat_name_label` header text rather than rotating `windowId`; rejects non-chat viewers lacking `AXList` and `<= 4 pt` virtual placeholder stubs while preserving partially scrolled `y < 0` rows; normalizes transiently expanded time dividers to trailing `HH:MM`; detects group chats via `+22 pt` short single-line row height (`~79 pt` other vs. `~57 pt` self / 1-on-1) with self-only group safeguards; parses quoted replies (`"<reply>\n引用 <author> 的消息 : <quoted>"`) in linear `O(n)` time (`parseWeChatQuote`) for retroactive `quoted_author_anchor` attribution (requiring positive peer and single-non-peer evidence before inferring `selfNickname` in 1-on-1 chats); and correlates composer clears (`composer_exact`, `composer_fuzzy_ime` for IME `Space+Return` races, `composer_attachment` for `U+FFFC` image/mixed sends) alongside first-person system notices (`system_first_person`).
  - **Tencent QQ (`com.tencent.qq`, `qq.exe`)**: rejects merged-forward history popups (focused `AXWebArea` without a composer) and multi-select forward dialogs (`"发送给:"` with `"[合并转发]"` / `"留言"`); strips clipped `<= 4 pt` top-edge stubs, centered drag-drop overlays, tiny emoji-reaction counters (`height <= 14.5 pt` in compact `<= 28 x 20 pt` parents), orphan sender headers whose bubble body was clipped, and `LV` level or role badges (`"群主"`, `"管理员"`) from sender headers; detects nested indented quoted-reply subgroups (`height <= 15 pt`, indented inside a distinct parent `AXGroup` and `>= 6 pt` right of body text); joins same-line inline spans (`|dy| <= 3 pt`); and assigns speakers symmetrically via two-column bubble alignment (`geometry_column`) anchored by top-left profile `selfNickname` hints and composer width ratio.
- `resources/list` and `resources/read` (`read` scope) expose each guide as `computer-history://layout-guides/{id}` (`text/markdown`).

## Windows Adapter Architecture & Conventions (`native/windows/`)

Phases 0–4 ship full 10-adapter parity under `native/windows/collector/src/adapters/` (`mod.rs`, `kernel.rs`, `declarative.rs`, `wechat.rs`, `figma.rs`, Rust `windows-rs`), enforcing the same security kernel invariants and cross-platform wire conventions as macOS:

1. **`SafeSurfaceContext`, `KernelSurfaceContext`, & Unified `SurfaceCaptureRunner::run`**: All live Windows surface captures — both custom extractors (`adapters/wechat.rs`, `adapters/figma.rs`) and declarative weighted traversals — execute through the unified `SurfaceCaptureRunner::run` + `KernelSurfaceContext` pipeline in `adapters/kernel.rs` (backed by `LiveUiaSurfaceBackend` in `uia_worker/surface_backend.rs` and `MockSurfaceBackend` in `tests/common/mod.rs`, tested across `tests/adapter_kernel.rs`, `tests/adapter_wechat.rs`, `tests/adapter_figma.rs`, and `tests/uia_live.rs`), with all internal security and budget state kept module-private inside `kernel.rs` and guaranteeing fail-closed `UIA_IsPasswordPropertyId` / `TextSecurityGate` rejection, PID ownership checks, `ReadBudget` accounting, lazy head/tail child paging, cached-name `AXStaticText` fast paths, PUA Codicon filtering, and post-gate `AXWebArea` / `AXLink` `ValuePattern` URL extraction.
2. **UIA -> Canonical `AX*` Role & Subrole Mapping**: The Windows Collector maps UIA `ControlType` values to canonical `AX*` `SurfaceNode.axRole` names and enriches container semantics from UIA `LandmarkType`, `AriaRole`, `HeadingLevel`, and `AutomationId`:
   - `UIA_MainLandmarkTypeId` / `AriaRole="main"` -> `AXLandmarkMain` (Figma canvas selection).
   - `AriaRole="group"` / `"region"` / `"application"` -> `AXApplicationGroup` (Figma selection layers).
   - `UIA_StatusBarControlTypeId` / `AriaRole="status"` / `AutomationId="workbench.parts.statusbar"` -> `AXApplicationStatus` (pruned by `vscode-family`).
   - `HeadingLevel > None` / `AriaRole="heading"` on `Text`, `Group`, and `Custom` controls -> `AXHeading`.
   - Unmapped controls omit `axRole` and fall back to the generic `SurfaceNode.role` category (`text`, `editable`, `container`, `terminal`, `other`), preserving zero-change compatibility with downstream MCP consumers and `layout-guides/`.
3. **Custom Windows `WeChatAdapter` & `FigmaAdapter`**:
   - **`WeChatAdapter` (`wechat.exe`, `weixin.exe`)**: Matches Qt 4.x dotted `AutomationId` suffixes (`current_chat_name_label`, `chat_message_list`, `chat_input_field`), prunes `session_list`, reads `chat_message_list` tail-first, drops `virtual_cell` / zero-size placeholders while keeping partially scrolled rows (`y < 0 && height > 0`), and falls back automatically to declarative traversal when the chat view is absent.
   - **`FigmaAdapter` (`figma.exe`)**: Extracts the four-zone Design & Slides editor layout (Top File Tab Bar with Windows titlebar controls `Close`/`Maximize`/`Minimize`/`Menu` pruned, `AXLandmarkMain` canvas/slide selection with `AXApplicationGroup` layers, Right Inspector, and Left Sidebar with offscreen rows `y < 0`, `height <= 1`, or `y >= windowSize.height` clipped), falling back automatically on Home / File Browser views.
4. **Windows `applicationId` Convention**: Win32 / Electron / Qt apps emit lowercase `.exe` basenames (`code.exe`, `msedge.exe`, `1password.exe`). UWP / MSIX apps (including `ApplicationFrameHost.exe`-hosted windows) resolve the inner application process and emit the lowercase Package Name without `_<publisherId>!Entry` (e.g., `microsoft.windowsterminal`, `91750d7e.slack`).
5. **Delivery Status**:
   - **Shipped (Phases 0–5B)**: Storage lock, native DPAPI key store, isolated MTA COM UIA worker + Job Object, core UIA capture, all 10 built-in Windows `AppAdapter` implementations (including custom `WeChatAdapter` & `FigmaAdapter`), cross-platform `layout-guides/*.md`, Win32 Raw Input `input.activity` (`win32.listen-only`), UIA top menu bar `menu.action` (`uia.menu`), pure `InputTextCore`, and live Windows `input.text` (`win32.unicode`) with hybrid TSF/IMM32 CJK IME capture and `ReadRecovery`.
   - **Not Applicable on Windows**: macOS-specific `textMarkers` (`not-applicable-windows`).
