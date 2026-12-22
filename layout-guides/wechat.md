---
id: wechat
name: WeChat
bundleIds:
  - com.tencent.xinWeChat
  - wechat.exe
  - weixin.exe
platform: all
summary: Full-width Qt message rows (x/width carry no speaker signal; use history_chat_stream or correlate composer text/input, +22pt group row height, quotes, and system notices) with pruned session list on macOS and Windows.
---

## Preferred Reconstruction Tool

- **Use `history_chat_stream(applicationId, fromTimeMs, toTimeMs, sessionTitle)` first** for reconstructing WeChat conversations. It stitches overlapping viewports, filters non-chat popups, tracks IME/attachment composer commits, detects group chats from row geometry, and reports unsent drafts and coverage gaps in a single read-only call (typically 50–130x smaller than paginating raw `history_search` frames).

## Active Session Title

- Located as the top `AXStaticText` in the right chat pane (`parentId` equals the root `AXWindow`, outside `AXList`, `y` roughly 15–25 pt, horizontally right of the left sidebar). It contains the active contact remark or group name.
- Because the built-in `WeChatAdapter` prunes the left session list, captured nodes belong exclusively to the active chat header, `AXList` message rows (`parentId === AXList.id`), and bottom `AXTextArea` composer.
- **Bucket sessions by header text, never by `windowId` or bare `y < 50`**: macOS WeChat `windowId` rotates on focus/redraw, and partially scrolled top message rows inside `AXList` can report `y = 12` or negative `y` (smaller than the header's `y = 17`). Non-chat popups such as `"图片和视频"` omit `AXList` altogether.
- On Windows (`weixin.exe` / `wechat.exe`), the Rust `WeChatAdapter` matches Qt 4.x dotted `AutomationId` paths (such as `...current_chat_name_label`, `...chat_message_list`, and `...chat_input_field`), reads `chat_message_list` tail-first for the newest messages, and filters `virtual_cell` / zero-size placeholder rows.

## How to Infer Speaker Identity & Group vs. 1-on-1 Chats

- **Why `bounds.x` and `bounds.width` cannot separate speakers**: macOS and Windows WeChat Qt 4.x (`com.tencent.xinWeChat`, `weixin.exe`, `wechat.exe`) wrap every message bubble inside a full-width list row cell (`bounds.x` anchored at the chat pane's left edge, `bounds.width` spanning ~68–72% of `windowSize.width`). Even though bubbles visually render left or right inside that cell, the AX/UIA tree only exposes the outer row rectangle, so incoming and outgoing messages have identical `x` and `width`.
- **Group chat detection via `+22pt` row height**: WeChat Qt often omits the `(N)` member count from `current_chat_name_label`, but renders a sender nickname header above other members' bubbles in group chats. Consequently, short single-line text messages (`<= 24` visual columns, no newline) measure roughly **`79 pt`** (`73–86 pt`) for other group members versus **`57 pt`** (`48–66 pt`) for self bubbles and for both speakers in 1-on-1 DMs.
- **How to infer speakers instead** (in priority order):
  1. **Correlate composer captures (`text.snapshot` / `surface` composer / `input.text`)**: track composer transitions from non-empty to empty (`""`) within the same session.
     - **IME `Space + Return` race**: fast Chinese IME confirmation + send (~120–170 ms) can clear the composer before `text.snapshot` debounce captures the final characters; combine the latest composer prefix with trailing `input.text` keystrokes rather than requiring exact equality.
     - **IME English-word `return` false positive**: pressing `Return` to commit an English token inside a Chinese IME composition emits `input.text(eventKind: "return")` without clearing the composer. Require composer clearing, not `return` alone, to confirm a send.
     - **Attachments (`U+FFFC`) and mixed sends**: pasted images appear as `U+FFFC` in `AXTextArea` and render as `"图片"` in `AXList`. A single mixed `"\uFFFC<text>"` send splits into two consecutive `AXList` rows (`"图片"` followed by `<text>`).
  2. **Read quoted-reply attribution**: quoted replies embed the original author directly inside the row text as `"<回复内容>\n引用 <昵称> 的消息 : <被引用内容>"`, which anchors who wrote the quoted message and reveals the local user's own nickname when they are quoted.
  3. **Use first-person system notices**: rows like `"你撤回了一条消息"` or `"你拍了拍..."` explicitly mark actions by the local user (`"你"`).
  4. **Historical messages without composer/quote evidence**: if a user merely opened an existing chat or scrolled up into older history without typing, mark pre-existing turns as uncertain rather than guessing from coordinates.

## Layout Pitfalls

- Standalone short rows such as `"00:13"` or `"15:56"` are time dividers, carrying the same full-width row `bounds` as message rows. WeChat occasionally expands a divider transiently on a single frame (e.g., `"15:56"` -> `"5月10日 星期六 15:56"` -> `"15:56"`); normalize dividers to trailing `HH:MM` when stitching viewports.
- The topmost message row may report a negative `y` with normal positive `height` when partially scrolled above the top clip boundary; treat it as a real partially visible message rather than a 1px virtualized placeholder.
