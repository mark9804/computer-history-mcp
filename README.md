# computer-history-mcp

Host-agnostic local desktop history daemon, Web Control Panel, macOS Menu Bar host app, and scoped Model Context Protocol (MCP) server (`v0.9.0`).

`computer-history-mcp` captures user-authorized desktop text, selections, input text, and window layout geometry into a local AES-256-GCM segment store. Humans manage permissions, capture scope, audit logs, retention, and token leases through a local Web UI (and macOS Menu Bar app); AI agents (Antigravity, Claude Code, Cursor, etc.) query retained context through a least-privilege MCP interface.

## Architecture

```text
+---------------------------+        Admin Bearer Token        +------------------------------------+
|  Browser Control Panel    | <------------------------------> |  computer-history-mcp serve        |
|  http://127.0.0.1:43180/  |        REST /api/* + Static      |  (Node HTTP Daemon, 127.0.0.1)     |
|  5 Tabs + Version/Channel |                                  |  Optional macOS Host:              |
+---------------------------+                                  |  ComputerHistoryHost.app + Sparkle |
                                                               +--------+------------------+--------+
+---------------------------+     Scoped Client Lease Token             |                  |
|  AI Agents (Antigravity,  |     POST /mcp (Streamable HTTP)           |                  |
|  Claude Code, Cursor)     | <-----------------------------------------+                  |
|  or `stdio` proxy CLI     |     8 Tools (incl. history_chat_stream)   |                  |
+---------------------------+                                           |                  |
                                                   +--------------------+                  v
                                                   |                            +-----------------------+
                                                   v                            |  Native Collector     |
                                    +------------------------------+            |  - macOS Dual-Worker  |
                                    |  SegmentStore & AuditStore   |            |    AX + Visual OCR    |
                                    |  - store.lock + seg-*.cah    |            |  - Windows Rust UIA   |
                                    |  - AEAD v1/v2/v3 + Keychain/ |            |  - Pre-read Gates     |
                                    |    DPAPI 32B Master Key      |            +-----------------------+
                                    |  - audit/audit-*.jsonl (0600)|
                                    +------------------------------+
```

## Quickstart

### macOS (Full Local Daemon + Native AX Collector)

Requirements: macOS 15+ (Sequoia), Node.js `>= 24.12.0`, pnpm, and Xcode 16+ / Swift 6.0 Command Line Tools (`swift` / `clang`).

```bash
pnpm install
pnpm build:storage-lock
pnpm build:native
pnpm build
pnpm serve
```

#### macOS Desktop App, Background Service (`LaunchAgent`) & Auto-Updates

To run `computer-history-mcp` without keeping a terminal window open and pin macOS TCC (`Accessibility`, `Input Monitoring`, `Screen Recording`) and Keychain ACLs to a signed application bundle (`~/Applications/ComputerHistoryHost.app`, bundle ID `com.computer-history.mcp.host`, `LSUIElement = true`):

```bash
# Build the local CLI, then build, sign (auto-detects Developer ID Application; falls back to ad-hoc),
# and install ~/Applications/ComputerHistoryHost.app (default update channel: stable)
pnpm build
pnpm build:macos-app -- --install

# Local developer dogfood builds can default to the canary update channel:
pnpm build:macos-app -- --install --channel canary

# Install and start the per-user Aqua LaunchAgent (`com.computer-history.mcp.host`).
# Safely stops and takes over any standalone Finder-launched ComputerHistoryHost.app holding host-app.lock.
computer-history-mcp service install   # or: pnpm service:install

# Inspect LaunchAgent, host-app.lock / store.lock, saved capture state, and loopback server status
computer-history-mcp service status    # or: pnpm service:status

# Stop and remove the LaunchAgent (also safely stops a Finder-launched host; preserves data & .app)
computer-history-mcp service uninstall # or: pnpm service:uninstall
```

