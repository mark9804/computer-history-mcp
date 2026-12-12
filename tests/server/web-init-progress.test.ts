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
import enLocale from '../../locale/en.json' with { type: 'json' };
import zhLocale from '../../locale/zh.json' with { type: 'json' };
import { createHistoryService } from '../../src/host/service/history-service.ts';
import { startHttpServer } from '../../src/server/http-server.ts';
import type { PermissionStatus, ServiceStatus, StorageInitProgress } from '../../src/shared/api-types.ts';
import { MemoryKeyProvider } from '../../src/storage/index.ts';
import { computeInitProgressView, INITIAL_KEY_PROGRESS } from '../../src/web/init-progress.ts';

function makeUninitStatus(progress?: StorageInitProgress | null): ServiceStatus {
  return {
    state: 'not-initialized',
    reason: '',
    platform: 'darwin',
    deviceId: 'dev-1',
    dataRoot: '/tmp/chmcp-test',
    activeScope: null,
    mandatoryExcludedApplicationIds: [],
    storage: null,
    ...(progress !== undefined ? { storageInitProgress: progress } : {}),
    collector: null,
    adapters: [],
  };
}

function makePermissions(): PermissionStatus {
  return {
    platform: 'darwin',
    accessibility: 'granted',
    inputMonitoring: 'granted',
    screenRecording: 'granted',
    desktopStatus: 'unlocked',
    desktopReason: 'ready',
    checkedAtMs: 1_700_000_000_000,
  };
}

test('computeInitProgressView handles every initialization phase and boundary value', () => {
  assert.deepEqual(computeInitProgressView(null), {
    phase: 'key',
    indeterminate: true,
    percent: null,
  });
  assert.deepEqual(computeInitProgressView(INITIAL_KEY_PROGRESS), {
    phase: 'key',
    indeterminate: true,
    percent: null,
  });
  assert.deepEqual(
    computeInitProgressView({
      phase: 'scanning',
      segmentsLoaded: 0,
      segmentsTotal: 12,
      bytesLoaded: 0,
      bytesTotal: 0,
    }),
    { phase: 'scanning', indeterminate: true, percent: null },
  );
  assert.deepEqual(
    computeInitProgressView({
      phase: 'loading',
      segmentsLoaded: 3,
      segmentsTotal: 10,
      bytesLoaded: 25 * 1024 * 1024,
      bytesTotal: 100 * 1024 * 1024,
    }),
    { phase: 'loading', indeterminate: false, percent: 25 },
  );
  // Segment-weighted fallback when bytesTotal is 0.
  assert.deepEqual(
    computeInitProgressView({
      phase: 'loading',
      segmentsLoaded: 2,
      segmentsTotal: 4,
      bytesLoaded: 0,
      bytesTotal: 0,
    }),
    { phase: 'loading', indeterminate: false, percent: 50 },
  );
  // Clamping out-of-range ratios and zero-total fallback.
  assert.deepEqual(
    computeInitProgressView({
      phase: 'loading',
      segmentsLoaded: 5,
      segmentsTotal: 4,
      bytesLoaded: 200,
      bytesTotal: 100,
    }),
    { phase: 'loading', indeterminate: false, percent: 100 },
  );
  assert.deepEqual(
    computeInitProgressView({
      phase: 'loading',
      segmentsLoaded: 0,
      segmentsTotal: 0,
      bytesLoaded: 0,
      bytesTotal: 0,
    }),
    { phase: 'loading', indeterminate: true, percent: null },
  );
  assert.deepEqual(
    computeInitProgressView({
      phase: 'evicting',
      segmentsLoaded: 10,
      segmentsTotal: 10,
      bytesLoaded: 40_000_000,
      bytesTotal: 40_000_000,
    }),
    { phase: 'evicting', indeterminate: false, percent: 100 },
  );
});

