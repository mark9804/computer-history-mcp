import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { PassThrough, Writable } from 'node:stream';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import esbuild from 'esbuild';
import { JSDOM } from 'jsdom';
import type React from 'react';
import type { createRoot as CreateRootFn } from 'react-dom/client';
import enLocale from '../../locale/en.json' with { type: 'json' };
import zhLocale from '../../locale/zh.json' with { type: 'json' };
import type { SpawnManaged } from '../../src/host/collectors/process.ts';
import { createHistoryService } from '../../src/host/service/history-service.ts';
import type {
  NormalizedCaptureStartOptions,
  PermissionStatus,
  ServiceStatus,
} from '../../src/shared/api-types.ts';
import {
  defaultCaptureStartOptions,
  isOpaqueWindowDiscoveryCandidate,
  MAX_OPAQUE_DISCOVERY_APPS,
} from '../../src/shared/app-policy.ts';
import type {
  Capability,
  CapturePolicy,
  Observation,
  Stamp,
  SurfaceNode,
  WireMessage,
} from '../../src/shared/protocol/generated.ts';
import { encodeFrame, FrameDecoder } from '../../src/shared/protocol/validate.ts';
import { MemoryKeyProvider } from '../../src/storage/index.ts';

function makeWindowSurfaceObservation(options: {
  eventId?: string;
  seq?: number;
  applicationId: string;
  source?: 'ax.tree' | 'uia.tree' | 'vision.ocr' | 'fixture';
  scope?: 'window' | 'region';
  mode?: 'full' | 'diff';
  privateState?: 'normal' | 'user-authorized';
  windowSize?: { width: number; height: number } | undefined;
  truncated?: boolean;
  missingReasons?: string[];
  nodes: SurfaceNode[];
  eventTimeMs?: number;
  stamp?: Stamp;
  instanceId?: string;
  deviceId?: string;
  processId?: number;
  windowId?: string;
}): Observation {
  const now = options.eventTimeMs ?? Date.now();
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: options.eventId ?? `evt_${options.seq ?? 1}`,
    instanceId: options.instanceId ?? 'inst_opaque_1',
    seq: options.seq ?? 1,
    eventTimeMs: now,
    monotonicMs: 500 + (options.seq ?? 1),
    target: {
      kind: 'resolved',
      identity: {
        deviceId: options.deviceId ?? 'dev_opaque',
        osSessionId: 'sess-1',
        desktopId: 'desk-1',
        processId: options.processId ?? 4242,
        processStartTime: '2026-12-01T00:00:00Z',
        applicationId: options.applicationId,
        windowId: options.windowId ?? 'win-opaque-1',
        windowGeneration: 1,
      },
    },
    stamp: options.stamp ?? {
      captureEpoch: 1,
      foregroundGeneration: 1,
      focusGeneration: 1,
      policyRevision: 1,
    },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'surface.snapshot',
      snapshotId: `snap_${options.seq ?? 1}`,
      surfaceId: 'surf_1',
      revision: options.seq ?? 1,
      source: options.source ?? 'ax.tree',
      scope: options.scope ?? 'window',
      mode: options.mode ?? 'full',
      consistency: 'non-atomic',
      captureStartMs: now - 5,
      captureEndMs: now,
      coverage: {
        status: (options.truncated ?? false) ? 'partial' : 'complete',
        truncated: options.truncated ?? false,
        missingReasons: options.missingReasons ?? [],
      },
      gate: {
        secure: 'not-declared-sensitive',
        privateState: options.privateState ?? 'normal',
        policyRevision: options.stamp?.policyRevision ?? 1,
      },
      ...(options.windowSize !== undefined
        ? {
            geometry: {
              coordinateSpace: 'window-top-left-point',
              windowSize: options.windowSize,
              observedAtMs: now,
            },
          }
        : {}),
      nodes: options.nodes,
    },
  };
}

function makeBlenderOpaqueNodes(now = Date.now()): SurfaceNode[] {
  return [
    {
      id: 'win_root',
      role: 'container',
      axRole: 'AXWindow',
      text: 'Blender (scene.blend)',
      focused: false,
      observedAtMs: now,
      bounds: { x: 0, y: 0, width: 1440, height: 900 },
      boundsObservedAtMs: now,
    },
    {
      id: 'title_dup',
      parentId: 'win_root',
      role: 'text',
      axRole: 'AXStaticText',
      text: 'Blender',
      focused: false,
      observedAtMs: now,
      bounds: { x: 640, y: 8, width: 120, height: 18 },
      boundsObservedAtMs: now,
    },
    {
      id: 'btn_close',
      parentId: 'win_root',
      role: 'other',
      axRole: 'AXButton',
      focused: false,
      observedAtMs: now,
      bounds: { x: 10, y: 8, width: 14, height: 14 },
      boundsObservedAtMs: now,
    },
  ];
}

