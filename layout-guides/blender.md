---
id: blender
name: Blender
bundleIds:
  - org.blenderfoundation.blender
  - blender.exe
platform: all
summary: Dual-mode Layer 0 AX window chrome vs. opt-in Layer 1 Apple Vision OCR (ocr-r*-c* spatial IDs, coalesced label+value sliders, ROI/Tier-2 budget priority), non-overlapping tiled editor areas (3D Viewport, Shader/Geometry Nodes, Outliner, Properties, Timeline), and trajectory correlation without focused AX controls.
---

## Three Capture Modes (`evidenceSource` Disambiguation)

Blender renders its entire workspace through GHOST (OpenGL / Metal / Vulkan) without native Accessibility or UI Automation child controls inside editors. Always check `evidenceSource` on `history_layout` first before interpreting node counts:

1. **Layer 0 Chrome-Only Window (`evidenceSource: "ax.tree"` or `"uia.tree"`, 4–5 nodes)**:
   - Emitted when `org.blenderfoundation.blender` is not yet authorized in `activeScope.visualFallbackApplicationIds`, when macOS Screen Recording is not granted, or on Windows (`blender.exe`) where Layer 1 Visual OCR is not yet implemented.
   - Contains only the outer OS window frame: root `AXWindow` (`role: "container"`, `bounds: [0, 0, W, H]`), three macOS traffic-light `AXButton` controls (`y` around `8 pt`), and one duplicate titlebar `AXStaticText` (`y` around `8 pt`).
   - The root `AXWindow` text composes window title plus `AXDocument` file URI:
     - Example: `"* scene.blend — Blender 5.3.1 (file:///Users/.../scene.blend)"`.
     - A leading `"* "` indicates unsaved edits in the open `.blend` file; the parenthesized `file://` URL gives the authoritative project path on disk.
   - **Do not treat a 5-node `ax.tree` snapshot as an empty Blender window.** Check `history_status` -> `activeScope.visualFallbackApplicationIds` and `permissions.screenRecording`; if visual context is needed on macOS, the user can authorize `org.blenderfoundation.blender` under **Visual OCR Fallback (Layer 1)** in the Web Control Panel (`Capture Scope & Adapters`, with `captureScope: "window"` and `fieldSecurity: "denylist"`).
2. **Layer 0 Native OS Dialogs (`evidenceSource: "ax.tree"` / `"uia.tree"`, e.g. `Cmd+O` / `Cmd+S` File Dialogs)**:
   - Native macOS `NSSavePanel` / `NSOpenPanel` and Win32 file sheets expose real `AXTextField`, `AXOutline`, and `AXButton` controls with `snapshotFocusedNodeId !== null`.
   - `OpaqueSurfaceClassifier` automatically keeps native OS sheets on pure Accessibility without invoking OCR.
3. **Layer 1 Visual OCR Surface (`evidenceSource: "vision.ocr"`, macOS opt-in)**:
   - Preserves the root `AXWindow` node (with title + `AXDocument` path) as node `0`, followed by up to `maxTreeNodes - 1` offline Apple Vision OCR text rows (`role: "text"`, `roleSource: "category"`, `focused: null`).
   - Coordinates are in `window-top-left-point` space, quantized to `4 pt` (`x`, `y`, `width`) and `2 pt` (`height`) to suppress 1–2 px subpixel OCR jitter across frames.
   - Child node IDs are deterministic spatial buckets: `ocr-r<row>-c<col>` (with `-2`, `-3` suffixes on collision), where `row = round(y / 12)` and `col = round(x / 16)`. The same slider or label retains a stable ID across consecutive frames unless the user pans, scrolls, or resizes areas.

## Coalesced Parameter Readouts and `maxTreeNodes` Budget Priority

- **Same-row Label + Value coalescing**: `VisualSurfaceCache` merges horizontally adjacent tokens on the same baseline into single searchable readouts (up to `36 pt` general gap, and up to `104 pt` when a lettered label precedes a compact numeric/unit readout `<= 140 pt` wide). Expect merged parameter strings such as `"IOR 1.450"`, `"Roughness 0.250"`, `"Samples 128"`, `"X 2.04 m"`, or `"End 250"`.
- **Node budget (`maxTreeNodes`, default `48`, up to `96`)**: Dense Blender workspaces (Shader Editor + 3D Viewport + Outliner + Properties + Timeline) frequently contain `120–180+` visible text spans, so snapshots commonly report `sourceCoverage.truncated: true` with `missingReasons: ["node-budget"]`.
- **Priority ranking under `"node-budget"`**:
  1. **Freshly dirtied ROI items first** (`updatedGeneration == current`): whenever the user drags a slider, edits a node value, or toggles a panel, the changed region is guaranteed to enter the top `maxTreeNodes` budget alongside neighboring parameters in that ROI.
  2. **Tier-2 alphanumeric readouts next**: strings containing both letters and digits (e.g., `"Roughness 0.250"`, `"Frame 48"`, `"Focal Length 50 mm"`).
  3. **Tier-1 labels last**: multi-character headers and standalone numbers, emitted in top-to-bottom, left-to-right reading order.
- **Do not infer that an omitted panel was closed**: under `missingReasons: ["node-budget"]`, static headers or toolbar labels are intentionally displaced to preserve live numeric parameter readouts and recently modified ROI rows. If dense multi-editor context is required, recommend raising `maxTreeNodes` (e.g. `80–96`) in the Control Panel.