test('en and zh locales have identical UI keys including storage init progress labels', () => {
  const enKeys = Object.keys(enLocale.ui).sort();
  const zhKeys = Object.keys(zhLocale.ui).sort();
  assert.deepEqual(zhKeys, enKeys);
  for (const key of [
    'initializingKey',
    'initProgressAria',
    'initPhase_key',
    'initPhase_scanning',
    'initPhase_loading',
    'initPhase_evicting',
    'initSegmentsUnit',
    'lastRecoveryLabel',
    'recoveryAction_truncated_tail',
    'recoveryAction_removed_short_tail',
  ] as const) {
    assert.ok(enLocale.ui[key].length > 0);
    assert.ok(zhLocale.ui[key].length > 0);
  }
});

test('GET /api/status?permissions=0 serves live storageInitProgress while POST /api/key/init is in flight', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-http-init-prog-'));
  t.after(async () => {
    await fs.rm(dir, { recursive: true, force: true });
  });

  const backing = new MemoryKeyProvider();
  const keyBytes = await backing.getOrCreateKey();

  let enteredKey!: () => void;
  const keyStarted = new Promise<void>((resolve) => {
    enteredKey = resolve;
  });
  let releaseKey!: () => void;
  const keyGate = new Promise<void>((resolve) => {
    releaseKey = resolve;
  });

  const service = createHistoryService({
    dataRoot: dir,
    deviceId: 'dev-http-prog',
    keyProvider: {
      getOrCreateKey: async () => {
        enteredKey();
        await keyGate;
        return Buffer.from(keyBytes);
      },
      readKey: async () => Buffer.from(keyBytes),
      deleteKey: async () => {},
    },
  });
  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service,
    webDistDir: path.join(dir, 'nonexistent-web'),
  });
  t.after(async () => {
    await srv.close();
    await service.close();
  });

  const headers = {
    Authorization: `Bearer ${srv.adminToken}`,
    Accept: 'application/json',
    'Content-Type': 'application/json',
  };

  const initFetch = fetch(`${srv.baseUrl}/api/key/init`, {
    method: 'POST',
    headers,
    body: '{}',
  });
  await keyStarted;

  const statusRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, {
    method: 'GET',
    headers: { Authorization: `Bearer ${srv.adminToken}`, Accept: 'application/json' },
  });
  assert.equal(statusRes.status, 200);
  const statusJson = (await statusRes.json()) as { status: ServiceStatus };
  assert.equal(statusJson.status.state, 'not-initialized');
  assert.deepEqual(statusJson.status.storageInitProgress, {
    phase: 'key',
    segmentsLoaded: 0,
    segmentsTotal: 0,
    bytesLoaded: 0,
    bytesTotal: 0,
  });

  releaseKey();
  const initRes = await initFetch;
  assert.equal(initRes.status, 200);
  const initJson = (await initRes.json()) as ServiceStatus;
  assert.equal(initJson.state, 'stopped');
  assert.equal(initJson.storageInitProgress, undefined);
});