test('locale/en.json and locale/zh.json stay in exact key parity with zero emoji and full PR 1B strings', () => {
  const enKeys = Object.keys(enLocale.ui).sort();
  const zhKeys = Object.keys(zhLocale.ui).sort();
  assert.deepEqual(enKeys, zhKeys);

  const requiredKeys = [
    'permScreenRecording',
    'opaqueDiscoveryNotice',
    'opaqueDiscoveryAddBtn',
    'opaqueDiscoveryAddedNotice',
    'opaqueDiscoveryQuickAddLabel',
    'visualOcrTitle',
    'visualOcrDesc',
    'visualAppsLabel',
    'visualAppsLimitError',
    'visualAppsForbiddenMandatoryError',
    'visualAppsForbiddenSystemUiError',
    'visualAppsForbiddenBrowserError',
    'visualRequiresWindowScopeNotice',
    'visualRequiresDenylistSecurityNotice',
    'visualRequiresScreenRecordingNotice',
    'visualAppFilteredOutNotice',
    'visualPlatformMacOnlyNotice',
    'visualOcrLanguagesLabel',
    'visualOcrLanguagesDesc',
    'ocrLang_en_US',
    'ocrLang_zh_Hans',
    'ocrLang_zh_Hant',
    'ocrLang_ja_JP',
    'ocrLang_ko_KR',
  ] as const;
  for (const key of requiredKeys) {
    assert.ok(key in enLocale.ui, `Missing key in en.json: ${key}`);
    assert.ok(key in zhLocale.ui, `Missing key in zh.json: ${key}`);
  }

  const emojiPattern = /\p{Extended_Pictographic}/u;
  for (const [lang, dict] of [
    ['en', enLocale.ui],
    ['zh', zhLocale.ui],
  ] as const) {
    for (const [k, v] of Object.entries(dict)) {
      assert.equal(typeof v, 'string');
      assert.ok(v.trim().length > 0, `Empty locale string ${lang}.${k}`);
      assert.equal(emojiPattern.test(v), false, `Unexpected emoji in ${lang}.${k}: ${v}`);
    }
  }
});

