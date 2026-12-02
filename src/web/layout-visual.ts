import type { HistoryLayoutNode, HistoryLayoutPage } from '../shared/api-types.ts';

export type LayoutViewMode = 'list' | 'visual';
export type VisualRoleCategory = 'input' | 'action' | 'text' | 'container' | 'other';
export type RoleFilterValue = 'all' | VisualRoleCategory;

export const ZOOM_STEPS = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2] as const;

export interface LayoutCanvasRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface PercentRect {
  leftPct: number;
  topPct: number;
  widthPct: number;
  heightPct: number;
}

export interface VisualLayoutNodeEntry {
  key: string;
  node: HistoryLayoutNode;
  index: number;
  category: VisualRoleCategory;
  focused: boolean;
  positioned: boolean;
}

export interface VisualLayoutBox {
  key: string;
  node: HistoryLayoutNode;
  index: number;
  category: VisualRoleCategory;
  focused: boolean;
  /** Exact source bounds in window coordinates (never clipped). */
  rect: LayoutCanvasRect;
  /** Visible portion intersected with the projected viewport (used for CSS placement and keyboard hit center). */
  displayRect: LayoutCanvasRect;
  area: number;
  leftPct: number;
  topPct: number;
  widthPct: number;
  heightPct: number;
  isOutsideWindow: boolean;
}

export interface UnpositionedLayoutNode {
  key: string;
  node: HistoryLayoutNode;
  index: number;
  category: VisualRoleCategory;
  focused: boolean;
  reason: 'missing-bounds' | 'offscreen';
}

export interface VisualLayoutProjection {
  viewport: LayoutCanvasRect;
  windowFrame: LayoutCanvasRect | null;
  windowFramePct: PercentRect | null;
  boxes: VisualLayoutBox[];
  unpositionedNodes: UnpositionedLayoutNode[];
  /** All loaded nodes in original snapshot order with precomputed role category and focus state. */
  orderedNodes: VisualLayoutNodeEntry[];
  roleCounts: Record<VisualRoleCategory, number>;
  uniqueNodeCount: number;
  missingBoundsCount: number;
  hasEmptyContainers: boolean;
  defaultSelectedKey: string | null;
}

export interface LayoutFilterOptions {
  query: string;
  roleCategory: RoleFilterValue;
  hideEmptyContainers: boolean;
}

export function layoutNodeKey(node: Pick<HistoryLayoutNode, 'id' | 'textOffset'>): string {
  return `${node.id}:${node.textOffset}`;
}

export function isValidBounds(
  bounds: HistoryLayoutNode['bounds'],
): bounds is [number, number, number, number] {
  if (!Array.isArray(bounds) || bounds.length !== 4) return false;
  const [x, y, width, height] = bounds;
  return (
    Number.isFinite(x) &&
    Number.isFinite(y) &&
    Number.isFinite(width) &&
    Number.isFinite(height) &&
    width > 0 &&
    height > 0
  );
}

const INPUT_ROLE_RE =
  /(textfield|textarea|combobox|searchfield|spinbutton|slider|incrementor|editable|editor|terminal|datefield|timefield|colorwell|^edit$|^input$)/;
const LEAF_TEXT_ITEM_RE = /(listitem|treeitem|dataitem)/;
const CONTAINER_EXPLICIT_RE =
  /(tabgroup|^menubar$|radiogroup|scrollarea|splitgroup|layoutarea|webarea|toolbar|outline|table|splitter|drawer|sheet|dialog|window|panel|pane|group|container|browser|^list$|^tree$|^row$|^column$)/;
const ACTION_ROLE_RE =
  /(button|checkbox|radio|popup|menuitem|menubaritem|tabitem|switch|toggle|disclosure|segmented|hyperlink|link|^tab$|^menu$)/;
const TEXT_ROLE_RE = /(statictext|heading|label|cell|valueindicator|document|^text$)/;