- **Menu Bar Controls**: Start, pause, resume, or stop capture; **Open Control Panel...**; **Copy MCP Endpoint URL**; **Reload Collector**; **Authorize Keychain Access...** (one-time Admin-only `POST /api/key/authorize` migration for stores originally initialized by unsigned local binaries); **Launch at Login**; **Check for Updates...**; and **Update Channel** (`Stable` / `Canary`).
- **Desired Capture State Persistence**: Capture desired state persists in `0600` `<dataDir>/capture-state.json`. If Admin left capture running before quit or reboot, capture auto-resumes on login with the saved scope; if paused, stopped, or forgotten, it stays stopped.
- **Signed & Notarized Sparkle 2 Updates (`stable` & `canary` Channels)**:
  - `scripts/build-macos-app.mjs --channel <stable|canary>` (default `stable`) writes `CHDefaultUpdateChannel` and `CHCanaryFeedURL` alongside `SUFeedURL` and `SUPublicEDKey` in `Info.plist`.
  - Users can switch channels anytime in the Menu Bar (**Update Channel** -> **Stable** / **Canary**), persisted in `0600` symlink-safe `<dataDir>/update-channel.json`.
  - **`stable` channel** (`vX.Y.Z`, `CFBundleVersion = X.Y.Z.10000`): published to GitHub Latest Release (`.../releases/latest/download/appcast.xml`, `SUFeedURL`), strictly excluding canary items.
  - **`canary` channel** (`vX.Y.Z-canary.N`, `CFBundleVersion = X.Y.Z.N`, triggered by tag push or `workflow_dispatch` `channel=canary` with auto-incrementing `N`): published as a GitHub Pre-release and updates the rolling `canary` feed (`.../releases/download/canary/appcast.xml`, `CHCanaryFeedURL`) carrying `<sparkle:channel>canary</sparkle:channel>` alongside the latest stable item.
  - Background checks surface gentle menu bar reminders rather than interrupting modal dialogs, never auto-install without confirmation (`SUAutomaticallyUpdate = false`), and enforce both Apple Developer ID + Notarization and Sparkle Ed25519 signature verification (`SUPublicEDKey`).

### Windows (Local Daemon + Native Rust UIA Collector & DPAPI Key Store)

Requirements: Node.js `>= 24.12.0`, pnpm, Visual Studio 2022/2026 Build Tools (Desktop development with C++ workload + Windows 11 SDK), and Rust (`stable-x86_64-pc-windows-msvc`).

```powershell
pnpm install
pnpm build:native
pnpm test
pnpm serve
```

> **Windows Collector Status**: Phases 0–5 (full Windows parity except macOS-only `textMarkers` and macOS Layer 1 `vision.ocr`) are shipped in the unified Rust (`windows-rs`) workspace (`native/windows/` -> `contract`, native Win32 DPAPI `computer-history-key-store.exe`, and `computer-history-collector.exe`), including the out-of-process MTA COM UIA worker with Job Object isolation, shared-memory progress fence, and `ReadRecovery` timeout recovery; WTS/`OpenInputDesktop` lock detection; `ES_PASSWORD`/`UIA_IsPasswordPropertyId`/incognito/policy pre-read privacy gates; focused text (`uia.text`/`uia.value`), selection (`uia.text`), and window surface (`uia.tree`); coarse `input.activity` (`win32.listen-only` via Win32 Raw Input); foreground top menu bar `menu.action` (`uia.menu`); live `input.text` (`win32.unicode`) with non-mutating `ToUnicodeEx(..., wFlags = 0x0004)` translation and hybrid CJK IME handling (modern TSF/UIA controls via agile MTA COM `IUIAutomation3::AddTextEditTextChangedEventHandler` with `TextEditChangeType_Composition` prefix purge + `VK_RETURN` suppression and gated `TextEditChangeType_CompositionFinalized` committed Unicode capture; legacy non-TSF IMM32 controls where UIA `TextEdit` events are unavailable via bounded `<= 25ms` `SendMessageTimeoutW` (`SMTO_ABORTIFHUNG`) `IMC_GETOPENSTATUS`/`IMC_GETCONVERSIONMODE` (`IME_CMODE_NATIVE`) probe suppressing raw pinyin/Return leakage while final committed text is captured via `text.snapshot`, never calling blocking `SendMessageW`); `--permissions` and `--navigate-source`; per-app tuning across all 10 built-in Windows adapters (including custom `WeChatAdapter` & `FigmaAdapter`, UIA `LandmarkType`/`AriaRole`/`StatusBar` canonical mapping, and 11 cross-platform `layout-guides/*.md`); and Windows default capture options enabling all channels by default (`inputText`, `inputActivity`, `menuActions`, `selectionCapture`, `captureScope: 'window'`) with only macOS-specific `textMarkers` disabled (`not-applicable-windows`)—see [native/windows/README.md](native/windows/README.md) and [docs/roadmap.md](docs/roadmap.md).

