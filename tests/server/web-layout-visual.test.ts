import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import esbuild from 'esbuild';
import { JSDOM } from 'jsdom';
import type React from 'react';
import type { createRoot as CreateRootFn } from 'react-dom/client';
import type { HistoryLayoutNode, HistoryLayoutPage } from '../../src/shared/api-types.ts';
import {
  classifyVisualRole,
  findBoxesAtPoint,
  formatRelativeBounds,
  formatRoleShort,
  isValidBounds,
  layoutNodeKey,
  matchesLayoutFilter,
  mergeLayoutPages,
  nextZoomStep,
  previewText,
  projectLayoutVisual,
} from '../../src/web/layout-visual.ts';

function makeNode(overrides: Partial<HistoryLayoutNode> & { id: string }): HistoryLayoutNode {
  return {
    role: 'AXStaticText',
    roleSource: 'ax',
    text: null,
    textOffset: 0,
    textLength: null,
    textTruncated: false,
    bounds: [10, 20, 100, 30],
    observedAtMs: 1_700_000_000_000,
    boundsObservedAtMs: 1_700_000_000_000,
    focused: null,
    ...overrides,
  };
}

function makeLayoutPage(overrides: Partial<HistoryLayoutPage> = {}): HistoryLayoutPage {
  const nodes = overrides.nodes ?? [];
  return {
    found: true,
    source: 'encrypted-history',
    evidenceSource: 'ax.tree',
    untrustedData: true,
    consistency: 'non-atomic',
    eventId: 'evt-1',
    snapshotId: 'snap-1',
    applicationId: 'com.example.industrial',
    windowId: 'win-1',
    captureStartMs: 1_700_000_000_000,
    captureEndMs: 1_700_000_000_050,
    geometryObservedAtMs: 1_700_000_000_050,
    coordinateSpace: 'window-top-left-point',
    windowSize: { width: 1000, height: 600 },
    snapshotFocusedNodeId: null,
    sourceCoverage: { status: 'complete', truncated: false, missingReasons: [] },
    coverage: { status: 'complete', truncated: false, missingReasons: [] },
    projection: {
      totalNodes: nodes.length,
      defaultOmittedNodes: 0,
      defaultFilteredNodes: 0,
      nodeIdFilteredNodes: 0,
      spatialFilteredNodes: 0,
      missingGeometryFilteredNodes: 0,
      missingGeometryNodes: 0,
      unmatchedRequestedNodeIds: 0,
      matchedNodes: nodes.length,
      returnedNodes: nodes.length,
      returnedTextUnits: 0,
    },
    nodes,
    truncated: false,
    missingReasons: [],
    hasMore: false,
    ...overrides,
  };
}

test('classifyVisualRole maps macOS AX, Windows UIA, and canonical protocol roles cleanly', () => {
  // Canonical protocol category roles (SurfaceNode['role'])
  assert.equal(classifyVisualRole('editable'), 'input');
  assert.equal(classifyVisualRole('terminal'), 'input');
  assert.equal(classifyVisualRole('text'), 'text');
  assert.equal(classifyVisualRole('container'), 'container');
  assert.equal(classifyVisualRole('other'), 'other');

  assert.equal(classifyVisualRole('AXTextField'), 'input');
  assert.equal(classifyVisualRole('AXTextArea'), 'input');
  assert.equal(classifyVisualRole('AXComboBox'), 'input');
  assert.equal(classifyVisualRole('EditControlType'), 'input');
  assert.equal(classifyVisualRole('editor'), 'input');

  assert.equal(classifyVisualRole('AXButton'), 'action');
  assert.equal(classifyVisualRole('AXPopUpButton'), 'action');
  assert.equal(classifyVisualRole('AXCheckBox'), 'action');
  assert.equal(classifyVisualRole('AXMenuItem'), 'action');
  assert.equal(classifyVisualRole('AXMenuBarItem'), 'action');
  assert.equal(classifyVisualRole('AXRadioButton'), 'action');
  assert.equal(classifyVisualRole('AXTab'), 'action');
  assert.equal(classifyVisualRole('TabItemControlType'), 'action');
  assert.equal(classifyVisualRole('ButtonControlType'), 'action');

  assert.equal(classifyVisualRole('AXGroup'), 'container');
  assert.equal(classifyVisualRole('AXScrollArea'), 'container');
  assert.equal(classifyVisualRole('AXTabGroup'), 'container');
  assert.equal(classifyVisualRole('AXMenuBar'), 'container');
  assert.equal(classifyVisualRole('AXRadioGroup'), 'container');
  assert.equal(classifyVisualRole('PaneControlType'), 'container');

  assert.equal(classifyVisualRole('AXStaticText'), 'text');
  assert.equal(classifyVisualRole('AXHeading'), 'text');
  assert.equal(classifyVisualRole('AXCell'), 'text');
  assert.equal(classifyVisualRole('ListItemControlType'), 'text');
  assert.equal(classifyVisualRole('TreeItem'), 'text');
  assert.equal(classifyVisualRole('DataItem'), 'text');

  assert.equal(classifyVisualRole('AXUnknownWidget'), 'other');
  assert.equal(classifyVisualRole(''), 'other');
});