export function classifyVisualRole(role: string): VisualRoleCategory {
  const normalized = role
    .trim()
    .toLowerCase()
    .replace(/^ax/, '')
    .replace(/controltype$/, '')
    .replace(/[\s_-]+/g, '');
  if (!normalized) return 'other';
  if (INPUT_ROLE_RE.test(normalized)) return 'input';
  if (LEAF_TEXT_ITEM_RE.test(normalized)) return 'text';
  if (CONTAINER_EXPLICIT_RE.test(normalized)) return 'container';
  if (ACTION_ROLE_RE.test(normalized)) return 'action';
  if (TEXT_ROLE_RE.test(normalized)) return 'text';
  return 'other';
}

export function formatRoleShort(role: string): string {
  const trimmed = role.trim();
  if (!trimmed) return 'Node';
  const stripped = trimmed.replace(/^AX(?=[A-Z])/, '').replace(/ControlType$/, '');
  return stripped || trimmed;
}

export function previewText(text: string | null, maxLen = 160): string {
  if (!text) return '';
  const collapsed = text.replace(/\s+/g, ' ').trim();
  if (collapsed.length <= maxLen) return collapsed;
  return `${collapsed.slice(0, Math.max(1, maxLen - 1)).trimEnd()}...`;
}

export function nextZoomStep(currentZoom: 'fit' | number, direction: -1 | 1, fitScale: number): number {
  const epsilon = 0.01;
  const effective = currentZoom === 'fit' ? (Number.isFinite(fitScale) && fitScale > 0 ? fitScale : 1) : currentZoom;
  if (direction > 0) {
    const higher = ZOOM_STEPS.find((step) => step > effective + epsilon);
    return higher ?? ZOOM_STEPS[ZOOM_STEPS.length - 1]!;
  }
  for (let i = ZOOM_STEPS.length - 1; i >= 0; i--) {
    const step = ZOOM_STEPS[i]!;
    if (step < effective - epsilon) return step;
  }
  return ZOOM_STEPS[0]!;
}

function toPercentRect(rect: LayoutCanvasRect, viewport: LayoutCanvasRect): PercentRect {
  if (viewport.width <= 0 || viewport.height <= 0) {
    return { leftPct: 0, topPct: 0, widthPct: 0, heightPct: 0 };
  }
  return {
    leftPct: ((rect.x - viewport.x) / viewport.width) * 100,
    topPct: ((rect.y - viewport.y) / viewport.height) * 100,
    widthPct: (rect.width / viewport.width) * 100,
    heightPct: (rect.height / viewport.height) * 100,
  };
}

function intersectRect(a: LayoutCanvasRect, b: LayoutCanvasRect): LayoutCanvasRect {
  const left = Math.max(a.x, b.x);
  const top = Math.max(a.y, b.y);
  const right = Math.min(a.x + a.width, b.x + b.width);
  const bottom = Math.min(a.y + a.height, b.y + b.height);
  return {
    x: left,
    y: top,
    width: Math.max(0, right - left),
    height: Math.max(0, bottom - top),
  };
}