## Non-Overlapping Tiled Workspace Geometry

Blender never overlaps its core editors as floating windows; it subdivides the window into strict **non-overlapping rectangular Areas** framed by two global bars. Users split, merge, and swap areas freely, so always anchor each rectangular tile by its top-left Editor Type / Mode header rather than relying solely on fixed coordinates. Typical default proportions for `W = windowSize.width`, `H = windowSize.height`:

1. **Global Top Bar (`y < 52 pt` below native macOS titlebar, or `y < 32 pt` on Windows)**:
   - Left: application menus (`File`, `Edit`, `Render`, `Window`, `Help`) and **Workspace Tabs** (`Layout`, `Modeling`, `Sculpting`, `UV Editing`, `Texture Paint`, `Shading`, `Animation`, `Rendering`, `Compositing`, `Geometry Nodes`, `Scripting`).
   - Right: active `Scene` and `View Layer` selectors.
2. **Global Bottom Status Bar (`y > H - 28 pt`)**:
   - Left: live modal operator / mouse button hints during grabs, rotations, or extrusions.
   - Right: scene statistics (vertices/faces/objects), memory usage, and Blender version (e.g. `"5.3.1"`).
3. **Center-Left Primary Area (`x < 0.75 * W`, `52 <= y <= 0.75..0.82 * H`)**:
   - In `Layout` / `Modeling` / `Sculpting`: **3D Viewport**, anchored by top-left mode text (`"Object Mode"`, `"Edit Mode"`, `"Sculpt Mode"`, `"Pose Mode"`), view overlay (`"User Perspective"`, `"Camera Perspective"`), optional `T`-toggle Left Tool Shelf, and optional `N`-toggle Right Sidebar (`Item` / `Tool` / `View` tabs with `Location`, `Rotation`, `Scale`, and `Dimensions` numeric rows).
   - In `Shading` / `Geometry Nodes`: split vertically or horizontally between **3D Viewport** and **Shader Editor** / **Geometry Nodes** (recognizable by node titles like `"Principled BSDF"`, `"Material Output"`, `"Group Input"`, and stacked socket slider rows).
4. **Top-Right Outliner (`x >= 0.75 * W`, `52 <= y < 0.35..0.45 * H`)**:
   - Hierarchical scene tree (`Scene Collection`, `Collection`, `Camera`, `Light`, mesh/armature object names).
5. **Bottom-Right Properties Editor (`x >= 0.75 * W`, `0.35..0.45 * H <= y <= H - 28`)**:
   - Vertical context tab strip on its left edge + stacked collapsible panels (`Render Engine`, `Sampling`, `Output`, `Transform`, `Modifiers`, `Surface`, `World`, `Physics`).
   - To inspect only the Outliner + Properties column, pass `bounds: { x: Math.floor(W * 0.72), y: 40, width: Math.ceil(W * 0.28), height: H - 64 }` to `history_layout`.
6. **Bottom Timeline / Dope Sheet (`x < 0.75 * W`, `0.75..0.82 * H < y <= H - 28`)**:
   - Playback controls, current frame indicator, and `Start` / `End` frame bounds.

## Reconstructing User Trajectory Without Focused AX Controls

Because Blender draws text carets and active sliders inside GPU buffers, `snapshotFocusedNodeId` is `null` on `vision.ocr` snapshots. Separate **actively edited parameters** from **reference parameters** using three cross-channel signals:

1. **Consecutive `vision.ocr` diffing**: compare `ocr-r*-c*` rows across adjacent timestamps. A node whose numeric readout changed (e.g. `"Roughness 0.500"` -> `"Roughness 0.180"`) marks the edited parameter; unchanged readouts in the same panel or node card represent the reference values visible while adjusting it.
2. **Input channel correlation**: query `history_search(applicationId: "org.blenderfoundation.blender", kind: "input")` for direct numeric entries or modal shortcuts typed into fields (`"0.18"`, `"45"`, `"128"`), and `kind: "activity"` where elevated `dragSamples` indicate slider scrubbing, node dragging, or 3D viewport orbiting.
3. **Top menu commands (`kind: "menu"`)**: macOS menu bar selections (`File > Save`, `File > Export > glTF 2.0`, `Render > Render Image`) are captured directly via `ax.menu` even when Visual OCR is disabled.

## Explicit Boundaries (Do Not Assume)

- **Viewport & node-noodle OCR noise**: 3D grid axes (`X`, `Y`, `Z`), viewport gizmos, icons, and Bezier node wires occasionally emit isolated 1–2 character OCR tokens. Prioritize coalesced `"<Label> <Value>"` pairs and multi-word panel labels over stray 1-character tokens.
- **Collapsed panels, tiny zoomed-out nodes, and offscreen graphs**: Layer 1 OCR only observes currently expanded, legible on-screen text (`minimumTextHeight: 0.008` of capture height; default `en-US` unless CJK languages are enabled in Scope). Never conclude that a modifier, shader node, constraint, or keyframe does not exist merely because its panel is collapsed or panned offscreen.
- **Windows (`blender.exe`) note**: Windows UIA snapshots currently fall under Mode 1 (Layer 0 window chrome) until a dedicated Windows visual OCR provider lands; use window title / `.blend` filename, `input.text`, `input.activity`, and `menu.action` on Windows today.
