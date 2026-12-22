---
id: qq
name: Tencent QQ
bundleIds:
  - com.tencent.qq
  - qq.exe
platform: all
summary: Two-column chat bubbles (left=other, right-aligned=self), top header band for session title, nested quoted-reply indentation, inline text spans, and composer width ratio for group sidebar detection.
---

## Preferred Reconstruction Tool

- **Use `history_chat_stream(applicationId, fromTimeMs, toTimeMs, sessionTitle)` first** for reconstructing QQ conversations. It parses two-column speaker alignment, sender headers, nested quoted replies, same-line inline spans, and profile self-nickname hints while filtering clipped off-screen stubs and surviving budget-starved frames.

## Active Session Title & Self Profile Anchor

- Located in the top header band of the right chat pane (`y` roughly 50–65 pt below window top, immediately to the right of the left conversation list).
- **Group chats** emit an `AXButton` and child `AXStaticText` containing the group name (deduplicate identical parent/child text), followed by a sibling `AXStaticText` member count such as `"(3)"` or `"(86)"`.
- **1-on-1 DMs** emit an `AXButton` with the contact remark/nickname and an adjacent status button (e.g. `"在线状态 ..."`).
- **Local user's own QQ nickname**: the top-left profile bar (`y < 36 pt`, left of the chat pane) exposes an `AXButton` labeled `"<昵称>的头像"` and adjacent `AXStaticText` `"<昵称>"`.

## 1-on-1 vs. Group Chat Structure

- Compare the focused composer `AXTextArea` width (`bounds[2]`) against `windowSize.width`:
  - Roughly **50–56%** of `windowSize.width` indicates the right group-member sidebar is open (group chat).
  - Roughly **68–75%** of `windowSize.width` indicates no right sidebar (1-on-1 DM or collapsed group sidebar).
- Empty QQ NT composers typically report `text: "\n"` rather than `""`.

## Speaker Inference (Two-Column Alignment Supported)

- QQ renders messages in two horizontal columns inside the chat pane (`paneLeft = composer.x`, `paneRight = composer.x + composer.width`):
  - **Other speaker**: left-aligned near `paneLeft + 60..75 pt` (avatar sits to the left). In group chats, the sender nickname / role badge (e.g. `"群主"`, `"管理员"`) sits in a shallow (`height <= 22 pt`) header group above the bubble body.
  - **Self (local user)**: right-aligned so the bubble's right edge (`x + width`) consistently lines up near `paneRight - 60..75 pt`, with own nickname/badge right-aligned above the bubble in group chats.
  - **Quoted replies**: rendered inside a nested child `AXGroup` above the reply body, with `[quotedAuthor, quotedBody]` `AXStaticText` leaves (`height <= 15 pt`) indented `8–16 pt` right of the bubble's main text `x`.
  - **Inline text spans**: Electron/Chromium occasionally splits a single line around punctuation or emoji into multiple sibling `AXStaticText` leaves sharing the same `y` (`|dy| <= 3 pt`); join same-line spans without inserting artificial line breaks.
  - Centered short strings near `(paneLeft + paneRight) / 2` (e.g. `"00:27"`, `"昨天 23:41"`) are conversation timestamps, not messages.

## Special Windows and Pitfalls

- **Windows QQ NT (`qq.exe`)**: Windows QQ NT uses the same Electron/Chromium multi-pane structure and two-column bubble alignment as macOS `com.tencent.qq`; the Windows Collector maps UIA controls to canonical `AX*` roles and normalizes coordinates to `window-top-left-point`, so relative edge ratios apply identically (ignore top-right Windows minimize/maximize/close chrome).
- **Merged-forward history popups** open in a separate `AXWebArea` (distinct `webcontentsid`, `focused: true` on `AXWebArea` with no `AXTextArea` composer); entries appear vertically with author headings and `"<昵称>: ..."` previews.
- **Multi-select forward dialogs** show a focused search input with controls like `"发送给:"`, `"取消"`, `"确定"`, `"[合并转发] 群聊的聊天记录"`, and `"留言"`.
- **Off-screen virtualized stubs and orphan headers**: nodes with `height <= 4 pt` stacked at the top edge of the message viewport (`y` around 90–95 pt) are off-screen scrolled-out history and should be ignored. Drop top-clipped sender-header labels whose bubble body was omitted by node budget.
- **Right-sidebar budget starvation**: when focus leaves the chat pane (e.g., onto left navigation buttons) in large group chats without sidebar pruning, the right member list can exhaust `maxTreeNodes` and yield a valid chat frame with zero message rows; treat empty-row truncated frames as non-destructive to tape continuity.
