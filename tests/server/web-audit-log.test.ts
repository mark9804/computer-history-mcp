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
import type {
  AuditEvent,
  AuditQuery,
  AuditQueryResult,
  ClientLease,
} from '../../src/shared/api-types.ts';
import {
  auditToneOf,
  buildAuditQueryFromFilters,
  createDefaultAuditQuery,
  DEFAULT_EXCLUDED_RPC_METHODS,
  formatAuditOperation,
  isDefaultChatterExcluded,
  summarizeAuditEvent,
} from '../../src/web/audit-format.ts';
import { shouldAutoRefreshAudit } from '../../src/web/auto-refresh.ts';

const EMOJI_RE = /\p{Extended_Pictographic}/u;

test('locale/en.json and locale/zh.json keep exact key parity, zero emoji, and all PR 2 audit keys', () => {
  const enKeys = Object.keys(enLocale.ui).sort();
  const zhKeys = Object.keys(zhLocale.ui).sort();
  assert.deepEqual(zhKeys, enKeys);

  for (const key of [
    'tabAudit',
    'viewLeaseAuditBtn',
    'auditConfigTitle',
    'auditLevel_verbose',
    'auditLevel_info',
    'auditLevel_warning',
    'auditLevel_error',
    'auditClearBtn',
    'auditConfirmClearBtn',
    'auditHideChatterLabel',
    'auditDetailReferencedIds',
    'auditReferencedNotFoundNotice',
  ] as const) {
    assert.ok(enLocale.ui[key].length > 0, `en.ui.${key} must be non-empty`);
    assert.ok(zhLocale.ui[key].length > 0, `zh.ui.${key} must be non-empty`);
  }

  for (const [lang, dict] of [
    ['en', enLocale.ui],
    ['zh', zhLocale.ui],
  ] as const) {
    for (const [k, v] of Object.entries(dict)) {
      assert.equal(EMOJI_RE.test(v), false, `${lang}.ui.${k} must not contain emoji`);
    }
  }
});