test('OverviewTab renders accessible progress bar while initializing and reflects server storageInitProgress', async (t) => {
  const repoRoot = process.cwd();
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-init-progress-ui-'));
  const entryPath = path.join(tmpDir, 'entry.ts');
  const outPath = path.join(tmpDir, 'overview-tab.mjs');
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
  setGlobal('Node', dom.window.Node);
  setGlobal('Element', dom.window.Element);
  setGlobal('Event', dom.window.Event);
  setGlobal('MouseEvent', dom.window.MouseEvent);
  setGlobal('KeyboardEvent', dom.window.KeyboardEvent);
  setGlobal('getComputedStyle', dom.window.getComputedStyle);
  setGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0));
  setGlobal('cancelAnimationFrame', (id: number) => clearTimeout(id));

  const mod = (await import(pathToFileURL(outPath).href)) as {
    React: typeof React;
    act: (cb: () => void | Promise<void>) => Promise<void>;
    createRoot: typeof CreateRootFn;
    OverviewTab: React.ComponentType<Record<string, unknown>>;
    createTranslator: typeof import('../../src/web/i18n.ts').createTranslator;
  };
  actFn = mod.act;

  const container = dom.window.document.getElementById('root')!;
  root = mod.createRoot(container);

  const noop = () => {};
  const tEn = mod.createTranslator('en');

  // Idle uninitialized state: no progress bar, button enabled.
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: makeUninitStatus(),
        permissions: makePermissions(),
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
  assert.equal(container.querySelector('[role="progressbar"]'), null);
  const initBtn = container.querySelector('button.chmcp-btn[data-variant="primary"]') as HTMLButtonElement | null;
  assert.ok(initBtn);
  assert.equal(initBtn.disabled, false);
  assert.equal(initBtn.textContent, 'Initialize Encryption Key');

  // Loading phase with determinate progress: shows percentage, segment count, and byte readout.
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: makeUninitStatus(),
        permissions: makePermissions(),
        dataRoot: '/tmp/chmcp-test',
        busy: true,
        initializingKey: true,
        initProgress: {
          phase: 'loading',
          segmentsLoaded: 4,
          segmentsTotal: 8,
          bytesLoaded: 16 * 1024 * 1024,
          bytesTotal: 32 * 1024 * 1024,
        },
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
  const bar = container.querySelector('[role="progressbar"]');
  assert.ok(bar);
  assert.equal(bar.getAttribute('aria-valuenow'), '50');
  assert.ok(container.textContent?.includes('50%'));
  assert.ok(container.textContent?.includes('4 / 8 segments'));
  assert.ok(container.textContent?.includes('16.00 MiB / 32.00 MiB'));
  const busyBtn = container.querySelector('button.chmcp-btn[data-variant="primary"]') as HTMLButtonElement | null;
  assert.equal(busyBtn?.disabled, true);
  assert.equal(busyBtn?.textContent, 'Initializing...');

  // Another client initializing (server status.storageInitProgress populated while local initializingKey=false).
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: makeUninitStatus({
          phase: 'scanning',
          segmentsLoaded: 0,
          segmentsTotal: 12,
          bytesLoaded: 0,
          bytesTotal: 0,
        }),
        permissions: makePermissions(),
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
  const scanBar = container.querySelector('[role="progressbar"]');
  assert.ok(scanBar);
  assert.equal(scanBar.getAttribute('aria-valuenow'), null);
  assert.ok(scanBar.querySelector('.chmcp-progress-fill--indeterminate'));
  const otherClientBtn = container.querySelector('button.chmcp-btn[data-variant="primary"]') as HTMLButtonElement | null;
  assert.equal(otherClientBtn?.disabled, true);

  // Storage card renders lastRecovery row only when crash tail-healing occurred.
  const baseStorage = {
    state: 'open' as const,
    storeId: 'store-1',
    generation: 0,
    segments: 220,
    records: 170_000,
    bytes: 900 * 1024 * 1024,
    retentionMs: 14 * 24 * 3_600_000,
    maxBytes: 16 * 1024 * 1024 * 1024,
    forgetBeforeMs: 0,
    retainedTimeRange: { fromTimeMs: 1_700_000_000_000, toTimeMs: 1_700_000_100_000 },
    counts: {
      text: 100,
      surface: 100,
      selection: 0,
      inputText: 0,
      activity: 0,
      menu: 0,
      context: 0,
      gap: 0,
      gapDiscarded: 0,
      gapException: 0,
    },
  };
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: { ...makeUninitStatus(), state: 'stopped', storage: baseStorage },
        permissions: makePermissions(),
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
  assert.equal(container.textContent?.includes('Last crash recovery'), false);

  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.OverviewTab, {
        status: {
          ...makeUninitStatus(),
          state: 'stopped',
          storage: {
            ...baseStorage,
            lastRecovery: {
              segmentSeq: 220,
              action: 'truncated-tail',
              originalBytes: 4096,
              healedBytes: 3684,
              droppedBytes: 412,
              recoveredAtMs: 1_700_000_100_000,
            },
          },
        },
        permissions: makePermissions(),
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
  assert.ok(container.textContent?.includes('Last crash recovery'));
  assert.ok(container.textContent?.includes('seg #220'));
  assert.ok(container.textContent?.includes('truncated incomplete tail frame'));
  assert.ok(container.textContent?.includes('-412 B'));
});