export function projectLayoutVisual(page: HistoryLayoutPage): VisualLayoutProjection {
  const windowFrame: LayoutCanvasRect | null =
    page.windowSize &&
    Number.isFinite(page.windowSize.width) &&
    Number.isFinite(page.windowSize.height) &&
    page.windowSize.width > 0 &&
    page.windowSize.height > 0
      ? { x: 0, y: 0, width: page.windowSize.width, height: page.windowSize.height }
      : null;

  const padX = windowFrame ? Math.max(120, windowFrame.width * 0.25) : 0;
  const padY = windowFrame ? Math.max(120, windowFrame.height * 0.25) : 0;

  const roleCounts: Record<VisualRoleCategory, number> = {
    input: 0,
    action: 0,
    text: 0,
    container: 0,
    other: 0,
  };

  interface RawBox {
    key: string;
    node: HistoryLayoutNode;
    index: number;
    category: VisualRoleCategory;
    focused: boolean;
    rect: LayoutCanvasRect;
    area: number;
    isOutsideWindow: boolean;
  }

  const rawBoxes: RawBox[] = [];
  const unpositionedNodes: UnpositionedLayoutNode[] = [];
  const orderedNodes: VisualLayoutNodeEntry[] = [];
  const uniqueIds = new Set<string>();
  let defaultSelectedKey: string | null = null;
  let missingBoundsCount = 0;
  let hasEmptyContainers = false;

  let minX = windowFrame ? 0 : Infinity;
  let minY = windowFrame ? 0 : Infinity;
  let maxX = windowFrame ? windowFrame.width : -Infinity;
  let maxY = windowFrame ? windowFrame.height : -Infinity;

  for (let index = 0; index < page.nodes.length; index++) {
    const node = page.nodes[index]!;
    const key = layoutNodeKey(node);
    const category = classifyVisualRole(node.role);
    roleCounts[category] += 1;
    uniqueIds.add(node.id);
    const focused =
      node.focused === true ||
      (node.focused !== false && page.snapshotFocusedNodeId !== null && page.snapshotFocusedNodeId === node.id);

    if (category === 'container' && !focused && (!node.text || node.text.trim().length === 0)) {
      hasEmptyContainers = true;
    }

    if (focused && defaultSelectedKey === null) {
      defaultSelectedKey = key;
    }

    if (!isValidBounds(node.bounds)) {
      missingBoundsCount += 1;
      unpositionedNodes.push({ key, node, index, category, focused, reason: 'missing-bounds' });
      orderedNodes.push({ key, node, index, category, focused, positioned: false });
      continue;
    }

    const [x, y, width, height] = node.bounds;
    const rect: LayoutCanvasRect = { x, y, width, height };

    // Prevent far-offscreen virtualized scroll rows (e.g. y=15000 in a 900pt window)
    // from collapsing the visible window viewport into an unreadable sliver.
    if (windowFrame !== null) {
      const farOffscreen =
        x + width <= -padX ||
        x >= windowFrame.width + padX ||
        y + height <= -padY ||
        y >= windowFrame.height + padY;
      if (farOffscreen) {
        unpositionedNodes.push({ key, node, index, category, focused, reason: 'offscreen' });
        orderedNodes.push({ key, node, index, category, focused, positioned: false });
        continue;
      }

      // Clamp viewport expansion for huge scrolling containers (e.g. [0, -4000, 1200, 18000])
      // that intersect the visible window while extending far beyond its edges.
      minX = Math.min(minX, Math.max(-padX, x));
      minY = Math.min(minY, Math.max(-padY, y));
      maxX = Math.max(maxX, Math.min(windowFrame.width + padX, x + width));
      maxY = Math.max(maxY, Math.min(windowFrame.height + padY, y + height));
    } else {
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (x + width > maxX) maxX = x + width;
      if (y + height > maxY) maxY = y + height;
    }

    const isOutsideWindow =
      windowFrame !== null &&
      (x < 0 || y < 0 || x + width > windowFrame.width || y + height > windowFrame.height);

    orderedNodes.push({ key, node, index, category, focused, positioned: true });
    rawBoxes.push({
      key,
      node,
      index,
      category,
      focused,
      rect,
      area: width * height,
      isOutsideWindow,
    });
  }

  const hasValidViewport =
    Number.isFinite(minX) &&
    Number.isFinite(minY) &&
    Number.isFinite(maxX) &&
    Number.isFinite(maxY) &&
    maxX > minX &&
    maxY > minY;

  const viewport: LayoutCanvasRect = hasValidViewport
    ? { x: minX, y: minY, width: maxX - minX, height: maxY - minY }
    : { x: 0, y: 0, width: 0, height: 0 };

  const windowFramePct = windowFrame && hasValidViewport ? toPercentRect(windowFrame, viewport) : null;

  // Painter's order: strictly largest area back -> smallest front so child controls
  // remain hoverable and clickable even when a large parent container has focus.
  rawBoxes.sort((a, b) => {
    if (a.area !== b.area) return b.area - a.area;
    const aContainer = a.category === 'container' ? 0 : 1;
    const bContainer = b.category === 'container' ? 0 : 1;
    if (aContainer !== bContainer) return aContainer - bContainer;
    if (a.focused !== b.focused) return a.focused ? 1 : -1;
    return a.index - b.index;
  });

  const boxes: VisualLayoutBox[] = rawBoxes.map((item) => {
    const displayRect = hasValidViewport ? intersectRect(item.rect, viewport) : item.rect;
    const pct = toPercentRect(displayRect, viewport);
    return {
      ...item,
      displayRect,
      ...pct,
    };
  });

  return {
    viewport,
    windowFrame,
    windowFramePct,
    boxes,
    unpositionedNodes,
    orderedNodes,
    roleCounts,
    uniqueNodeCount: uniqueIds.size,
    missingBoundsCount,
    hasEmptyContainers,
    defaultSelectedKey,
  };
}