test('audit-format and shouldAutoRefreshAudit produce accurate queries, tones, and summaries', () => {
  const defaultQuery = createDefaultAuditQuery();
  assert.deepEqual(defaultQuery.excludeRpcMethods, [...DEFAULT_EXCLUDED_RPC_METHODS]);
  assert.equal(isDefaultChatterExcluded(defaultQuery.excludeRpcMethods), true);
  assert.equal(isDefaultChatterExcluded(undefined), false);
  assert.equal(isDefaultChatterExcluded(['ping']), false);

  const builtFiltered = buildAuditQueryFromFilters({
    category: 'mcp',
    minLevel: 'warning',
    outcome: 'forbidden',
    leaseId: ' lease_1 ',
    text: ' history_pause ',
    hideChatter: false,
  });
  assert.deepEqual(builtFiltered, {
    category: 'mcp',
    minLevel: 'warning',
    outcome: 'forbidden',
    leaseId: 'lease_1',
    text: 'history_pause',
    limit: 50,
    order: 'desc',
  });
  assert.equal('excludeRpcMethods' in builtFiltered, false);

  const builtChatterHidden = buildAuditQueryFromFilters({
    category: 'all',
    minLevel: 'all',
    outcome: 'all',
    leaseId: '',
    text: '',
    hideChatter: true,
  });
  assert.deepEqual(builtChatterHidden.excludeRpcMethods, [...DEFAULT_EXCLUDED_RPC_METHODS]);
  assert.equal('minLevel' in builtChatterHidden, false);
  assert.equal('leaseId' in builtChatterHidden, false);

  assert.equal(shouldAutoRefreshAudit({ tab: 'audit', cursorDepth: 1, inspectorOpen: false }), true);
  assert.equal(shouldAutoRefreshAudit({ tab: 'audit', cursorDepth: 2, inspectorOpen: false }), false);
  assert.equal(shouldAutoRefreshAudit({ tab: 'audit', cursorDepth: 1, inspectorOpen: true }), false);
  assert.equal(shouldAutoRefreshAudit({ tab: 'mcp', cursorDepth: 1, inspectorOpen: false }), false);

  const searchEvent: AuditEvent = {
    id: 'aud_1700000001000_1',
    seq: 1,
    timeMs: 1_700_000_001_000,
    level: 'info',
    category: 'mcp',
    action: 'mcp.tool-call',
    outcome: 'ok',
    actor: { kind: 'lease', leaseId: 'lease_1', label: 'antigravity', scopes: ['read'], leaseStatus: 'active' },
    mcp: {
      rpcMethod: 'tools/call',
      toolName: 'history_search',
      arguments: { applicationId: 'com.example.notes', limit: 10 },
      durationMs: 12,
      responseBytes: 2048,
      resultSummary: { returnedCount: 3, hasMore: true, truncated: false },
      referencedIds: ['evt_1', 'evt_2', 'evt_3'],
      referencedIdsTotal: 3,
    },
  };
  assert.equal(auditToneOf(searchEvent), 'ok');
  assert.equal(formatAuditOperation(searchEvent), 'history_search');
  assert.ok(summarizeAuditEvent(searchEvent).includes('applicationId=com.example.notes'));
  assert.ok(summarizeAuditEvent(searchEvent).includes('3 records, hasMore'));

  const chatEvent: AuditEvent = {
    id: 'aud_1700000002000_2',
    seq: 2,
    timeMs: 1_700_000_002_000,
    level: 'info',
    category: 'mcp',
    action: 'mcp.tool-call',
    outcome: 'ok',
    actor: { kind: 'lease', leaseId: 'lease_1', label: 'antigravity', scopes: ['read'], leaseStatus: 'active' },
    mcp: {
      rpcMethod: 'tools/call',
      toolName: 'history_chat_stream',
      arguments: { applicationId: 'com.tencent.xinWeChat' },
      durationMs: 24,
      responseBytes: 4096,
      resultSummary: { sessionsReconstructed: 1, messagesReturned: 15, draftsReturned: 1 },
      referencedIds: ['evt_chat_1'],
      referencedIdsTotal: 1,
    },
  };
  assert.ok(summarizeAuditEvent(chatEvent).includes('1 sessions, 15 msgs, 1 drafts'));

  const initEvent: AuditEvent = {
    id: 'aud_1700000003000_3',
    seq: 3,
    timeMs: 1_700_000_003_000,
    level: 'info',
    category: 'mcp',
    action: 'mcp.initialize',
    outcome: 'ok',
    actor: { kind: 'lease', leaseId: 'lease_1', label: 'antigravity', scopes: ['read'], leaseStatus: 'active' },
    mcp: {
      rpcMethod: 'initialize',
      clientInfo: { name: 'antigravity-ide', version: '2.0' },
      protocolVersion: '2025-03-26',
      durationMs: 1,
      responseBytes: 300,
    },
  };
  assert.equal(formatAuditOperation(initEvent), 'initialize');
  assert.equal(summarizeAuditEvent(initEvent), 'client=antigravity-ide 2.0, protocol=2025-03-26');

  const deniedEvent: AuditEvent = {
    id: 'aud_1700000004000_4',
    seq: 4,
    timeMs: 1_700_000_004_000,
    level: 'warning',
    category: 'mcp',
    action: 'mcp.scope-denied',
    outcome: 'forbidden',
    actor: { kind: 'lease', leaseId: 'lease_1', label: 'antigravity', scopes: ['read'], leaseStatus: 'active' },
    mcp: {
      rpcMethod: 'tools/call',
      toolName: 'history_pause',
      durationMs: 1,
      responseBytes: 120,
      errorCode: -32003,
      errorMessage: 'Forbidden: missing pause scope',
    },
  };
  assert.equal(auditToneOf(deniedEvent), 'warn');
  assert.equal(formatAuditOperation(deniedEvent), 'mcp.scope-denied (history_pause)');
  assert.equal(summarizeAuditEvent(deniedEvent), '[-32003] Forbidden: missing pause scope');

  const permEvent: AuditEvent = {
    id: 'aud_1700000005000_5',
    seq: 5,
    timeMs: 1_700_000_005_000,
    level: 'warning',
    category: 'permission',
    action: 'permission.changed',
    outcome: 'ok',
    actor: { kind: 'system' },
    detail: { field: 'inputMonitoring', previous: 'granted', current: 'not-granted' },
  };
  assert.equal(auditToneOf(permEvent), 'warn');
  assert.equal(summarizeAuditEvent(permEvent), 'inputMonitoring: granted -> not-granted');

  const faultEvent: AuditEvent = {
    id: 'aud_1700000006000_6',
    seq: 6,
    timeMs: 1_700_000_006_000,
    level: 'error',
    category: 'permission',
    action: 'collector.fault',
    outcome: 'error',
    actor: { kind: 'system' },
    detail: { reason: 'worker-exit-unconfirmed' },
  };
  assert.equal(auditToneOf(faultEvent), 'danger');
  assert.equal(summarizeAuditEvent(faultEvent), 'reason=worker-exit-unconfirmed');

  // Verify formatBriefArgs handles nested objects and arrays cleanly (never '[object Object]').
  const nestedArgsEvent: AuditEvent = {
    ...searchEvent,
    mcp: {
      ...searchEvent.mcp!,
      arguments: { applicationId: 'com.example.notes', text: { query: 'abc' }, kind: ['text', 'surface'] },
    },
  };
  const nestedSummary = summarizeAuditEvent(nestedArgsEvent);
  assert.equal(nestedSummary.includes('[object Object]'), false);
  assert.ok(nestedSummary.includes('kind=text,surface'));
  assert.ok(nestedSummary.includes('text={"query":"abc"}'));
});

