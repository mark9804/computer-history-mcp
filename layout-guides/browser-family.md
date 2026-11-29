---
id: browser-family
name: Web Browsers (Chromium & Firefox)
bundleIds:
  - com.google.Chrome
  - com.google.Chrome.canary
  - org.chromium.Chromium
  - com.brave.Browser
  - com.microsoft.edgemac
  - company.thebrowser.Browser
  - company.thebrowser.dia
  - com.vivaldi.Vivaldi
  - com.operasoftware.Opera
  - org.mozilla.firefox
  - org.mozilla.nightly
  - app.zen-browser.zen
  - app.floorp.Floorp
  - ai.perplexity.comet
  - com.openai.atlas
  - net.imput.helium
  - chrome.exe
  - chromium.exe
  - msedge.exe
  - brave.exe
  - vivaldi.exe
  - opera.exe
  - firefox.exe
  - zen.exe
  - floorp.exe
  - arc.exe
  - dia.exe
  - comet.exe
platform: all
summary: Browser chrome vs. active AXWebArea page viewport, title-plus-URL attribution, virtualized DOM caveats, and strict private/incognito window exclusion.
---

## Browser Chrome vs. Page Viewport

Chromium- and Gecko-based desktop browsers share a top-chrome plus document-viewport layout across macOS and Windows. Use `AXWebArea` bounds and `focused: true` / `snapshotFocusedNodeId` to separate browser chrome from web page content:

1. **Top Browser Chrome (`y < 120` typically)**:
   - Contains tab strips (`AXTabGroup`, `AXTabButton`, `AXRadioButton`), navigation buttons, and the address / omnibox `AXTextField`.
   - When the user focuses the address bar (`focused: true` on an `AXTextField` near the top edge), captured text reflects the URL or search query being edited rather than page body input.
   - Sidebar-first browsers (Arc, Dia, Zen, Floorp, Vivaldi with vertical tabs) place the tab strip in a left or right vertical rail (`x < 280` or near the right edge) instead of the top strip.
2. **Active Page Document (`AXWebArea` / `AXDocument`)**:
   - The primary `AXWebArea` node usually carries `"<Page Title> (<URL>)"` in its `text` field, identifying the active tab's document title and URL even when scrolled deep into the page.
   - `AXHeading` and `AXLink` nodes carry heading labels and link text (often paired with target URLs); `AXStaticText` nodes carry visible paragraphs and labels; `AXTextArea` / `AXTextField` nodes inside `AXWebArea` represent web forms, editors, or chat composers.
   - Embedded iframes or DevTools panels appear as nested or adjacent `AXWebArea` regions with their own bounds and URLs.

## Virtualized Pages, Truncation, and Collapsed Wrappers

- **Partial viewport only**: Long web pages, feeds, and virtualized lists (GitHub diffs, Google Docs, web chat apps, spreadsheets) expose only visible or nearby DOM nodes under the collector's `maxOutputNodes` and `maxNodeTextUnits` (256 UTF-16 units) limits. Never treat a browser layout snapshot as the full HTML page.
- **Empty wrapper containers collapsed**: The built-in `browser-family` adapter enables `collapseEmptyContainers: true`, omitting deeply nested empty `AXGroup` / `AXScrollArea` wrappers and re-parenting retained headings, links, and text nodes to the nearest retained semantic ancestor (`AXWebArea`, `AXWindow`, or list/table container).
- **Clipped off-screen rows**: Scrolled-out virtualized rows pinned at a shared top `y` with `height <= 1` are off-screen DOM history, not visible screen content.

## Privacy Boundaries

- **Private / Incognito windows are never captured**: Private, Incognito, InPrivate, and Tor windows are blocked fail-closed before reading page content (producing zero `text.snapshot` / `surface.snapshot` content).
- **Opt-in browser policy**: Browser capture requires `applicationScope: "denylist"` with `allowBrowserContent: true` in policy (`allowlist` mode keeps browser capture disabled even if browser IDs are listed); absence of browser records does not imply the user had no browser open.
- **Safari on macOS**: `com.apple.Safari` is mandatorily excluded at the kernel policy layer on macOS and never appears in captured history.