export function matchesLayoutFilter(
  node: HistoryLayoutNode,
  category: VisualRoleCategory,
  focused: boolean,
  options: LayoutFilterOptions,
): boolean {
  if (options.roleCategory !== 'all' && category !== options.roleCategory) {
    return false;
  }
  if (
    options.hideEmptyContainers &&
    category === 'container' &&
    !focused &&
    (!node.text || node.text.trim().length === 0)
  ) {
    return false;
  }
  const needle = options.query.trim().toLowerCase();
  if (!needle) return true;
  if (node.id.toLowerCase().includes(needle)) return true;
  if (node.role.toLowerCase().includes(needle)) return true;
  if (node.text && node.text.toLowerCase().includes(needle)) return true;
  return false;
}

/**
 * Returns all boxes covering `(x, y)` ordered front-to-back (topmost first,
 * i.e. reverse of painter's render order).
 */
export function findBoxesAtPoint(boxes: readonly VisualLayoutBox[], x: number, y: number): VisualLayoutBox[] {
  const hits: VisualLayoutBox[] = [];
  for (let i = boxes.length - 1; i >= 0; i--) {
    const box = boxes[i]!;
    if (
      x >= box.rect.x &&
      x <= box.rect.x + box.rect.width &&
      y >= box.rect.y &&
      y <= box.rect.y + box.rect.height
    ) {
      hits.push(box);
    }
  }
  return hits;
}

export function formatRelativeBounds(rect: LayoutCanvasRect, frame: LayoutCanvasRect | null): string | null {
  if (!frame || frame.width <= 0 || frame.height <= 0) return null;
  const pct = (v: number, total: number) => `${((v / total) * 100).toFixed(1)}%`;
  return `${pct(rect.x, frame.width)}, ${pct(rect.y, frame.height)} (${pct(rect.width, frame.width)} x ${pct(rect.height, frame.height)})`;
}

export function mergeLayoutPages(prev: HistoryLayoutPage, next: HistoryLayoutPage): HistoryLayoutPage {
  if (prev.eventId !== next.eventId || prev.snapshotId !== next.snapshotId) {
    return prev;
  }
  const seen = new Set(prev.nodes.map((node) => layoutNodeKey(node)));
  const mergedNodes = [...prev.nodes];
  let addedTextUnits = 0;
  for (const node of next.nodes) {
    const key = layoutNodeKey(node);
    if (seen.has(key)) continue;
    seen.add(key);
    mergedNodes.push(node);
    if (node.text) addedTextUnits += node.text.length;
  }

  // Reconcile pagination-scoped missingReasons when pages are merged into one view.
  const startedFromOrigin = !prev.missingReasons.includes('continuation-page');
  const reasonSet = new Set([...prev.missingReasons, ...next.missingReasons]);
  if (!next.hasMore) {
    reasonSet.delete('page-truncated');
  }
  if (startedFromOrigin) {
    reasonSet.delete('continuation-page');
  }
  const missingReasons = [...reasonSet];
  const combinedReasons = [...new Set([...next.sourceCoverage.missingReasons, ...missingReasons])];

  const merged: HistoryLayoutPage = {
    ...next,
    nodes: mergedNodes,
    missingReasons,
    coverage: {
      status:
        next.sourceCoverage.status === 'unknown'
          ? 'unknown'
          : combinedReasons.length > 0
            ? 'partial'
            : next.sourceCoverage.status,
      truncated: next.sourceCoverage.truncated || next.hasMore,
      missingReasons: combinedReasons,
    },
    projection: {
      ...next.projection,
      returnedNodes: mergedNodes.length,
      returnedTextUnits: prev.projection.returnedTextUnits + addedTextUnits,
    },
  };
  return merged;
}
