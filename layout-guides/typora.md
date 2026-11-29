---
id: typora
name: Typora
bundleIds:
  - abnerworks.Typora
  - typora.exe
platform: all
summary: Single-document WebKit/Chromium Markdown editor with optional left file-tree/outline sidebar, 512-unit paragraph budget, and pruned menu/toolbar chrome.
---

## Document and Sidebar Regions

Typora renders Markdown documents inside an embedded web view (`AXWebArea` inside `AXScrollArea`) with an optional toggleable left sidebar:

1. **Window Title**:
   - Typically reflects the active `.md` filename (and unsaved indicator) even when the document body is long or scrolled.
2. **Optional Left Sidebar (`x < 300`, when expanded)**:
   - Hosts either the **Outline** (document heading tree) or **Files** (workspace directory list).
   - Distinguish sidebar heading/file items from main document prose by comparing `bounds.x` against the main `AXWebArea` / focused editor pane.
3. **Main Markdown Editor (`AXWebArea`)**:
   - Headings expose as `AXHeading`, editable document paragraphs or active blocks as `AXTextArea` / `AXStaticText`, and links/code blocks within the visible scroll viewport.
   - The built-in `typora` adapter uses `maxNodeTextUnits: 512` (twice the standard 256-unit limit) so Markdown paragraphs, lists, and fenced code snippets retain fuller context per node.

## Activation and Layout Pitfalls

- **Enhanced UI activation**: Typora requires `.enhancedUI` (`AXEnhancedUserInterface`) on macOS when `axCompatibility` is enabled so WebKit exposes the inner `AXWebArea` heading and paragraph hierarchy cleanly; without it, trees may appear shallower.
- **Focused WebKit elements and ownership fallback**: Focused nodes inside Typora's WebKit view can omit direct `AXWindow` attributes; the adapter enables `.allowUnfocusedWindow` and parent-chain window ownership verification so active edits stay anchored to the document window.
- **Pruned chrome**: Native/HTML menus (`AXMenuBar`, `AXMenu`, `AXMenuItem`), `AXToolbar`, and `AXScrollBar` nodes are pruned automatically so output slots stay focused on Markdown headings and prose.
- **Local filenames containing `"Private"`**: Unlike web browsers, Typora sets `blockPrivateWindows: false`, so local Markdown files whose filenames include words like `"(Private)"` are captured normally under user policy while password/protected fields remain strictly blocked.