## Web Control Panel

When `computer-history-mcp serve` (or `ComputerHistoryHost.app`) starts, it listens on `127.0.0.1:43180` and prints a local login URL:

```text
Web UI:   http://127.0.0.1:43180/#token=<admin-token>
MCP HTTP: http://127.0.0.1:43180/mcp
```

1. Open the printed `Web UI` link in your browser (or click **Open Control Panel...** from the macOS Menu Bar). The `#token=...` fragment is stored in `sessionStorage` and immediately cleared from the URL bar.
2. The top header displays the active version badge (`v0.9.0` or `v0.9.1-canary.N`) and update-channel badge (`Stable` / `Canary`) backed by `StatusApiResponse.appInfo` from `GET /api/status`, alongside language switching (`EN` / `中文`) and configurable auto-refresh.
3. The panel is organized into five tabs:
   - **Overview & Permissions**: Initialize the encryption key (with live `storageInitProgress` across `key`, `scanning`, `loading`, `evicting`), control capture lifecycle, check/request macOS **Accessibility**, **Input Monitoring**, and opt-in **Screen Recording** permissions (Windows UIA requires no separate TCC grant), inspect segment store & collector telemetry, and act on detected opaque-app suggestions.
   - **Capture Scope & Adapters**: Configure surface depth (`focused` / `region` / `window`), capture channels, sampling & field security (`denylist` / `strict`), application allowlist/denylist, **Visual OCR Fallback (Layer 1)** (`visualFallbackApplicationIds`, `visualOcrLanguages`), and browse registered built-in adapters.
   - **MCP Access (Client Tokens)**: Issue scoped `chmcp_...` client tokens, copy ready-to-paste HTTP or `stdio` MCP config JSON, revoke leases, and jump directly into per-token audit logs via **View Logs**.
   - **Permissions & Audit**: Adjust the audit `logLevel`, inspect filtered MCP tool calls, OS permission changes, collector gate pauses, and admin actions, jump from referenced `eventId`/`snapshotId` chips directly into **History & Forget**, or independently clear the audit log.
   - **History & Forget**: Search retained observations by keyword, bundle ID, kind, and time range; inspect raw records or switch between **List** and **Visual** window layout inspection; activate the source application; and permanently delete older or all encrypted history segments.

## Connecting Antigravity / Claude / Cursor via MCP

After creating a Client Token in **MCP Access (Client Tokens)**, click **Copy HTTP MCP Config JSON** or **Copy stdio MCP Config JSON**.

### Option A: Streamable HTTP (Direct)

```json
{
  "mcpServers": {
    "computer-history": {
      "url": "http://127.0.0.1:43180/mcp",
      "headers": {
        "Authorization": "Bearer chmcp_<your_client_token>"
      }
    }
  }
}
```

### Option B: `stdio` Proxy (Recommended for Local Source Checkout)