test('projectLayoutVisual keeps painter order area-based even when a large container has focus', () => {
  const page = makeLayoutPage({
    windowSize: { width: 1000, height: 600 },
    snapshotFocusedNodeId: 'n-panel',
    nodes: [
      makeNode({ id: 'n-btn', role: 'AXButton', text: 'Run', bounds: [20, 20, 80, 30] }),
      makeNode({ id: 'n-panel', role: 'AXGroup', text: null, bounds: [0, 0, 1000, 600] }),
      makeNode({ id: 'n-same-container', role: 'AXGroup', bounds: [20, 20, 80, 30] }),
      makeNode({ id: 'n-input', role: 'AXTextField', text: '42.0', bounds: [120, 20, 200, 30] }),
      makeNode({ id: 'n-popover', role: 'AXGroup', text: 'Tooltip', bounds: [-20, 10, 100, 40] }),
      makeNode({ id: 'n-offscreen', role: 'AXRow', text: 'Row 900', bounds: [0, 15000, 1000, 24] }),
      makeNode({ id: 'n-missing', role: 'AXStaticText', text: 'No geom', bounds: null }),
      makeNode({ id: 'n-zero', role: 'AXStaticText', text: 'Zero', bounds: [10, 10, 0, 20] }),
    ],
  });

  const proj = projectLayoutVisual(page);

  // Slight overflow (-20..1000) expands viewport; far-offscreen y=15000 does NOT crush viewport.
  assert.deepEqual(proj.viewport, { x: -20, y: 0, width: 1020, height: 600 });
  assert.deepEqual(proj.windowFrame, { x: 0, y: 0, width: 1000, height: 600 });
  assert.ok(proj.windowFramePct !== null);
  assert.ok(Math.abs(proj.windowFramePct.leftPct - (20 / 1020) * 100) < 1e-6);

  // Strict area painter order: focused 1000x600 panel stays at the back so smaller controls remain clickable.
  assert.deepEqual(
    proj.boxes.map((b) => b.node.id),
    ['n-panel', 'n-input', 'n-popover', 'n-same-container', 'n-btn'],
  );

  const popover = proj.boxes.find((b) => b.node.id === 'n-popover')!;
  assert.equal(popover.isOutsideWindow, true);
  assert.equal(proj.defaultSelectedKey, 'n-panel:0');
  assert.equal(proj.missingBoundsCount, 2);
  assert.equal(proj.hasEmptyContainers, true);

  assert.deepEqual(
    proj.unpositionedNodes.map((u) => [u.node.id, u.reason]),
    [
      ['n-offscreen', 'offscreen'],
      ['n-missing', 'missing-bounds'],
      ['n-zero', 'missing-bounds'],
    ],
  );

  // Hit-testing at (40, 30) returns boxes front-to-back with child button above focused full-window panel.
  const hits = findBoxesAtPoint(proj.boxes, 40, 30);
  assert.deepEqual(
    hits.map((b) => b.node.id),
    ['n-btn', 'n-same-container', 'n-popover', 'n-panel'],
  );
});