test('isOpaqueWindowDiscoveryCandidate mirrors OpaqueSurfaceClassifier and privacy gates', () => {
  const policy: CapturePolicy = {
    enabled: true,
    applicationScope: 'denylist',
    allowedApplicationIds: [],
    excludedApplicationIds: ['com.excluded.app'],
    allowBrowserContent: true,
    fieldSecurity: 'denylist',
    captureScope: 'window',
    maxTreeNodes: 48,
    maxTextCodeUnits: 4096,
    maxPending: 16,
    debounceMs: 150,
    maxWaitMs: 500,
    sampleIntervalMs: 1000,
    readTimeoutMs: 500,
    visualFallbackApplicationIds: ['com.already.enabled'],
    visualOcrLanguages: ['en-US'],
  };

  // Positive: chrome-only Blender window with titlebar duplicate text and benign missingReasons.
  const blenderObs = makeWindowSurfaceObservation({
    applicationId: 'org.blenderfoundation.blender',
    windowSize: { width: 1440, height: 900 },
    missingReasons: ['bounded-ax-tree', 'tree-role-unsupported'],
    nodes: makeBlenderOpaqueNodes(),
  });
  assert.equal(isOpaqueWindowDiscoveryCandidate(blenderObs, policy), 'org.blenderfoundation.blender');

  // Positive: Windows UIA chrome-only window also eligible.
  const c4dWinObs = makeWindowSurfaceObservation({
    applicationId: 'cinema4d.exe',
    source: 'uia.tree',
    windowSize: { width: 1280, height: 800 },
    nodes: makeBlenderOpaqueNodes(),
  });
  assert.equal(isOpaqueWindowDiscoveryCandidate(c4dWinObs, policy), 'cinema4d.exe');

  // Reject: already authorized visual fallback app (case-insensitive).
  assert.equal(
    isOpaqueWindowDiscoveryCandidate(
      makeWindowSurfaceObservation({
        applicationId: 'COM.ALREADY.ENABLED',
        windowSize: { width: 1440, height: 900 },
        nodes: makeBlenderOpaqueNodes(),
      }),
      policy,
    ),
    null,
  );

  // Reject: mandatory excluded, System UI, browsers, dedicated built-in .axOnly adapters (exact + family prefix), user excluded.
  for (const blockedApp of [
    'com.1password.1password',
    'com.apple.loginwindow',
    'com.google.Chrome',
    'com.apple.Terminal',
    'com.apple.Terminal.xpc',
    'com.microsoft.VSCode',
    'com.microsoft.VSCode.helper',
    'com.figma.Desktop.beta',
    'com.excluded.app',
  ]) {
    assert.equal(
      isOpaqueWindowDiscoveryCandidate(
        makeWindowSurfaceObservation({
          applicationId: blockedApp,
          windowSize: { width: 1440, height: 900 },
          nodes: makeBlenderOpaqueNodes(),
        }),
        policy,
      ),
      null,
      `Expected ${blockedApp} to be rejected`,
    );
  }

  // Reject: interior AXHeading in top band (not AXStaticText) must not be treated as titlebar duplicate.
  assert.equal(
    isOpaqueWindowDiscoveryCandidate(
      makeWindowSurfaceObservation({
        applicationId: 'org.blenderfoundation.blender',
        windowSize: { width: 1440, height: 900 },
        nodes: [
          makeBlenderOpaqueNodes()[0]!,
          {
            id: 'heading_top',
            parentId: 'win_root',
            role: 'text',
            axRole: 'AXHeading',
            text: 'Blender',
            focused: false,
            observedAtMs: 1_700_000_005_000,
            bounds: { x: 40, y: 12, width: 120, height: 20 },
          },
        ],
      }),
      policy,
    ),
    null,
  );

  // Reject: interior semantic node (e.g. native NSSavePanel) or focused node.
  assert.equal(
    isOpaqueWindowDiscoveryCandidate(
      makeWindowSurfaceObservation({
        applicationId: 'org.blenderfoundation.blender',
        windowSize: { width: 1440, height: 900 },
        nodes: [
          ...makeBlenderOpaqueNodes(),
          {
            id: 'interior_1',
            parentId: 'win_root',
            role: 'text',
            axRole: 'AXStaticText',
            text: 'Save As:',
            focused: false,
            observedAtMs: 1_700_000_005_000,
            bounds: { x: 40, y: 120, width: 120, height: 20 },
          },
        ],
      }),
      policy,
    ),
    null,
  );
  assert.equal(
    isOpaqueWindowDiscoveryCandidate(
      makeWindowSurfaceObservation({
        applicationId: 'org.blenderfoundation.blender',
        windowSize: { width: 1440, height: 900 },
        nodes: makeBlenderOpaqueNodes().map((n, idx) => (idx === 0 ? { ...n, focused: true } : n)),
      }),
      policy,
    ),
    null,
  );

  // Positive: real macOS Blender 5.3.1 ax.tree snapshot sets truncated:true alongside benign missingReasons.
  assert.equal(
    isOpaqueWindowDiscoveryCandidate(
      makeWindowSurfaceObservation({
        applicationId: 'org.blenderfoundation.blender',
        windowSize: { width: 1920, height: 1250 },
        truncated: true,
        missingReasons: ['bounded-ax-tree', 'tree-role-unsupported'],
        nodes: makeBlenderOpaqueNodes(),
      }),
      policy,
    ),
    'org.blenderfoundation.blender',
  );

  // Reject: security pruning, unexplained or budget truncation, small windows, vision.ocr source, privateState !== normal.
  for (const variant of [
    { missingReasons: ['tree-security-pruned'] },
    { truncated: true, missingReasons: [] },
    { truncated: true, missingReasons: ['node-budget'] },
    { truncated: true, missingReasons: ['bounded-ax-tree', 'tree-security-pruned'] },
    { truncated: true, missingReasons: ['bounded-ax-tree', 'tree-output-budget'] },
    { windowSize: { width: 180, height: 900 } },
    { windowSize: { width: 1440, height: 120 } },
    { source: 'vision.ocr' as const },
    { privateState: 'user-authorized' as const },
    { scope: 'region' as const },
    { mode: 'diff' as const },
  ]) {
    assert.equal(
      isOpaqueWindowDiscoveryCandidate(
        makeWindowSurfaceObservation({
          applicationId: 'org.blenderfoundation.blender',
          windowSize: { width: 1440, height: 900 },
          nodes: makeBlenderOpaqueNodes(),
          ...variant,
        }),
        policy,
      ),
      null,
    );
  }
});