Use the full `node` and `dist/server/cli.js` paths (the Web Control Panel's **Copy stdio MCP Config JSON** button fills both paths automatically for your machine):

```json
{
  "mcpServers": {
    "computer-history": {
      "command": "/full/path/to/node",
      "args": ["/full/path/to/repo/dist/server/cli.js", "stdio"],
      "env": {
        "COMPUTER_HISTORY_TOKEN": "chmcp_<your_client_token>",
        "COMPUTER_HISTORY_URL": "http://127.0.0.1:43180/mcp"
      }
    }
  }
}
```

### Exposed MCP Tools

| Tool | Required Scope | Purpose |
|---|---|---|
| `history_status` | `read` | Service state, permissions summary, active capture scope, and retained time range |
| `history_search` | `read` | Search retained observations by keyword, bundle ID, kind, and time window |
| `history_read` | `read` | Read the full observation record by `id` (`eventId` or `snapshotId`) |
| `history_layout` | `read` | Read window-relative node bounds and text from a surface snapshot |
| `history_layout_guide` | `read` | Read cross-platform per-app layout guides (or list all 11 built-in guides) for interpreting `history_layout` responses |
| `history_chat_stream` | `read` | Reconstruct deduplicated chronological WeChat and QQ conversations (messages, speaker attribution basis, reply quotes, unsent composer drafts, and coverage gaps) without paginating raw surface snapshots |
| `history_pause` | `pause` | Pause active capture immediately (cannot start or resume capture) |
| `history_reload` | `reload` (opt-in) | Hot-reload the native Collector (`collector`) or restart the local daemon (`server`); preserves an already-running scope only, never auto-starts |

## DeepSeek Harness Plugin

The repository includes a TypeScript DeepSeek Harness bundle in [`plugin/harness/deepseek-harness/`](./plugin/harness/deepseek-harness/README.md). It registers one managed MCP server (`computer_history`) through DSH's official MCP manager, adds a **Settings → 计算机使用历史** page, and contributes an on-demand `computer-history` skill. It adds no always-on prompt and no custom tool wrapper.

- Requires DeepSeek Harness `^0.4.0-rc.1` and Node.js `>=24.12.0`. Connections are validated server-side: HTTP mode allows only loopback `http(s)` URLs (`localhost`, `127.0.0.0/8`, or `[::1]`), and stdio mode allows only `http://127.0.0.1`, `http://localhost`, or `http://[::1]`. Remote hosts and `${...}` credential-template placeholders are rejected; pasted `Authorization` and `COMPUTER_HISTORY_TOKEN`/`URL` values are consumed as the token/URL, while extra stored env/header entries cannot reuse those reserved names.
- Tools appear as `mcp__computer_history__history_*`. DSH's scope-filtered `tools/list` result is authoritative: `history_pause` and `history_reload` are exposed only when the client token grants those scopes.
- The settings page lets the user enter the client token and choose **HTTP**, **stdio**, or **Advanced** (paste an MCP config copied from this app's Web UI). The token is stored in DSH credentials as `COMPUTER_HISTORY_MCP_TOKEN`, never in plugin config or the repository; non-secret connection fields are saved through DSH's config editor.
- The `computer-history` skill is model- and user-invocable and loaded on demand. It explains tool choice, literal search and time fields, layout guides, and chat attribution/coverage fields without prescribing a fixed call order.
- Raw MCP results are passed through unchanged. The plugin does not capture, store, start capture, change scope, or modify server-side data.

See the [plugin README](./plugin/harness/deepseek-harness/README.md) for the build/install steps, the HTTP / stdio / Advanced settings flow, and limitations.

## Opt-In Visual OCR Fallback (`vision.ocr`)

GPU-drawn creative and 3D applications (such as Blender) often expose zero interior Accessibility controls beyond the outer window frame. On macOS, `computer-history-mcp` provides an opt-in two-layer Visual OCR pipeline:

- **Layer 0 (Opaque Window Discovery)**: `OpaqueSurfaceClassifier` (Swift) and `isOpaqueWindowDiscoveryCandidate` (host) identify admitted full-window AX snapshots with zero interior semantic controls and non-trivial bounds (`>= 200x150 pt`), surfacing detected bundle IDs (`opaqueApplicationIds`) as one-click suggestions in **Overview & Permissions** and **Capture Scope & Adapters**. Native OS file dialogs (such as `NSSavePanel`) expose real AX controls and remain on pure AX.
- **Layer 1 (Opt-In `ScreenCaptureKit` + Apple `Vision` OCR)**: Disabled by default. Enable per application by adding bundle IDs to `visualFallbackApplicationIds` (max 64 entries) with `captureScope: 'window'`, `fieldSecurity: 'denylist'`, and macOS **Screen Recording** permission granted. `VisualSurfaceCapture` captures only the single matched layer-0 window in memory via `ScreenCaptureKit` (never full screen, zero image files written to disk), diffs `128x128 pt` FNV-1a tile hashes to skip unchanged frames or OCR only dirty regions of interest, runs offline Apple `Vision` recognition using configured `visualOcrLanguages` (`en-US`, `zh-Hans`, `zh-Hant`, `ja-JP`, `ko-KR`; 1–4 languages, default `['en-US']`), and emits quantized `vision.ocr` `surface.snapshot` observations after post-capture privacy re-validation.
- **Hard Privacy Boundaries**: Mandatory excluded apps, System UI, and browsers are strictly forbidden from `visualFallbackApplicationIds`, and all pre-read gates (lock screen, Secure Input, exclusions) run before any screenshot is requested.

## Permissions & Audit Log

The **Permissions & Audit** tab exposes an append-only, bounded audit trail managed by `AuditStore` (`src/server/audit-store.ts`):

- **Bounded Zero-Idle-RAM Storage**: Writes `0600` JSONL records to `<dataDir>/audit/audit-<slot>.jsonl` (default 8 rotating 1 MiB files) with persisted configuration in `<dataDir>/audit/config.json`.
- **Configurable Log Levels**: Choose `verbose`, `info`, `warning`, or `error` in the Web UI to balance detail against protocol chatter (with an inline filter toggle hiding `ping`, `tools/list`, and `resources/list` while keeping `initialize`).
- **Zero-Content MCP Attribution**: Records client lease ID/label, tool name, sanitized query parameters, response size, latency, structured counts, and matched `eventId`/`snapshotId` lists — **never** storing captured desktop text, chat bodies, or raw tokens. Because audit logs hold no captured text, History **Forget** stays cryptographically and operationally independent from audit retention, while **Clear Audit Log** clears audit records separately.
- **Cross-Tab Investigation**: Click **View Logs** on any lease in **MCP Access** to filter the audit log to that client token, and click any referenced `eventId`/`snapshotId` inside an audit detail drawer to inspect the corresponding record in **History & Forget** (or report cleanly if forgotten or expired).

## Built-In Application Adapters & Layout Guides

Both the macOS Swift 6 Collector (`native/macos/`) and Windows Rust Collector (`native/windows/`) pair a thin accessibility security kernel with ten built-in adapters (`generic` fallback, seven declarative adapters, and two custom `extractSurface` adapters), with TypeScript and macOS Swift policy tables generated from `src/shared/policy/policy-catalog.json` (and mirrored in Windows Rust): `vscode-family` (Antigravity, VSCode, VSCode Insiders, Cursor, Windsurf), `browser-family` (Chrome, Chromium, Brave, Edge, Arc, Dia, Vivaldi, Opera, Firefox, Nightly, Zen, Floorp, Comet, Atlas, Helium, plus dotted-prefix variants and other non-excluded `browserFamilies` such as Orion, Tor, Waterfox, and LibreWolf), `terminal-family` (Terminal, iTerm2, Ghostty, Warp, Kitty, WezTerm, Rio, Wave, Windows Terminal, Alacritty, ConHost, Mintty), `qq`, `feishu`, `wechat` (WeChat Qt 4.x custom `extractSurface` with `AXIdentifier` / Windows dotted `AutomationId` matching), `slack` (including Windows MSIX `91750d7e.slack`), `typora`, and `figma` (Figma Design & Slides custom four-zone `extractSurface`). Eleven paired cross-platform `layout-guides/*.md` (`platform: all`: `_generic`, `blender`, `browser-family`, `feishu`, `figma`, `qq`, `slack`, `terminal-family`, `typora`, `vscode-family`, `wechat`) document app-specific coordinate semantics — including [layout-guides/blender.md](layout-guides/blender.md) for dual-mode Layer 0 AX vs. Layer 1 `vision.ocr` tiled workspaces. See [docs/adapters.md](docs/adapters.md).

## Security Model Summary

- **Pre-Read Blocking**: Password managers (1Password, Apple Passwords, Keychain Access, Bitwarden, KeePass, KeePassXC, Dashlane, LastPass, NordPass, Proton Pass), `com.apple.safari*`, private/incognito browser windows (28 multi-locale indicators plus native incognito chrome detection and fail-closed nil-title blocking), macOS and Windows System UI overlays, locked screens, active Secure Input, and password/protected UI fields are blocked before text extraction or opt-in Visual OCR.
- **Encrypted at Rest**: Observations are encrypted frame-by-frame using AES-256-GCM in 4 MiB append-only segments (`seg-*.cah`, supporting full v1 frames plus v2 `text-patch-v1` and v3 `surface-node-patch-v1` delta frames), keyed by a 32-byte master key in macOS Keychain (via native `computer-history-key-store` using `LAContext` non-interactive auth and `memset_s` buffer zeroization for `get`/`create`/`delete`) or Windows DPAPI (`computer-history-key-store.exe`), and guarded by an OS file lock (`flock` on POSIX, `LockFileEx` via `uv_get_osfhandle` on Windows).
- **Two-Tier Credentials & Zero-Content Audit**: Full control requires the local `admin.token` (protected by `Host`/`Origin` validation against DNS rebinding and cross-site requests). Agent tokens store only SHA-256 digests on disk, carry explicit expiration/revocation, never receive lifecycle start, policy edit, or Forget permissions, and are attributed in `AuditStore` without logging captured desktop text.
- **Signed & Notarized macOS Updates**: Release builds verify both Apple Developer ID + Notarization (`TeamIdentifier`) and Sparkle 2 Ed25519 signatures (`SUPublicEDKey`) across isolated `stable` and `canary` appcast feeds. See [docs/privacy-and-security.md](docs/privacy-and-security.md).

## Uninstall

### macOS / Linux (and Git Bash on Windows)

Run the bundled [uninstall.sh](uninstall.sh) script from the repository root to stop running processes, revoke all keys, delete both current (`computer-history-mcp`) and legacy (`computer-access-mcp`) encrypted stores, and uninstall global CLI links plus local build artifacts:

```bash
# Preview every action without modifying anything
./uninstall.sh --dry-run

# Interactive uninstall (prompts before deletion)
./uninstall.sh

# Non-interactive uninstall (also supports repeatable --data-dir <path> and --keep-build)
./uninstall.sh --yes
```

What `uninstall.sh` removes:
1. **Processes**: Stops running `computer-history-mcp` / `computer-access-mcp` daemons, `stdio` proxies, collectors, and key-store helpers.
2. **All Keys & Credentials**:
   - Deletes all macOS Login Keychain master key entries under `com.computer-history.mcp` and legacy `com.computer-access.mcp` (all accounts, including `master-key` and `history.<deviceId>`).
   - Revokes `admin.token`, `auth-leases.json` (invalidating all issued `chmcp_*` and legacy `camcp_*` MCP client tokens), `restart-resume.json`, and Windows `master.key.dpapi` inside each data directory.
3. **Current & Legacy Data Stores**: Deletes `~/Library/Application Support/computer-history-mcp` and `~/Library/Application Support/computer-access-mcp` on macOS (or `$XDG_DATA_HOME` / `~/.local/share` on Linux, `%LOCALAPPDATA%` under Git Bash, plus `$COMPUTER_HISTORY_DATA_DIR`, `$COMPUTER_ACCESS_DATA_DIR`, and any `--data-dir` path), along with macOS runtime lock directories in `/private/tmp/computer-history-<uid>` and legacy `/private/tmp/dsh-computer-{history,access}-<uid>`.
4. **Installed CLI & Build Outputs**: Uninstalls global `pnpm` / `npm` links for `computer-history-mcp` / `computer-access-mcp` if present, and removes local `dist/`, `native-bin/`, and native build directories (unless `--keep-build` is passed).

### Windows (PowerShell)

Run the bundled [uninstall.ps1](uninstall.ps1) script from the repository root to stop running processes (and any matching scheduled tasks), zeroize and revoke DPAPI master keys, admin tokens, and MCP client leases, delete both current (`%LOCALAPPDATA%\computer-history-mcp`) and legacy (`%LOCALAPPDATA%\computer-access-mcp`) encrypted stores plus temporary fixture locks, and uninstall global CLI links and local build outputs:

```powershell
# Preview every action without modifying anything
.\uninstall.ps1 -DryRun

# Interactive uninstall (prompts before deletion)
.\uninstall.ps1

# Non-interactive uninstall (also supports -DataDir <path[]> and -KeepBuild)
.\uninstall.ps1 -Yes
```

If PowerShell script execution is restricted in your shell, run `powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -DryRun` (or `-Yes`).

### Manual Cleanup (All Platforms)

- Remove `"computer-history"` / `"computer-access"` entries from your MCP client configuration (Antigravity, Claude Code, Cursor).
- On macOS, run `computer-history-mcp service uninstall` if the LaunchAgent was installed, remove `~/Applications/ComputerHistoryHost.app`, and optionally revoke **Accessibility**, **Input Monitoring**, and **Screen Recording** permissions in **System Settings -> Privacy & Security**.
- Delete the cloned repository directory if you no longer need the source checkout.

## Documentation

See [docs/README.md](docs/README.md) for the full design documentation index.