test('projectLayoutVisual clamps viewport for huge scrolling containers spanning window boundaries', () => {
  const page = makeLayoutPage({
    windowSize: { width: 1200, height: 800 },
    nodes: [
      makeNode({ id: 'scroll-doc', role: 'AXWebArea', text: 'Long document', bounds: [0, -4000, 1200, 18000] }),
      makeNode({ id: 'btn', role: 'AXButton', text: 'Save', bounds: [100, 100, 80, 30] }),
      // Exactly touching -padX (-300) boundary must be treated as offscreen so zero-width boxes never appear.
      makeNode({ id: 'touch-edge', role: 'AXStaticText', text: 'Edge', bounds: [-400, 100, 100, 30] }),
    ],
  });

  const proj = projectLayoutVisual(page);
  // padX = 300, padY = 200 -> clamped viewport height is 1200 (not 18000!).
  assert.deepEqual(proj.viewport, { x: 0, y: -200, width: 1200, height: 1200 });

  const docBox = proj.boxes.find((b) => b.node.id === 'scroll-doc')!;
  // Exact source rect is preserved for inspection while displayRect is clipped to viewport.
  assert.deepEqual(docBox.rect, { x: 0, y: -4000, width: 1200, height: 18000 });
  assert.deepEqual(docBox.displayRect, { x: 0, y: -200, width: 1200, height: 1200 });
  assert.equal(docBox.topPct, 0);
  assert.equal(docBox.heightPct, 100);
  assert.equal(docBox.isOutsideWindow, true);

  assert.deepEqual(
    proj.unpositionedNodes.map((u) => [u.node.id, u.reason]),
    [['touch-edge', 'offscreen']],
  );
});

test('projectLayoutVisual handles missing/invalid windowSize and all-negative multi-monitor coordinates', () => {
  const negMonitorPage = makeLayoutPage({
    windowSize: null,
    nodes: [
      makeNode({ id: 'a', bounds: [-1200, -500, 300, 200] }),
      makeNode({ id: 'b', bounds: [-800, -400, 100, 50] }),
    ],
  });
  const projNeg = projectLayoutVisual(negMonitorPage);
  assert.equal(projNeg.windowFrame, null);
  assert.equal(projNeg.windowFramePct, null);
  assert.deepEqual(projNeg.viewport, { x: -1200, y: -500, width: 500, height: 200 });
  assert.equal(projNeg.boxes[0]!.leftPct, 0);

  const badWindowPage = makeLayoutPage({
    windowSize: { width: 0, height: Number.NaN },
    nodes: [makeNode({ id: 'x', bounds: [10, 20, 100, 50] })],
  });
  const projBadWin = projectLayoutVisual(badWindowPage);
  assert.equal(projBadWin.windowFrame, null);
  assert.deepEqual(projBadWin.viewport, { x: 10, y: 20, width: 100, height: 50 });

  const emptyGeomPage = makeLayoutPage({
    windowSize: null,
    nodes: [makeNode({ id: 'x', bounds: null })],
  });
  const projEmpty = projectLayoutVisual(emptyGeomPage);
  assert.deepEqual(projEmpty.viewport, { x: 0, y: 0, width: 0, height: 0 });
  assert.equal(projEmpty.boxes.length, 0);
  assert.equal(projEmpty.unpositionedNodes.length, 1);

  // Explicit node.focused === false overrides snapshotFocusedNodeId fallback.
  const explicitFalse = makeLayoutPage({
    snapshotFocusedNodeId: 'n1',
    nodes: [makeNode({ id: 'n1', focused: false, bounds: [0, 0, 100, 40] })],
  });
  const projFalse = projectLayoutVisual(explicitFalse);
  assert.equal(projFalse.boxes[0]!.focused, false);
  assert.equal(projFalse.defaultSelectedKey, null);
});

