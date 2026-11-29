---
id: terminal-family
name: Terminals & CLI
bundleIds:
  - com.apple.Terminal
  - com.googlecode.iterm2
  - com.mitchellh.ghostty
  - dev.warp.Warp-Stable
  - net.kovidgoyal.kitty
  - com.github.wez.wezterm
  - com.raphaelamorim.rio
  - dev.commandline.waveterm
  - windowsterminal.exe
  - microsoft.windowsterminal
  - wt.exe
  - wezterm-gui.exe
  - alacritty.exe
  - warp.exe
  - waveterm.exe
  - rio.exe
  - conhost.exe
  - mintty.exe
platform: all
summary: Single-surface terminal buffer layout (1024-unit per-node limit), split-pane anchoring via focused AXTextArea, GPU-rendered terminal caveats, and prompt/output separation.
---

## Terminal Window Structure

Desktop terminals expose a much flatter Accessibility / UIA tree than web or Electron apps:

1. **Title Bar and Tab Strip (`y < 55`)**:
   - Window titles and tabs typically display the active shell, working directory, SSH host, or running foreground command (for example `"zsh — /repo"` or `"ssh prod"`).
2. **Primary Terminal Buffer (`AXTextArea` inside `AXScrollArea`)**:
   - Native macOS Terminal, iTerm2, and Windows Terminal expose the active pane's visible scrollback slice as a single `AXTextArea` (or terminal `AXStaticText` / `AXScrollArea`) with `maxNodeTextUnits: 1024` (higher than standard 256-unit document nodes so command lines and stack traces stay intact).
   - In split-pane layouts (tmux-free native splits in iTerm2, Ghostty, WezTerm, Warp, or Windows Terminal), use `focused: true` / `snapshotFocusedNodeId` and `bounds` (`x`, `y`, `width`, `height`) to tell which split pane received user input vs. passive sibling panes.
3. **Block-Oriented Terminals (Warp, Wave)**:
   - Modern block-based terminals may expose command inputs and command outputs as separate `AXTextArea` / `AXStaticText` blocks arranged vertically inside a scrollable container rather than one monolithic buffer.

## GPU-Rendered Terminal Caveats and Scrollback Boundaries

- **Visible buffer truncation**: Terminal scrollback buffers can hold tens of thousands of lines, but snapshots capture only a bounded prefix or visible slice (capped by `maxTextCodeUnits` and `maxNodeTextUnits`). Check `coverage.truncated` and `rangeBasis` (`"visible"` vs `"prefix"`) before assuming the bottom-most prompt or full error output is present.
- **GPU-accelerated / minimal-AX terminals**: Emulators such as Kitty, Ghostty, Alacritty, Rio, or WezTerm may expose limited or empty AX/UIA text trees depending on OS version and accessibility settings; when `AXTextArea` is sparse, rely on window title, tab labels, and `history_search(kind: "input")` (when enabled) rather than assuming the terminal was blank.
- **Multiplexers (`tmux` / `screen`)**: Panes inside `tmux` render as plain text rows inside a single outer `AXTextArea`; split borders (`│`, `─`) appear inline in text rather than as separate AX bounding boxes.
- **No automatic secret redaction in terminal output**: Capture pauses automatically only when macOS Secure Event Input is active (for example when Secure Keyboard Entry is enabled in Terminal/iTerm2 or during system secure prompts); ordinary TTY `sudo`/`ssh` password prompts without Secure Input on macOS—and all Windows terminals—do not automatically trigger Secure Input, and normal command output is captured verbatim under policy.