test('McpTab and AuditTab JSDOM interactions: lease audit jump, logLevel, clear confirmation, chatter filter, and referencedIds click', async (t) => {
  const repoRoot = path.resolve(import.meta.dirname, '..', '..');
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'chmcp-web-audit-'));
  const entryPath = path.join(tmpDir, 'entry.tsx');
  const outPath = path.join(tmpDir, 'bundle.mjs');

  const savedGlobals = new Map<string, PropertyDescriptor | undefined>();
  const openedChannels: MessageChannel[] = [];
  const setGlobal = (name: string, value: unknown) => {
    if (!savedGlobals.has(name)) {
      savedGlobals.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
    }
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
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
      `export { McpTab } from ${JSON.stringify(path.join(repoRoot, 'src/web/tabs/mcp-tab.tsx'))};`,
      `export { AuditTab } from ${JSON.stringify(path.join(repoRoot, 'src/web/tabs/audit-tab.tsx'))};`,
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
  setGlobal('HTMLSelectElement', dom.window.HTMLSelectElement);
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
    McpTab: React.ComponentType<Record<string, unknown>>;
    AuditTab: React.ComponentType<Record<string, unknown>>;
    createTranslator: typeof import('../../src/web/i18n.ts').createTranslator;
  };
  actFn = mod.act;

  const container = dom.window.document.getElementById('root')!;
  root = mod.createRoot(container);
  const tEn = mod.createTranslator('en');
  const noop = () => {};

  const now = Date.now();
  const sampleLeases: ClientLease[] = [
    {
      id: 'lease_active_1',
      label: 'antigravity-main',
      scopes: ['read'],
      createdAtMs: now - 10_000,
      expiresAtMs: now + 60_000,
      revokedAtMs: null,
      lastUsedAtMs: now - 1000,
    },
    {
      id: 'lease_revoked_2',
      label: 'old-cursor',
      scopes: ['read'],
      createdAtMs: now - 20_000,
      expiresAtMs: null,
      revokedAtMs: now - 5_000,
      lastUsedAtMs: null,
    },
  ];

  // 1. McpTab renders "View Logs" on both active and revoked leases and triggers onViewAuditForLease.
  const jumpedLeases: string[] = [];
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.McpTab, {
        leases: sampleLeases,
        createdToken: null,
        onDismissCreated: noop,
        onCreateLease: noop,
        onRevokeLease: noop,
        onViewAuditForLease: (id: string) => jumpedLeases.push(id),
        onNotify: noop,
        busy: false,
        t: tEn,
      }),
    );
  });

  const viewLogButtons = Array.from(container.querySelectorAll('button')).filter(
    (b) => b.textContent?.trim() === 'View Logs',
  );
  assert.equal(viewLogButtons.length, 2);
  await mod.act(async () => {
    viewLogButtons[0]!.click();
    viewLogButtons[1]!.click();
  });
  assert.deepEqual(jumpedLeases, ['lease_active_1', 'lease_revoked_2']);

  // 2. AuditTab renders config card, logLevel ChoiceCards, two-step clear, filters, detail card, and referencedIds jump.
  const sampleEvents: AuditEvent[] = [
    {
      id: 'aud_1700000010000_10',
      seq: 10,
      timeMs: 1_700_000_010_000,
      level: 'info',
      category: 'mcp',
      action: 'mcp.tool-call',
      outcome: 'ok',
      actor: {
        kind: 'lease',
        leaseId: 'lease_active_1',
        label: 'antigravity-main',
        scopes: ['read'],
        leaseStatus: 'active',
      },
      mcp: {
        rpcMethod: 'tools/call',
        toolName: 'history_search',
        arguments: { applicationId: 'com.example.notes', limit: 5 },
        durationMs: 7,
        responseBytes: 1536,
        resultSummary: { returnedCount: 2, hasMore: false, truncated: false },
        referencedIds: ['evt_match_1', 'evt_match_2'],
        referencedIdsTotal: 2,
      },
    },
    {
      id: 'aud_1700000009000_9',
      seq: 9,
      timeMs: 1_700_000_009_000,
      level: 'warning',
      category: 'mcp',
      action: 'mcp.auth-failed',
      outcome: 'unauthorized',
      actor: {
        kind: 'lease',
        leaseId: 'lease_revoked_2',
        label: 'old-cursor',
        scopes: ['read'],
        leaseStatus: 'revoked',
      },
      detail: { authReason: 'revoked', httpMethod: 'POST' },
    },
  ];

  const sampleResult: AuditQueryResult = {
    events: sampleEvents,
    hasMore: false,
    config: { logLevel: 'verbose' },
    status: { logLevel: 'verbose', bytes: 2048, slots: 1, maxBytes: 8 * 1024 * 1024 },
  };

  let activeQuery: AuditQuery = createDefaultAuditQuery();
  let inspectedEvent: AuditEvent | null = null;
  const submittedQueries: AuditQuery[] = [];
  const levelChanges: string[] = [];
  let clearCount = 0;
  const inspectedHistoryIds: string[] = [];

  const renderAudit = async () => {
    await mod.act(async () => {
      root!.render(
        mod.React.createElement(mod.AuditTab, {
          result: sampleResult,
          leases: sampleLeases,
          activeQuery,
          inspectedEvent,
          canPrevPage: false,
          busy: false,
          t: tEn,
          onQuery: (q: AuditQuery) => {
            submittedQueries.push(q);
            activeQuery = q;
          },
          onPrevPage: noop,
          onNextPage: noop,
          onSelectEvent: (ev: AuditEvent | null) => {
            inspectedEvent = ev;
          },
          onChangeLogLevel: (lvl: string) => levelChanges.push(lvl),
          onClearAudit: () => {
            clearCount += 1;
          },
          onInspectHistoryId: (id: string) => inspectedHistoryIds.push(id),
        }),
      );
    });
  };

  await renderAudit();

  // Verify config card & log level change (clicking Warning radio).
  const configCard = container.querySelector('[data-testid="audit-config-card"]')!;
  assert.ok(configCard);
  const warningLabel = Array.from(configCard.querySelectorAll('label.chmcp-choice')).find((el) =>
    el.textContent?.includes('Warning'),
  );
  assert.ok(warningLabel);
  await mod.act(async () => {
    (warningLabel as HTMLElement).click();
  });
  assert.deepEqual(levelChanges, ['warning']);

  // Verify two-step Clear Audit Log confirmation (first click arms, cancel disarms, second confirm triggers onClearAudit).
  const armClearBtn = Array.from(configCard.querySelectorAll('button')).find(
    (b) => b.textContent?.trim() === 'Clear Audit Log',
  );
  assert.ok(armClearBtn);
  await mod.act(async () => {
    armClearBtn.click();
  });
  assert.equal(clearCount, 0);

  const cancelClearBtn = Array.from(configCard.querySelectorAll('button')).find(
    (b) => b.textContent?.trim() === 'Cancel',
  );
  assert.ok(cancelClearBtn);
  await mod.act(async () => {
    cancelClearBtn.click();
  });
  assert.equal(clearCount, 0);

  const armAgainBtn = Array.from(configCard.querySelectorAll('button')).find(
    (b) => b.textContent?.trim() === 'Clear Audit Log',
  );
  await mod.act(async () => {
    armAgainBtn!.click();
  });

  // Incoming background audit bytes growth must NOT disarm confirmClear.
  sampleResult.status = { ...sampleResult.status, bytes: sampleResult.status.bytes + 256 };
  await renderAudit();
  const confirmClearBtn = Array.from(configCard.querySelectorAll('button')).find(
    (b) => b.textContent?.trim() === 'Confirm Clear Audit Log',
  );
  assert.ok(confirmClearBtn, 'confirmClear must survive incoming auto-refresh byte updates');
  await mod.act(async () => {
    confirmClearBtn.click();
  });
  assert.equal(clearCount, 1);

  // When result === null, logLevel ChoiceCards and Clear button stay disabled and do not emit fake changes.
  await mod.act(async () => {
    root!.render(
      mod.React.createElement(mod.AuditTab, {
        result: null,
        leases: sampleLeases,
        activeQuery,
        inspectedEvent: null,
        canPrevPage: false,
        busy: false,
        t: tEn,
        onQuery: noop,
        onPrevPage: noop,
        onNextPage: noop,
        onSelectEvent: noop,
        onChangeLogLevel: (lvl: string) => levelChanges.push(lvl),
        onClearAudit: () => {
          clearCount += 1;
        },
      }),
    );
  });
  const nullClearBtn = Array.from(container.querySelectorAll('[data-testid="audit-config-card"] button')).find(
    (b) => b.textContent?.trim() === 'Clear Audit Log',
  ) as HTMLButtonElement | undefined;
  assert.equal(nullClearBtn?.disabled, true);
  await renderAudit();

  // Verify external activeQuery update (e.g. jump from McpTab) syncs the lease select control.
  activeQuery = createDefaultAuditQuery({ category: 'mcp', leaseId: 'lease_revoked_2' });
  await renderAudit();
  const selects = Array.from(container.querySelectorAll('[data-testid="audit-list-card"] select')) as HTMLSelectElement[];
  assert.equal(selects[0]!.value, 'mcp');
  assert.equal(selects[1]!.value, 'lease_revoked_2');

  // Toggle hideChatter OFF and submit -> excludeRpcMethods should be omitted.
  const chatterCheckbox = container.querySelector(
    '[data-testid="audit-list-card"] [role="checkbox"]',
  ) as HTMLElement | null;
  assert.ok(chatterCheckbox);
  assert.equal(chatterCheckbox.getAttribute('aria-checked'), 'true');
  await mod.act(async () => {
    chatterCheckbox.click();
  });
  const searchBtn = Array.from(container.querySelectorAll('[data-testid="audit-list-card"] button')).find(
    (b) => b.getAttribute('type') === 'submit',
  ) as HTMLButtonElement | undefined;
  assert.ok(searchBtn);
  await mod.act(async () => {
    searchBtn.click();
  });
  assert.equal(submittedQueries.length, 1);
  assert.equal(submittedQueries[0]!.leaseId, 'lease_revoked_2');
  assert.equal('excludeRpcMethods' in submittedQueries[0]!, false);

  // Open Details on row 0 and click referencedIds pill 'evt_match_1'.
  const detailButtons = Array.from(
    container.querySelectorAll('[data-testid="audit-list-card"] tbody button'),
  ) as HTMLButtonElement[];
  assert.equal(detailButtons.length, 2);
  await mod.act(async () => {
    detailButtons[0]!.click();
  });
  assert.equal((inspectedEvent as AuditEvent | null)?.id, 'aud_1700000010000_10');
  await renderAudit();

  const detailCard = container.querySelector('[data-testid="audit-detail-card"]');
  assert.ok(detailCard);
  assert.ok(detailCard.textContent?.includes('com.example.notes'));
  const idPill = Array.from(detailCard.querySelectorAll('button.chmcp-audit-id-pill')).find(
    (b) => b.textContent?.trim() === 'evt_match_1',
  );
  assert.ok(idPill);
  await mod.act(async () => {
    (idPill as HTMLButtonElement).click();
  });
  assert.deepEqual(inspectedHistoryIds, ['evt_match_1']);
});