test('matchesLayoutFilter filters by role, query, and hideEmptyContainers cleanly', () => {
  const emptyContainer = makeNode({ id: 'g1', role: 'AXGroup', text: '   ' });
  const labeledContainer = makeNode({ id: 'g2', role: 'AXGroup', text: 'Inspector Panel' });
  const button = makeNode({ id: 'b1', role: 'AXButton', text: 'Apply' });

  assert.equal(
    matchesLayoutFilter(emptyContainer, 'container', false, {
      query: '',
      roleCategory: 'all',
      hideEmptyContainers: true,
    }),
    false,
  );
  // Focused empty container remains visible even when hideEmptyContainers is enabled.
  assert.equal(
    matchesLayoutFilter(emptyContainer, 'container', true, {
      query: '',
      roleCategory: 'all',
      hideEmptyContainers: true,
    }),
    true,
  );
  assert.equal(
    matchesLayoutFilter(labeledContainer, 'container', false, {
      query: 'inspector',
      roleCategory: 'container',
      hideEmptyContainers: true,
    }),
    true,
  );
  assert.equal(
    matchesLayoutFilter(button, 'action', false, {
      query: 'b1',
      roleCategory: 'action',
      hideEmptyContainers: true,
    }),
    true,
  );
  assert.equal(
    matchesLayoutFilter(button, 'action', false, {
      query: 'missing',
      roleCategory: 'all',
      hideEmptyContainers: false,
    }),
    false,
  );
});

test('mergeLayoutPages reconciles pagination coverage, counts unique nodes, and rejects mismatched snapshots', () => {
  const page1 = makeLayoutPage({
    hasMore: true,
    truncated: true,
    nextCursor: 'cursor-2',
    missingReasons: ['default-node-filter', 'page-truncated'],
    coverage: { status: 'partial', truncated: true, missingReasons: ['default-node-filter', 'page-truncated'] },
    nodes: [
      makeNode({ id: 'n1', text: 'abc', textOffset: 0 }),
      makeNode({ id: 'n1', text: 'def', textOffset: 3 }),
    ],
  });
  page1.projection.returnedTextUnits = 6;

  const page2 = makeLayoutPage({
    hasMore: false,
    truncated: false,
    missingReasons: ['default-node-filter', 'continuation-page'],
    coverage: {
      status: 'partial',
      truncated: false,
      missingReasons: ['default-node-filter', 'continuation-page'],
    },
    nodes: [
      makeNode({ id: 'n1', text: 'def', textOffset: 3 }),
      makeNode({ id: 'n2', text: 'xyz', textOffset: 0 }),
    ],
  });

  const merged = mergeLayoutPages(page1, page2);
  assert.deepEqual(
    merged.nodes.map((n) => layoutNodeKey(n)),
    ['n1:0', 'n1:3', 'n2:0'],
  );
  assert.equal(merged.hasMore, false);
  assert.equal(merged.truncated, false);
  assert.deepEqual(merged.missingReasons, ['default-node-filter']);
  assert.equal(merged.coverage.status, 'partial');
  assert.equal(merged.coverage.truncated, false);
  assert.deepEqual(merged.coverage.missingReasons, ['default-node-filter']);
  assert.equal(merged.projection.returnedNodes, 3);
  assert.equal(merged.projection.returnedTextUnits, 9);

  // Unique node count tracks distinct node.id across multi-chunk nodes.
  const mergedProj = projectLayoutVisual(merged);
  assert.equal(mergedProj.uniqueNodeCount, 2);

  // Full completion with zero remaining reasons restores complete coverage.
  const cleanP1 = makeLayoutPage({
    hasMore: true,
    truncated: true,
    missingReasons: ['page-truncated'],
    nodes: [makeNode({ id: 'a', text: 'one' })],
  });
  const cleanP2 = makeLayoutPage({
    hasMore: false,
    truncated: false,
    missingReasons: ['continuation-page'],
    nodes: [makeNode({ id: 'b', text: 'two' })],
  });
  const cleanMerged = mergeLayoutPages(cleanP1, cleanP2);
  assert.deepEqual(cleanMerged.missingReasons, []);
  assert.equal(cleanMerged.coverage.status, 'complete');
  assert.equal(cleanMerged.coverage.truncated, false);

  // Mismatched event/snapshot must NEVER clobber prev.
  const different = makeLayoutPage({ eventId: 'evt-2', snapshotId: 'snap-2', nodes: [makeNode({ id: 'n9' })] });
  assert.equal(mergeLayoutPages(page1, different).eventId, 'evt-1');
});