test('HistoryService + CollectorSupervisor discover opaque apps, cap at 16, and clear on forget/stop', async (t) => {
  const tempRoot = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-opaque-disc-')));
  t.after(async () => {
    await fs.rm(tempRoot, { recursive: true, force: true });
  });

  const dataDir = path.join(tempRoot, 'data');
  const binDir = path.join(tempRoot, 'native-bin');
  await fs.mkdir(binDir, { recursive: true });
  const helperName = process.platform === 'win32' ? 'computer-history-collector.exe' : 'computer-history-collector';
  const collectorPath = path.join(binDir, helperName);
  const stubBody = 'synthetic-opaque-discovery-collector';
  await fs.writeFile(collectorPath, stubBody, { mode: 0o700 });
  await fs.writeFile(
    path.join(binDir, 'manifest.json'),
    JSON.stringify({
      version: 1,
      platform: process.platform,
      arch: process.arch,
      files: {
        [helperName]: { sha256: createHash('sha256').update(stubBody).digest('hex') },
      },
    }),
    { mode: 0o600 },
  );

  let emitSurface!: (applicationId: string, nodes?: SurfaceNode[]) => void;

  const spawn: SpawnManaged = (spec) => {
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const decoder = new FrameDecoder();
    const instanceId = spec.argv[spec.argv.indexOf('--instance-id') + 1] ?? '';
    const ownerId = spec.argv[spec.argv.indexOf('--owner-id') + 1] ?? '';
    let policyRevision = 1;
    let captureEpoch = 1;
    let fgGen = 1;
    let seq = 0;
    let finishExit!: (res: { exitCode: number | null; signal: NodeJS.Signals | null }) => void;
    const done = new Promise<{ exitCode: number | null; signal: NodeJS.Signals | null }>((resolveExit) => {
      finishExit = resolveExit;
    });
    const send = (msg: WireMessage) => stdout.write(encodeFrame(msg));
    const currentStamp = (): Stamp => ({
      captureEpoch,
      foregroundGeneration: fgGen,
      focusGeneration: fgGen,
      policyRevision,
    });

    const stdin = new Writable({
      write(chunk, _enc, cb) {
        for (const msg of decoder.push(chunk)) {
          if (msg.type === 'configure') {
            policyRevision = msg.policyRevision;
            send({
              protocolVersion: 1,
              type: 'configured',
              requestId: msg.requestId,
              ownerId,
              instanceId,
              policyRevision,
            });
          } else if (msg.type === 'control') {
            if (msg.command !== 'heartbeat') captureEpoch++;
            send({
              protocolVersion: 1,
              type: 'state',
              requestId: msg.requestId,
              instanceId,
              state: msg.command === 'stop' ? 'stopped' : msg.command === 'pause' ? 'paused' : 'running',
              stamp: currentStamp(),
              reason: msg.command === 'pause' ? 'user-paused' : '',
            });
          }
        }
        cb();
      },
    });

    queueMicrotask(() => {
      send({
        protocolVersion: 1,
        type: 'hello',
        instanceId,
        maxFrameBytes: 65536,
        capabilities: [
          'text.snapshot',
          'surface.snapshot',
          'selection.snapshot',
          'input.text',
          'input.activity',
          'menu.action',
          'ax.enablement',
          'text.marker',
          'field.denylist',
        ].map((name) => ({
          name: name as Capability['name'],
          direction: 'observe' as const,
          scope: name === 'input.activity' ? ('authorized-desktop' as const) : ('app-local' as const),
          support: 'supported' as const,
          reason: '',
        })),
      });
    });

    emitSurface = (applicationId: string, nodes?: SurfaceNode[]) => {
      fgGen++;
      const stamp = currentStamp();
      const ctxSeq = ++seq;
      const now = Date.now();
      const resolvedNodes = nodes ?? makeBlenderOpaqueNodes(now);
      send({
        protocolVersion: 1,
        type: 'observation',
        eventId: `${instanceId}:${ctxSeq}`,
        instanceId,
        seq: ctxSeq,
        eventTimeMs: now,
        monotonicMs: 1000 + ctxSeq,
        target: {
          kind: 'resolved',
          identity: {
            deviceId: 'dev_opaque',
            osSessionId: 'sess-1',
            desktopId: 'desk-1',
            processId: 4200 + fgGen,
            processStartTime: '2026-12-01T00:00:00Z',
            applicationId,
            windowId: `win_${fgGen}`,
            windowGeneration: 1,
          },
        },
        stamp,
        actor: 'unknown',
        relatedActionIds: [],
        payload: {
          kind: 'context.changed',
          reason: 'window',
        },
      });

      const surfSeq = ++seq;
      send(
        makeWindowSurfaceObservation({
          eventId: `${instanceId}:${surfSeq}`,
          seq: surfSeq,
          eventTimeMs: now,
          applicationId,
          windowSize: { width: 1440, height: 900 },
          nodes: resolvedNodes,
          stamp,
          instanceId,
          deviceId: 'dev_opaque',
          processId: 4200 + fgGen,
          windowId: `win_${fgGen}`,
        }),
      );
    };

    return {
      stdin,
      stdout,
      stderr,
      done,
      terminate() {
        stdout.end();
        stderr.end();
        finishExit({ exitCode: 0, signal: null });
      },
      async waitForExit() {
        await done;
        return true;
      },
    };
  };

  const keyProvider = new MemoryKeyProvider();
  const service = createHistoryService({
    dataRoot: dataDir,
    helperPath: collectorPath,
    deviceId: 'dev_opaque',
    keyProvider,
    spawn,
  });
  t.after(async () => {
    await service.close();
  });

  await service.initializeKey();
  await service.start({
    captureScope: 'window',
    fieldSecurity: 'denylist',
    inputActivity: false,
    menuActions: false,
  });

  let expectedSurfaces = 0;
  const emitAndWait = async (applicationId: string) => {
    expectedSurfaces += 1;
    emitSurface(applicationId);
    for (let attempt = 0; attempt < 50; attempt++) {
      const st = await service.status();
      if ((st.collector?.accepted.surface ?? 0) >= expectedSurfaces) return;
      await new Promise((r) => setTimeout(r, 5));
    }
    throw new Error(`Timed out waiting for surface #${expectedSurfaces} (${applicationId})`);
  };

  // Emit duplicate casing + built-in .axOnly adapter + 17 distinct opaque apps to verify dedup and cap=16.
  await emitAndWait('org.blenderfoundation.blender');
  await emitAndWait('ORG.BLENDERFOUNDATION.BLENDER');
  await emitAndWait('com.apple.Terminal'); // dedicated built-in .axOnly adapter must be ignored
  for (let i = 1; i <= MAX_OPAQUE_DISCOVERY_APPS + 2; i++) {
    await emitAndWait(`com.opaque.app${i}`);
  }

  const runningStatus = await service.status();
  const discovered = runningStatus.collector?.opaqueApplicationIds ?? [];
  assert.equal(discovered.length, MAX_OPAQUE_DISCOVERY_APPS);
  assert.equal(discovered[0], 'org.blenderfoundation.blender');
  assert.equal(discovered.includes('com.apple.Terminal'), false);

  // Forget must wipe in-memory opaque candidates alongside persisted records.
  await service.forget({ all: true });
  const afterForget = await service.status();
  assert.deepEqual(afterForget.collector?.opaqueApplicationIds ?? [], []);
});