test('nextZoomStep, previewText, formatRoleShort, formatRelativeBounds, and isValidBounds handle edge cases', () => {
  // Stepping down from Fit at 0.48 scale zooms OUT to 0.25 instead of jumping UP to 0.75.
  assert.equal(nextZoomStep('fit', -1, 0.48), 0.25);
  assert.equal(nextZoomStep('fit', 1, 0.48), 0.5);
  assert.equal(nextZoomStep(0.25, -1, 0.48), 0.25);
  assert.equal(nextZoomStep(2, 1, 0.48), 2);
  assert.equal(nextZoomStep(1, 1, 1), 1.25);

  assert.equal(previewText('  hello\n\t world  ', 20), 'hello world');
  assert.equal(previewText('a'.repeat(50), 10), 'aaaaaaaaa...');
  assert.equal(previewText(null), '');

  assert.equal(formatRoleShort('AXStaticText'), 'StaticText');
  assert.equal(formatRoleShort('ButtonControlType'), 'Button');
  assert.equal(formatRoleShort('AX'), 'AX');
  assert.equal(formatRoleShort(''), 'Node');

  assert.equal(
    formatRelativeBounds({ x: 100, y: 60, width: 250, height: 30 }, { x: 0, y: 0, width: 1000, height: 600 }),
    '10.0%, 10.0% (25.0% x 5.0%)',
  );
  assert.equal(formatRelativeBounds({ x: 0, y: 0, width: 10, height: 10 }, null), null);

  assert.equal(isValidBounds([0, 0, 10, 10]), true);
  assert.equal(isValidBounds([0, 0, -5, 10]), false);
  assert.equal(isValidBounds([Number.NaN, 0, 10, 10]), false);
  assert.equal(isValidBounds(null), false);
});