test('OverviewTab and ScopeTab render Screen Recording controls, opaque discovery, and Visual OCR config in browser DOM', async (t) => {
  const repoRoot = path.resolve(import.meta.dirname, '..', '..');
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-web-visual-ocr-'));
  const entryPath = path.join(tmpDir, 'entry.ts');
  const outPath = path.join(tmpDir, 'bundle.mjs');

  const savedGlobals = new Map<string, PropertyDescriptor | undefined>();
  const openedChannels: MessageChannel[] = [];
  const setGlobal = (name: string, value: unknown) => {
    if (!savedGlobals.has(name)) {
      savedGlobals.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
    }
    Object.defineProperty(globalThis, name, {
      value,
      configurable: true,
      writable: true,
    });
  };

  let dom: JSDOM | null = null;
  let root: ReturnType<typeof CreateRootFn> | null = null;
  let actFn: ((cb: () => void | Promise<void>) => Promise<void>) | null = null;

  t.after(async () => {
    if (root && actFn) {
      await actFn(async () => {
        root!.unmount();
      });
    }
    for (const ch of openedChannels) {
      ch.port1.close();
      ch.port2.close();
    }
    dom?.window.close();
    for (const [name, desc] of savedGlobals) {
      if (desc) {
        Object.defineProperty(globalThis, name, desc);
      } else {
        delete (globalThis as Record<string, unknown>)[name];
      }
    }
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  await fs.writeFile(
    entryPath,
    [
      `export * as React from 'react';`,
      `export { act } from 'react';`,
      `export { createRoot } from 'react-dom/client';`,
      `export { OverviewTab } from ${JSON.stringify(path.join(repoRoot, 'src/web/tabs/overview-tab.tsx'))};`,
      `export { ScopeTab } from ${JSON.stringify(path.join(repoRoot, 'src/web/tabs/scope-tab.tsx'))};`,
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
  setGlobal('HTMLButtonElement', dom.window.HTMLButtonElement);
  setGlobal('HTMLInputElement', dom.window.HTMLInputElement);
  setGlobal('HTMLTextAreaElement', dom.window.HTMLTextAreaElement);
  setGlobal('Node', dom.window.Node);
  setGlobal('Element', dom.window.Element);
  setGlobal('Event', dom.window.Event);
  setGlobal('MouseEvent', dom.window.MouseEvent);
  (dom.window as unknown as Record<string, unknown>).PointerEvent = dom.window.MouseEvent;
  setGlobal('PointerEvent', dom.window.MouseEvent);
  setGlobal('KeyboardEvent', dom.window.KeyboardEvent);
  setGlobal('getComputedStyle', dom.window.getComputedStyle);
  setGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0));
  setGlobal('cancelAnimationFrame', (id: number) => clearTimeout(id));

  const mod = (await import(pathToFileURL(outPath).href)) as {
    React: typeof React;
    act: (cb: () => void | Promise<void>) => Promise<void>;
    createRoot: typeof CreateRootFn;
    OverviewTab: React.ComponentType<Record<string, unknown>>;
    ScopeTab: React.ComponentType<Record<string, unknown>>;
    createTranslator: typeof import('../../src/web/i18n.ts').createTranslator;
  };
  actFn = mod.act;

  const container = dom.window.document.getElementById('root')!;
  root = mod.createRoot(container);
  const tEn = mod.createTranslator('en');
  const noop = () => {};

  const baseStatus: ServiceStatus = {
    state: 'running',
    reason: '',
    platform: 'darwin',
    deviceId: 'dev-1',
    dataRoot: '/tmp/chmcp-test',
    activeScope: {
      ...defaultCaptureStartOptions('darwin'),
      visualFallbackApplicationIds: ['org.blenderfoundation.blender'],
    },
    mandatoryExcludedApplicationIds: [],
    storage: null,
    collector: {
      state: 'running',
      reason: '',
      instanceId: 'inst-1',
      received: 2,
      dropped: 0,
      pending: 0,
      accepted: {
        text: 0,
        surface: 1,
        selection: 0,
        inputText: 0,
        activity: 0,
        menu: 0,
        gaps: 0,
        gapsDiscarded: 0,
        gapsException: 0,
      },
      lastGapReason: null,
      lastGapDiagnostic: null,
      lastExceptionReason: null,
      lastExceptionDiagnostic: null,
      captureDiagnostics: null,
      opaqueApplicationIds: ['net.maxon.cinema4d'],
    },
    adapters: [],
  };

  const permissionsNotGranted: PermissionStatus = {
    platform: 'darwin',
    accessibility: 'granted',
    inputMonitoring: 'granted',
    screenRecording: 'not-granted',
    desktopStatus: 'unlocked',
    desktopReason: 'ready',
    checkedAtMs: 1_700_000_000_000,
  };

  const triggeredActions: string[] = [];
  const addedApps: string[] = [];
  let dismissed = false;

  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: baseStatus,
        permissions: permissionsNotGranted,
        dataRoot: '/tmp/chmcp-test',
        busy: false,
        initializingKey: false,
        initProgress: null,
        t: tEn,
        onInitKey: noop,
        onStart: noop,
        onPause: noop,
        onResume: noop,
        onStop: noop,
        onReloadCollector: noop,
        onRecheckPermissions: noop,
        onPermissionAction: (action: string) => triggeredActions.push(action),
        pendingOpaqueApps: ['net.maxon.cinema4d'],
        onAddVisualFallbackApp: (id: string) => addedApps.push(id),
        onDismissOpaqueApps: () => {
          dismissed = true;
        },
      }),
    );
  });

  // 1. OverviewTab renders Screen Recording badge + warn tone when visual apps configured + buttons + discovery banner.
  assert.ok(container.textContent?.includes('Screen Recording'));
  const discoveryBanner = container.querySelector('[data-testid="opaque-discovery-banner"]');
  assert.ok(discoveryBanner);
  assert.ok(discoveryBanner.textContent?.includes('net.maxon.cinema4d'));

  const buttons = Array.from(container.querySelectorAll('button'));
  const reqScreenBtn = buttons.find((b) => b.textContent?.includes('Screen Recording: Request Access'));
  const openScreenBtn = buttons.find((b) => b.textContent?.includes('Screen Recording: Open System Settings'));
  const addOpaqueBtn = buttons.find((b) => b.textContent?.includes('net.maxon.cinema4d'));
  const dismissBtn = buttons.find((b) => b.textContent?.trim() === 'Dismiss');
  assert.ok(reqScreenBtn && openScreenBtn && addOpaqueBtn && dismissBtn);

  await mod.act(async () => {
    reqScreenBtn.click();
    openScreenBtn.click();
    addOpaqueBtn.click();
    dismissBtn.click();
  });
  assert.deepEqual(triggeredActions, ['request-screen-recording', 'open-screen-recording']);
  assert.deepEqual(addedApps, ['net.maxon.cinema4d']);
  assert.equal(dismissed, true);

  // 1b. Windows OverviewTab must render 'idle' (not 'warn') for not-applicable screenRecording even with configured visual apps.
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: { ...baseStatus, platform: 'win32' },
        permissions: {
          ...permissionsNotGranted,
          platform: 'win32',
          accessibility: 'not-applicable',
          inputMonitoring: 'not-applicable',
          screenRecording: 'not-applicable',
        },
        dataRoot: '/tmp/chmcp-test',
        busy: false,
        initializingKey: false,
        initProgress: null,
        t: tEn,
        onInitKey: noop,
        onStart: noop,
        onPause: noop,
        onResume: noop,
        onStop: noop,
        onReloadCollector: noop,
        onRecheckPermissions: noop,
        onPermissionAction: noop,
      }),
    );
  });
  const screenDt = Array.from(container.querySelectorAll('dt')).find((el) => el.textContent === 'Screen Recording');
  const screenDot = screenDt?.nextElementSibling?.querySelector('.chmcp-dot');
  assert.equal(screenDot?.getAttribute('data-tone'), 'idle');

  // 2. ScopeTab renders Visual OCR card, quick-add pill, prerequisite warnings, forbidden validation, and 1..4 OCR language limits.
  let draft: NormalizedCaptureStartOptions = {
    ...defaultCaptureStartOptions('darwin'),
    captureScope: 'focused',
    fieldSecurity: 'strict',
    applicationScope: 'allowlist',
    allowedApplicationIds: ['com.example.allowed'],
    visualFallbackApplicationIds: ['org.blenderfoundation.blender'],
    visualOcrLanguages: ['en-US'],
  };

  const renderScope = async () => {
    await mod.act(async () => {
      root!.render(
        mod.React.createElement(mod.ScopeTab, {
          status: baseStatus,
          permissions: permissionsNotGranted,
          draft,
          busy: false,
          t: tEn,
          onChangeDraft: (next: NormalizedCaptureStartOptions) => {
            draft = next;
          },
          onApplyStart: noop,
        }),
      );
    });
  };
  await renderScope();

  const visualCard = container.querySelector('[data-testid="visual-ocr-card"]');
  assert.ok(visualCard);
  assert.ok(visualCard.textContent?.includes('Visual OCR Fallback (Layer 1)'));
  assert.ok(visualCard.textContent?.includes('Surface depth to be set to Active window'));
  assert.ok(visualCard.textContent?.includes('Field security mode is set to Strict'));
  assert.ok(visualCard.textContent?.includes('macOS Screen Recording permission is not granted yet'));
  assert.ok(visualCard.textContent?.includes('org.blenderfoundation.blender'));

  // Quick-add pill for discovered net.maxon.cinema4d appends to visualFallbackApplicationIds and allowlist.
  const quickAddBtn = Array.from(visualCard.querySelectorAll('button')).find((b) =>
    b.textContent?.includes('net.maxon.cinema4d'),
  );
  assert.ok(quickAddBtn);
  await mod.act(async () => {
    quickAddBtn.click();
  });
  assert.deepEqual(draft.visualFallbackApplicationIds, ['org.blenderfoundation.blender', 'net.maxon.cinema4d']);
  assert.ok(draft.allowedApplicationIds.includes('net.maxon.cinema4d'));

  // Sole selected OCR language (en-US) checkbox is disabled so selection cannot become empty.
  const enCheckbox = visualCard.querySelector('[role="checkbox"][aria-checked="true"]') as HTMLElement | null;
  assert.ok(enCheckbox);
  assert.equal(enCheckbox.getAttribute('aria-disabled'), 'true');

  // Selecting zh-Hans keeps canonical ordering ['en-US', 'zh-Hans'].
  await renderScope();
  const uncheckedBoxes = Array.from(visualCard.querySelectorAll('[role="checkbox"][aria-checked="false"]')) as HTMLElement[];
  assert.equal(uncheckedBoxes.length, 4);
  await mod.act(async () => {
    uncheckedBoxes[0]!.click();
  });
  assert.deepEqual(draft.visualOcrLanguages, ['en-US', 'zh-Hans']);

  // When 4 languages are selected, the 5th unchecked checkbox becomes disabled.
  draft = {
    ...draft,
    visualOcrLanguages: ['en-US', 'zh-Hans', 'zh-Hant', 'ja-JP'],
  };
  await renderScope();
  const fifthBox = visualCard.querySelector('[role="checkbox"][aria-checked="false"]') as HTMLElement | null;
  assert.ok(fifthBox);
  assert.equal(fifthBox.getAttribute('aria-disabled'), 'true');

  // Forbidden bundle IDs in Visual OCR textarea show explicit errors and disable submit.
  await renderScope();
  const visualTextarea = visualCard.querySelector('textarea') as HTMLTextAreaElement | null;
  assert.ok(visualTextarea);
  const nativeValueSetter = Object.getOwnPropertyDescriptor(
    dom.window.HTMLTextAreaElement.prototype,
    'value',
  )!.set!;
  for (const [badId, expectedSnippet] of [
    ['com.1password.1password', 'Mandatory excluded app cannot use Visual OCR'],
    ['com.apple.loginwindow', 'System UI process cannot use Visual OCR'],
    ['com.google.Chrome', 'Browser app cannot use Visual OCR'],
  ] as const) {
    await mod.act(async () => {
      nativeValueSetter.call(visualTextarea, badId);
      visualTextarea.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
      visualTextarea.dispatchEvent(new dom.window.Event('change', { bubbles: true }));
    });
    const alertEl = visualCard.querySelector('[role="alert"]');
    assert.ok(alertEl?.textContent?.includes(expectedSnippet), `Expected error for ${badId}`);
    const submitBtn = container.querySelector('button.chmcp-btn[data-variant="primary"]') as HTMLButtonElement | null;
    assert.equal(submitBtn?.disabled, true);
  }

  // Quick-add in allowlist mode refuses to exceed 64 allowedApplicationIds.
  draft = {
    ...defaultCaptureStartOptions('darwin'),
    applicationScope: 'allowlist',
    allowedApplicationIds: Array.from({ length: 64 }, (_, i) => `com.allowed.app${i}`),
    visualFallbackApplicationIds: [],
    visualOcrLanguages: ['en-US'],
  };
  await renderScope();
  const limitCard = container.querySelector('[data-testid="visual-ocr-card"]')!;
  const blockedQuickAdd = Array.from(limitCard.querySelectorAll('button')).find((b) =>
    b.textContent?.includes('net.maxon.cinema4d'),
  );
  assert.ok(blockedQuickAdd);
  await mod.act(async () => {
    blockedQuickAdd.click();
  });
  assert.equal(draft.allowedApplicationIds.length, 64);
  assert.equal(draft.visualFallbackApplicationIds.length, 0);
  assert.ok(container.textContent?.includes('At most 64 bundle IDs are allowed.'));
});