test('DOM interaction: SegmentedControl prevents deselection and LayoutInspector handles hit-test, overlays, pagination, and snapshot resets', async () => {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-web-test-'));
  const savedDescriptors = new Map<string, PropertyDescriptor | undefined>();
  const setGlobal = (key: string, value: unknown) => {
    if (!savedDescriptors.has(key)) {
      savedDescriptors.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    }
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
  };

  let dom: JSDOM | null = null;
  let root: ReturnType<typeof CreateRootFn> | null = null;
  let bundledAct: ((cb: () => void | Promise<void>) => Promise<void>) | null = null;
  const openedChannels: MessageChannel[] = [];

  try {
    const entryPath = path.join(tmpDir, 'entry.tsx');
    const outPath = path.join(tmpDir, 'bundle.mjs');
    const repoRoot = process.cwd();

    await fs.writeFile(
      entryPath,
      [
        `export * as React from 'react';`,
        `export { act } from 'react';`,
        `export { createRoot } from 'react-dom/client';`,
        `export { SegmentedControl } from ${JSON.stringify(path.join(repoRoot, 'src/web/ui.tsx'))};`,
        `export { LayoutInspector } from ${JSON.stringify(path.join(repoRoot, 'src/web/tabs/layout-inspector.tsx'))};`,
        `export { createTranslator } from ${JSON.stringify(path.join(repoRoot, 'src/web/i18n.ts'))};`,
      ].join('\n'),
    );

    await esbuild.build({
      entryPoints: [entryPath],
      outfile: outPath,
      bundle: true,
      format: 'esm',
      platform: 'browser',
      nodePaths: [path.join(repoRoot, 'node_modules')],
      jsx: 'automatic',
    });

    dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
      url: 'http://127.0.0.1/',
    });

    // React 18's act()/scheduler opens MessageChannels without closing ports; track and close them on teardown so Node exits cleanly.
    const OriginalMessageChannel = globalThis.MessageChannel;
    if (typeof OriginalMessageChannel === 'function') {
      setGlobal(
        'MessageChannel',
        class TrackedMessageChannel extends OriginalMessageChannel {
          constructor() {
            super();
            openedChannels.push(this);
          }
        },
      );
    }
    setGlobal('IS_REACT_ACT_ENVIRONMENT', true);
    setGlobal('window', dom.window);
    setGlobal('document', dom.window.document);
    setGlobal('navigator', dom.window.navigator);
    setGlobal('HTMLElement', dom.window.HTMLElement);
    setGlobal('Node', dom.window.Node);
    setGlobal('Element', dom.window.Element);
    setGlobal('Event', dom.window.Event);
    setGlobal('MouseEvent', dom.window.MouseEvent);
    setGlobal('KeyboardEvent', dom.window.KeyboardEvent);
    setGlobal('SVGElement', dom.window.SVGElement);
    setGlobal('getComputedStyle', dom.window.getComputedStyle);
    setGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0));
    setGlobal('cancelAnimationFrame', (id: number) => clearTimeout(id));

    const container = dom.window.document.getElementById('root')!;

    const mod = (await import(pathToFileURL(outPath).href)) as {
      React: typeof React;
      act: (cb: () => void | Promise<void>) => Promise<void>;
      createRoot: typeof CreateRootFn;
      SegmentedControl: React.FC<{
        value: 'list' | 'visual';
        onChange: (v: 'list' | 'visual') => void;
        ariaLabel: string;
        options: { value: 'list' | 'visual'; label: string }[];
      }>;
      LayoutInspector: React.FC<{
        page: HistoryLayoutPage;
        viewMode: 'list' | 'visual';
        onViewModeChange: (v: 'list' | 'visual') => void;
        busy: boolean;
        t: (key: string) => string;
      }>;
      createTranslator: (lang: 'en' | 'zh') => (key: string) => string;
    };

    const { React: BundledReact, act, createRoot: bundledCreateRoot } = mod;
    bundledAct = act;
    root = bundledCreateRoot(container);
    const t = mod.createTranslator('en');

    // 1. SegmentedControl never deselects active option and switches cleanly.
    const changes: string[] = [];
    function SegHarness() {
      const [mode, setMode] = BundledReact.useState<'list' | 'visual'>('visual');
      return BundledReact.createElement(mod.SegmentedControl, {
        value: mode,
        onChange: (next) => {
          changes.push(next);
          setMode(next);
        },
        ariaLabel: 'Mode',
        options: [
          { value: 'list', label: 'List' },
          { value: 'visual', label: 'Visual' },
        ],
      });
    }

    await act(async () => {
      root!.render(BundledReact.createElement(SegHarness));
    });
    const segButtons = Array.from(container.querySelectorAll<HTMLButtonElement>('.chmcp-segmented-item'));
    assert.equal(segButtons.length, 2);
    assert.equal(segButtons[1]!.getAttribute('aria-pressed'), 'true');

    // Clicking active 'Visual' does NOT deselect it.
    await act(async () => {
      segButtons[1]!.click();
    });
    assert.equal(changes.length, 0);
    assert.equal(segButtons[1]!.getAttribute('aria-pressed'), 'true');

    // Clicking 'List' switches cleanly.
    await act(async () => {
      segButtons[0]!.click();
    });
    assert.deepEqual(changes, ['list']);
    assert.equal(segButtons[0]!.getAttribute('aria-pressed'), 'true');
    assert.equal(segButtons[1]!.getAttribute('aria-pressed'), 'false');

    // 2. LayoutInspector: keyboard + pointer hit-testing, overlays, pagination persistence, list->visual selection sync, and keyed snapshot reset.
    const pageA = makeLayoutPage({
      eventId: 'evt-A',
      snapshotId: 'snap-A',
      snapshotFocusedNodeId: 'parent-panel',
      nodes: [
        makeNode({ id: 'parent-panel', role: 'AXGroup', text: 'Main Pane', bounds: [0, 0, 1000, 600] }),
        makeNode({ id: 'child-btn', role: 'AXButton', text: 'Apply', bounds: [100, 100, 120, 36] }),
        makeNode({ id: 'field-1', role: 'editable', roleSource: 'category', text: '12.5', bounds: [300, 100, 200, 36] }),
      ],
    });
    const pageAExpanded = makeLayoutPage({
      ...pageA,
      nodes: [
        ...pageA.nodes,
        makeNode({ id: 'field-2', role: 'AXTextField', text: '99.0', bounds: [300, 160, 200, 36] }),
      ],
    });
    const pageB = makeLayoutPage({
      eventId: 'evt-B',
      snapshotId: 'snap-B',
      nodes: [
        makeNode({ id: 'only-text', role: 'AXStaticText', text: 'Ready', bounds: [20, 20, 200, 30] }),
      ],
    });

    function InspectorHarness({ currentPage }: { currentPage: HistoryLayoutPage }) {
      const [mode, setMode] = BundledReact.useState<'list' | 'visual'>('visual');
      return BundledReact.createElement(mod.LayoutInspector, {
        key: `${currentPage.eventId}:${currentPage.snapshotId}`,
        page: currentPage,
        viewMode: mode,
        onViewModeChange: setMode,
        busy: false,
        t,
      });
    }

    await act(async () => {
      root!.render(BundledReact.createElement(InspectorHarness, { currentPage: pageA }));
    });

    // No empty containers exist in pageA -> hideEmptyContainers checkbox is NOT rendered.
    assert.equal(container.querySelector('.chmcp-layout-check-inline'), null);

    // Focus/selection highlights are rendered as separate pointer-events: none overlays (not mutating box z-index).
    assert.ok(container.querySelector('.chmcp-layout-highlight--focused') !== null);
    assert.ok(container.querySelector('.chmcp-layout-highlight--selected') !== null);

    // Trigger keyboard-style click (detail === 0, clientX === 0, clientY === 0) on child-btn.
    const findBox = (id: string) =>
      Array.from(container.querySelectorAll<HTMLButtonElement>('.chmcp-layout-box')).find((el) =>
        el.getAttribute('aria-label')?.includes(id),
      );
    const childBtn = findBox('child-btn');
    assert.ok(childBtn, 'child-btn box should render on canvas');
    await act(async () => {
      childBtn!.dispatchEvent(new dom!.window.MouseEvent('click', { bubbles: true, detail: 0, clientX: 0, clientY: 0 }));
    });
    assert.equal(childBtn!.getAttribute('aria-pressed'), 'true');
    assert.equal(container.querySelectorAll('.chmcp-layout-overlap-item').length, 2);

    // Pointer click (detail === 1) with stage padding-box border offset maps accurately to child-btn + parent-panel.
    const stageEl = container.querySelector<HTMLDivElement>('.chmcp-layout-stage')!;
    Object.defineProperty(stageEl, 'clientLeft', { value: 1, configurable: true });
    Object.defineProperty(stageEl, 'clientTop', { value: 1, configurable: true });
    Object.defineProperty(stageEl, 'clientWidth', { value: 500, configurable: true });
    Object.defineProperty(stageEl, 'clientHeight', { value: 300, configurable: true });
    stageEl.getBoundingClientRect = () =>
      ({
        left: 10,
        top: 20,
        width: 502,
        height: 302,
        right: 512,
        bottom: 322,
        x: 10,
        y: 20,
        toJSON: () => ({}),
      }) as DOMRect;
    // Viewport is 1000x600 -> (150, 115) maps to clientX = 11 + 75 = 86, clientY = 21 + 57.5 = 78.5.
    await act(async () => {
      childBtn!.dispatchEvent(new dom!.window.MouseEvent('click', { bubbles: true, detail: 1, clientX: 86, clientY: 79 }));
    });
    assert.equal(container.querySelectorAll('.chmcp-layout-overlap-item').length, 2);

    // Filtering out parent-panel via Action role pill immediately drops parent-panel from overlapping stack.
    const actionPill = Array.from(container.querySelectorAll<HTMLButtonElement>('.chmcp-filter-pill')).find((el) =>
      el.textContent?.includes('Action'),
    );
    assert.ok(actionPill);
    await act(async () => {
      actionPill!.click();
    });
    assert.equal(container.querySelectorAll('.chmcp-layout-overlap-item').length, 0);

    // Reset filter to All, then verify Escape clears pinned selection.
    const allPill = container.querySelector<HTMLButtonElement>('.chmcp-filter-pill')!;
    await act(async () => {
      allPill.click();
    });
    const layoutRoot = container.querySelector<HTMLElement>('.chmcp-layout-root')!;
    await act(async () => {
      layoutRoot.dispatchEvent(new dom!.window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    });
    assert.equal(container.querySelector('.chmcp-layout-highlight--selected'), null);

    // Switch to List view, select field-1 via keyboard button (aria-pressed), switch back to Visual -> selection persists.
    const listSegBtn = container.querySelectorAll<HTMLButtonElement>('.chmcp-segmented-item')[0]!;
    await act(async () => {
      listSegBtn.click();
    });
    const field1ListBtn = Array.from(container.querySelectorAll<HTMLButtonElement>('.chmcp-table-select-btn')).find(
      (el) => el.textContent?.includes('field-1'),
    );
    assert.ok(field1ListBtn);
    await act(async () => {
      field1ListBtn!.click();
    });
    assert.equal(field1ListBtn!.getAttribute('aria-pressed'), 'true');

    const visualSegBtn = container.querySelectorAll<HTMLButtonElement>('.chmcp-segmented-item')[1]!;
    await act(async () => {
      visualSegBtn.click();
    });
    assert.equal(findBox('field-1')?.getAttribute('aria-pressed'), 'true');

    // Filter to Input on pageA, then simulate Load more nodes (same eventId:snapshotId) -> filter & selection persist!
    const inputPill = Array.from(container.querySelectorAll<HTMLButtonElement>('.chmcp-filter-pill')).find((el) =>
      el.textContent?.includes('Input'),
    );
    assert.ok(inputPill, 'Input filter pill should exist on pageA');
    await act(async () => {
      inputPill!.click();
    });
    assert.equal(container.querySelectorAll('.chmcp-layout-box').length, 1);

    await act(async () => {
      root!.render(BundledReact.createElement(InspectorHarness, { currentPage: pageAExpanded }));
    });
    assert.equal(container.querySelectorAll('.chmcp-layout-box').length, 2);
    assert.equal(findBox('field-1')?.getAttribute('aria-pressed'), 'true');

    // Switch to keyed pageB (0 Input nodes) -> stale Input filter resets cleanly so pageB is NOT empty!
    await act(async () => {
      root!.render(BundledReact.createElement(InspectorHarness, { currentPage: pageB }));
    });
    assert.equal(container.querySelectorAll('.chmcp-layout-box').length, 1);
    const activePill = container.querySelector('.chmcp-filter-pill[data-active]');
    assert.ok(activePill?.textContent?.includes('All'));
  } finally {
    if (root) {
      if (bundledAct) {
        await bundledAct(async () => {
          root!.unmount();
        });
      } else {
        root.unmount();
      }
    }
    dom?.window.close();
    for (const ch of openedChannels) {
      ch.port1.close();
      ch.port2.close();
    }
    for (const [key, desc] of savedDescriptors.entries()) {
      if (desc === undefined) {
        delete (globalThis as Record<string, unknown>)[key];
      } else {
        Object.defineProperty(globalThis, key, desc);
      }
    }
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
});
