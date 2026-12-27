import assert from 'node:assert/strict';
import { mkdtemp, readdir, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import type {
  AuditEvent,
  AuditQueryResult,
  PermissionStatus,
  SystemLifecycleEvent,
} from '../../src/shared/api-types.ts';
import type { Observation } from '../../src/shared/protocol/generated.ts';
import { AuthStore } from '../../src/server/auth-store.ts';
import { startHttpServer } from '../../src/server/http-server.ts';
import {
  createMockHistoryService,
  makeSampleSurfaceSnapshot,
  makeSampleTextSnapshot,
} from './mock-service.ts';

function makeSyntheticWeChatSnapshot(
  eventId: string,
  contactTitle: string,
  messageBody: string,
  timeMs: number,
): Observation {
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId,
    instanceId: 'inst_chat_1',
    seq: 10,
    eventTimeMs: timeMs,
    monotonicMs: 1000,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'test-device',
        osSessionId: 'sess-1',
        desktopId: 'desk-1',
        processId: 4321,
        processStartTime: '2026-11-20T00:00:00Z',
        applicationId: 'com.tencent.xinWeChat',
        windowId: 'win-wechat-1',
        windowGeneration: 1,
      },
    },
    stamp: {
      captureEpoch: 1,
      foregroundGeneration: 1,
      focusGeneration: 1,
      policyRevision: 1,
    },
    actor: 'user-estimated',
    relatedActionIds: [],
    payload: {
      kind: 'surface.snapshot',
      snapshotId: `snap_${eventId}`,
      surfaceId: 'surf_wechat_1',
      revision: 1,
      source: 'ax.tree',
      scope: 'window',
      mode: 'full',
      consistency: 'non-atomic',
      captureStartMs: timeMs - 5,
      captureEndMs: timeMs,
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
      gate: {
        secure: 'not-declared-sensitive',
        privateState: 'normal',
        policyRevision: 1,
      },
      geometry: {
        coordinateSpace: 'window-top-left-point',
        windowSize: { width: 1002, height: 714 },
        observedAtMs: timeMs,
      },
      nodes: [
        {
          id: 'win',
          role: 'container',
          axRole: 'AXWindow',
          observedAtMs: timeMs,
          bounds: { x: 0, y: 0, width: 1002, height: 714 },
          boundsObservedAtMs: timeMs,
        },
        {
          id: 'title',
          parentId: 'win',
          role: 'text',
          axRole: 'AXStaticText',
          text: contactTitle,
          observedAtMs: timeMs,
          bounds: { x: 316, y: 17, width: 180, height: 21 },
          boundsObservedAtMs: timeMs,
        },
        {
          id: 'list',
          parentId: 'win',
          role: 'container',
          axRole: 'AXList',
          observedAtMs: timeMs,
          bounds: { x: 300, y: 52, width: 698, height: 457 },
          boundsObservedAtMs: timeMs,
        },
        {
          id: 'row-0',
          parentId: 'list',
          role: 'text',
          axRole: 'AXStaticText',
          text: messageBody,
          observedAtMs: timeMs,
          bounds: { x: 300, y: 140, width: 698, height: 48 },
          boundsObservedAtMs: timeMs,
        },
        {
          id: 'composer',
          parentId: 'win',
          role: 'editable',
          axRole: 'AXTextArea',
          text: 'CANARY_CHAT_DRAFT_995',
          focused: true,
          observedAtMs: timeMs,
          bounds: { x: 320, y: 518, width: 662, height: 140 },
          boundsObservedAtMs: timeMs,
        },
      ],
    },
  };
}

async function readAllAuditFilesText(dataDir: string): Promise<string> {
  const auditDir = join(dataDir, 'audit');
  const names = await readdir(auditDir);
  const parts: string[] = [];
  for (const name of names) {
    parts.push(await readFile(join(auditDir, name), 'utf8'));
  }
  return parts.join('\n');
}

async function postJson(
  url: string,
  token: string | null,
  body: unknown,
): Promise<{ status: number; json: Record<string, unknown> }> {
  const headers: Record<string, string> = { 'Content-Type': 'application/json' };
  if (token !== null) {
    headers.Authorization = `Bearer ${token}`;
  }
  const res = await fetch(url, {
    method: 'POST',
    headers,
    body: JSON.stringify(body),
  });
  const text = await res.text();
  return {
    status: res.status,
    json: text ? (JSON.parse(text) as Record<string, unknown>) : {},
  };
}

test('End-to-end MCP & Admin audit logs capture tool summaries and referencedIds with zero canary text or secret leakage', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-audit-e2e-'));
  let nowMs = 1_700_000_000_000;
  const authStore = await AuthStore.open({ dataDir: dir, now: () => nowMs });
  const mockService = createMockHistoryService(dir);

  const CANARY_TEXT = 'CANARY_DESKTOP_SECRET_BODY_991';
  const CANARY_SURFACE = 'CANARY_SURFACE_TEXT_992';
  const CANARY_CONTACT = 'CANARY_CONTACT_NAME_993';
  const CANARY_CHAT_MSG = 'CANARY_CHAT_MESSAGE_994';

  await mockService.initializeKey();
  mockService.seedObservation(
    makeSampleTextSnapshot('evt_canary_text', CANARY_TEXT, 'com.example.notes', 1_700_000_001_000),
  );
  mockService.seedObservation(makeSampleSurfaceSnapshot('evt_canary_surface', 'snap_canary_surface', CANARY_SURFACE));
  mockService.seedObservation(
    makeSyntheticWeChatSnapshot('evt_canary_chat', CANARY_CONTACT, CANARY_CHAT_MSG, 1_700_000_003_000),
  );

  // Also seed several oversized observations to verify >64 KiB MCP trimming updates audit referencedIds accurately.
  for (let i = 0; i < 6; i += 1) {
    mockService.seedObservation(
      makeSampleTextSnapshot(`evt_big_${i}`, `BIG_CANARY_${i}_${'Z'.repeat(18_000)}`, 'com.example.big', 1_700_000_010_000 + i),
    );
  }

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    authStore,
    service: mockService,
    webDistDir: join(dir, 'nonexistent-web'),
  });

  try {
    // 1. Create active read-only lease via Admin API.
    const createRes = await postJson(`${srv.baseUrl}/api/leases`, srv.adminToken, {
      label: 'antigravity-read',
      scopes: ['read'],
      ttlMs: 60_000,
    });
    assert.equal(createRes.status, 201);
    const activeToken = createRes.json.token as string;
    const activeLease = createRes.json.lease as { id: string; label: string };

    // 2. Call initialize, ping, tools/list, resources/read, and data tools via /mcp.
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 1,
      method: 'initialize',
      params: {
        protocolVersion: '2025-03-26',
        clientInfo: { name: 'antigravity-agent', version: '2.1.0' },
      },
    });
    await postJson(srv.mcpUrl, activeToken, { jsonrpc: '2.0', id: 2, method: 'ping' });
    await postJson(srv.mcpUrl, activeToken, { jsonrpc: '2.0', id: 3, method: 'tools/list' });

    // tools/list must never expose any audit tool (Invariant 4).
    const listRes = await postJson(srv.mcpUrl, activeToken, { jsonrpc: '2.0', id: 31, method: 'tools/list' });
    const listedTools = ((listRes.json.result as { tools: Array<{ name: string }> }).tools ?? []).map((t) => t.name);
    assert.equal(listedTools.some((name) => name.includes('audit')), false);

    // history_search returning canary text record
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 4,
      method: 'tools/call',
      params: {
        name: 'history_search',
        arguments: { applicationId: 'com.example.notes', limit: 10 },
      },
    });

    // history_search hitting 64 KiB trim ceiling (view: 'full' carries raw 18 KB records)
    const bigSearchRes = await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 5,
      method: 'tools/call',
      params: {
        name: 'history_search',
        arguments: { applicationId: 'com.example.big', limit: 10, view: 'full' },
      },
    });
    const bigPayloadText = (
      (bigSearchRes.json.result as { content: Array<{ text: string }> }).content[0]!.text
    );
    const bigPayload = JSON.parse(bigPayloadText) as { records: Array<{ eventId: string }>; truncated: boolean };
    assert.equal(bigPayload.truncated, true);
    assert.ok(bigPayload.records.length > 0 && bigPayload.records.length < 6);

    // history_read, history_layout, history_chat_stream, resources/read
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 6,
      method: 'tools/call',
      params: { name: 'history_read', arguments: { id: 'evt_canary_text' } },
    });
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 7,
      method: 'tools/call',
      params: { name: 'history_layout', arguments: { eventId: 'evt_canary_surface' } },
    });
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 8,
      method: 'tools/call',
      params: {
        name: 'history_chat_stream',
        arguments: { applicationId: 'com.tencent.xinWeChat' },
      },
    });
    await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 9,
      method: 'resources/read',
      params: { uri: 'computer-history://layout-guides/_generic' },
    });

    // Scope-denied call (read-only lease trying history_pause -> -32003)
    const deniedRes = await postJson(srv.mcpUrl, activeToken, {
      jsonrpc: '2.0',
      id: 10,
      method: 'tools/call',
      params: { name: 'history_pause', arguments: {} },
    });
    assert.equal((deniedRes.json.error as { code: number }).code, -32003);

    // 3. Invariant 4: ClientLease token MUST be rejected (401) on all /api/audit/* routes.
    for (const [method, path, body] of [
      ['GET', '/api/audit/config', undefined],
      ['POST', '/api/audit/config', { logLevel: 'error' }],
      ['POST', '/api/audit/query', {}],
      ['POST', '/api/audit/read', { id: 'aud_1_1' }],
      ['POST', '/api/audit/clear', {}],
    ] as const) {
      const res = await fetch(`${srv.baseUrl}${path}`, {
        method,
        headers: {
          Authorization: `Bearer ${activeToken}`,
          ...(body ? { 'Content-Type': 'application/json' } : {}),
        },
        ...(body ? { body: JSON.stringify(body) } : {}),
      });
      assert.equal(res.status, 401, `ClientLease must be blocked from ${method} ${path}`);
    }

    // 4. Query audit log as Admin and inspect exact MCP summaries & referencedIds.
    const queryRes = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      category: 'mcp',
      leaseId: activeLease.id,
      excludeRpcMethods: ['ping', 'tools/list', 'resources/list'],
      order: 'asc',
    });
    assert.equal(queryRes.status, 200);
    const audit = queryRes.json as unknown as AuditQueryResult;
    const byActionAndTool = (action: string, toolName?: string): AuditEvent | undefined =>
      audit.events.find((e) => e.action === action && (toolName === undefined || e.mcp?.toolName === toolName));

    const initEv = byActionAndTool('mcp.initialize');
    assert.ok(initEv);
    assert.equal(initEv.mcp?.clientInfo?.name, 'antigravity-agent');
    assert.equal(initEv.mcp?.protocolVersion, '2025-03-26');

    const notesSearchEv = audit.events.find(
      (e) => e.mcp?.toolName === 'history_search' && e.mcp.arguments?.applicationId === 'com.example.notes',
    );
    assert.ok(notesSearchEv);
    assert.equal(notesSearchEv.mcp?.resultSummary?.returnedCount, 1);
    assert.deepEqual(notesSearchEv.mcp?.resultSummary?.applicationIds, ['com.example.notes']);
    assert.deepEqual(notesSearchEv.mcp?.resultSummary?.kinds, ['text.snapshot']);
    assert.deepEqual(notesSearchEv.mcp?.referencedIds, ['evt_canary_text']);

    // Big search referencedIds must match the exact post-trim records delivered over the wire.
    const bigSearchEv = audit.events.find(
      (e) => e.mcp?.toolName === 'history_search' && e.mcp.arguments?.applicationId === 'com.example.big',
    );
    assert.ok(bigSearchEv);
    assert.equal(bigSearchEv.mcp?.truncated, true);
    assert.deepEqual(
      bigSearchEv.mcp?.referencedIds,
      bigPayload.records.map((r) => r.eventId),
    );

    const readEv = byActionAndTool('mcp.tool-call', 'history_read');
    assert.ok(readEv);
    assert.equal(readEv.mcp?.resultSummary?.found, true);
    assert.equal(readEv.mcp?.resultSummary?.applicationId, 'com.example.notes');
    assert.equal(readEv.mcp?.resultSummary?.kind, 'text.snapshot');
    assert.deepEqual(readEv.mcp?.referencedIds, ['evt_canary_text']);

    const layoutEv = byActionAndTool('mcp.tool-call', 'history_layout');
    assert.ok(layoutEv);
    assert.equal(layoutEv.mcp?.resultSummary?.found, true);
    assert.deepEqual(layoutEv.mcp?.referencedIds, ['evt_canary_surface', 'snap_canary_surface']);

    const chatEv = byActionAndTool('mcp.tool-call', 'history_chat_stream');
    assert.ok(chatEv);
    assert.equal(chatEv.mcp?.resultSummary?.supported, true);
    assert.equal(chatEv.mcp?.resultSummary?.sessionsReconstructed, 1);
    assert.ok(chatEv.mcp?.referencedIds?.includes('evt_canary_chat'));

    const scopeDeniedEv = byActionAndTool('mcp.scope-denied', 'history_pause');
    assert.ok(scopeDeniedEv);
    assert.equal(scopeDeniedEv.level, 'warning');
    assert.equal(scopeDeniedEv.outcome, 'forbidden');
    assert.equal(scopeDeniedEv.mcp?.errorCode, -32003);

    // 5. Execute Forget All and verify audit records remain intact (decoupled from Forget) AND forget itself is audited.
    const forgetRes = await postJson(`${srv.baseUrl}/api/history/forget`, srv.adminToken, { all: true });
    assert.equal(forgetRes.status, 200);

    const postForgetQuery = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      order: 'desc',
      limit: 50,
    });
    const postForgetAudit = postForgetQuery.json as unknown as AuditQueryResult;
    assert.ok(postForgetAudit.events.some((e) => e.action === 'admin.history-forgotten'));
    assert.ok(postForgetAudit.events.some((e) => e.mcp?.toolName === 'history_read'));

    // 6. CRITICAL PRIVACY INVARIANT: Zero canary desktop text, chat contact names, or raw tokens on disk.
    await srv.auditStore.flush();
    const rawAuditDisk = await readAllAuditFilesText(dir);
    for (const forbidden of [
      CANARY_TEXT,
      CANARY_SURFACE,
      CANARY_CONTACT,
      CANARY_CHAT_MSG,
      'CANARY_CHAT_DRAFT_995',
      'BIG_CANARY_',
      activeToken,
      srv.adminToken,
    ]) {
      assert.equal(
        rawAuditDisk.includes(forbidden),
        false,
        `Audit disk files must never contain sensitive string: ${forbidden}`,
      );
    }
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('Audit tracks expired/revoked lease 401s, unknown fingerprints, OS permission transitions, and collector gates', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-audit-perm-'));
  let nowMs = 1_700_000_000_000;
  const authStore = await AuthStore.open({ dataDir: dir, now: () => nowMs });
  const mockService = createMockHistoryService(dir);

  let currentPerms: PermissionStatus = {
    platform: 'darwin',
    accessibility: 'granted',
    inputMonitoring: 'granted',
    screenRecording: 'granted',
    desktopStatus: 'unlocked',
    desktopReason: 'ready',
    checkedAtMs: nowMs,
  };
  let lifecycleListener: ((ev: SystemLifecycleEvent) => void) | undefined;

  mockService.checkPermissions = async () => ({ ...currentPerms, checkedAtMs: nowMs });
  mockService.requestInputMonitoring = async () => {
    currentPerms = { ...currentPerms, inputMonitoring: 'granted', promptRequested: true };
    return { ...currentPerms, checkedAtMs: nowMs };
  };
  mockService.setLifecycleListener = (listener) => {
    lifecycleListener = listener;
  };

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    authStore,
    service: mockService,
    webDistDir: join(dir, 'nonexistent-web'),
  });

  try {
    // Create two leases: one will expire, one will be revoked.
    const expCreated = await postJson(`${srv.baseUrl}/api/leases`, srv.adminToken, {
      label: 'short-lived-agent',
      scopes: ['read'],
      ttlMs: 10_000,
    });
    const expToken = expCreated.json.token as string;
    const expLease = expCreated.json.lease as { id: string };

    const revCreated = await postJson(`${srv.baseUrl}/api/leases`, srv.adminToken, {
      label: 'revoked-agent',
      scopes: ['read'],
      ttlMs: null,
    });
    const revToken = revCreated.json.token as string;
    const revLease = revCreated.json.lease as { id: string };

    const revDel = await fetch(`${srv.baseUrl}/api/leases/${encodeURIComponent(revLease.id)}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(revDel.status, 200);

    // Advance clock past expLease expiry.
    nowMs += 20_000;

    // 1. Revoked lease hits /mcp -> 401 attributed to revLease.
    const revAttempt = await postJson(srv.mcpUrl, revToken, { jsonrpc: '2.0', id: 1, method: 'ping' });
    assert.equal(revAttempt.status, 401);

    // 2. Expired lease hits /mcp -> 401 attributed to expLease.
    const expAttempt = await postJson(srv.mcpUrl, expToken, { jsonrpc: '2.0', id: 2, method: 'ping' });
    assert.equal(expAttempt.status, 401);

    // 3. Unknown bearer token hits /mcp -> 401 with safe 12-hex SHA-256 fingerprint (no raw secret).
    const bogusToken = 'chmcp_00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';
    const bogusAttempt = await postJson(srv.mcpUrl, bogusToken, { jsonrpc: '2.0', id: 3, method: 'ping' });
    assert.equal(bogusAttempt.status, 401);

    // Neither expired nor revoked attempts should bump lastUsedAtMs.
    const leasesAfter = authStore.listLeases();
    assert.equal(leasesAfter.find((l) => l.id === revLease.id)?.lastUsedAtMs, null);
    assert.equal(leasesAfter.find((l) => l.id === expLease.id)?.lastUsedAtMs, null);

    // 4. Permission checks: baseline (all granted -> silent), repeated unchanged poll (silent),
    //    drop to not-granted (warning), then admin request restores granted (info + permission.action).
    await fetch(`${srv.baseUrl}/api/permissions`, { headers: { Authorization: `Bearer ${srv.adminToken}` } });
    await fetch(`${srv.baseUrl}/api/permissions`, { headers: { Authorization: `Bearer ${srv.adminToken}` } });

    currentPerms = { ...currentPerms, inputMonitoring: 'not-granted' };
    await fetch(`${srv.baseUrl}/api/permissions`, { headers: { Authorization: `Bearer ${srv.adminToken}` } });

    await postJson(`${srv.baseUrl}/api/permissions/request-input-monitoring`, srv.adminToken, {});

    // 5. Collector lifecycle gate pause & resume & fault forwarded via listener.
    assert.ok(lifecycleListener);
    lifecycleListener({
      timeMs: nowMs + 100,
      event: 'collection-paused',
      detail: { reason: 'input-monitoring-required' },
    });
    lifecycleListener({
      timeMs: nowMs + 200,
      event: 'collection-resumed',
      detail: { reason: 'desktop-resumed' },
    });
    lifecycleListener({
      timeMs: nowMs + 300,
      event: 'collector-fault',
      detail: { phase: 'runtime', reason: 'worker-exit-unconfirmed' },
    });

    // Verify all MCP auth failure attributions.
    const mcpAuthRes = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      category: 'mcp',
      outcome: 'unauthorized',
      order: 'asc',
    });
    const mcpAuthEvents = (mcpAuthRes.json as unknown as AuditQueryResult).events;
    assert.equal(mcpAuthEvents.length, 3);

    assert.equal(mcpAuthEvents[0]!.actor.kind, 'lease');
    if (mcpAuthEvents[0]!.actor.kind === 'lease') {
      assert.equal(mcpAuthEvents[0]!.actor.leaseId, revLease.id);
      assert.equal(mcpAuthEvents[0]!.actor.label, 'revoked-agent');
      assert.equal(mcpAuthEvents[0]!.actor.leaseStatus, 'revoked');
    }

    assert.equal(mcpAuthEvents[1]!.actor.kind, 'lease');
    if (mcpAuthEvents[1]!.actor.kind === 'lease') {
      assert.equal(mcpAuthEvents[1]!.actor.leaseId, expLease.id);
      assert.equal(mcpAuthEvents[1]!.actor.label, 'short-lived-agent');
      assert.equal(mcpAuthEvents[1]!.actor.leaseStatus, 'expired');
    }

    assert.equal(mcpAuthEvents[2]!.actor.kind, 'unauthenticated');
    if (mcpAuthEvents[2]!.actor.kind === 'unauthenticated') {
      assert.equal(mcpAuthEvents[2]!.actor.authPresent, true);
      assert.equal(mcpAuthEvents[2]!.actor.tokenFingerprint, authStore.fingerprintToken(bogusToken));
    }

    // Verify permission & collector gate audit trail.
    const permRes = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      category: 'permission',
      order: 'asc',
    });
    const permEvents = (permRes.json as unknown as AuditQueryResult).events;
    assert.deepEqual(
      permEvents.map((e) => ({ action: e.action, level: e.level })),
      [
        { action: 'permission.changed', level: 'warning' },
        { action: 'permission.changed', level: 'info' },
        { action: 'permission.action', level: 'info' },
        { action: 'collector.gate-paused', level: 'warning' },
        { action: 'collector.gate-resumed', level: 'info' },
        { action: 'collector.fault', level: 'error' },
      ],
    );

    // Verify /api/audit/config change updates logLevel and persists the config-change event unconditionally.
    const cfgUpdate = await postJson(`${srv.baseUrl}/api/audit/config`, srv.adminToken, { logLevel: 'error' });
    assert.equal(cfgUpdate.status, 200);
    assert.deepEqual(cfgUpdate.json.config, { logLevel: 'error' });

    const cfgCheck = await fetch(`${srv.baseUrl}/api/audit/config`, {
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(cfgCheck.status, 200);
    assert.deepEqual(((await cfgCheck.json()) as { config: { logLevel: string } }).config, { logLevel: 'error' });

    const cfgAuditRes = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      category: 'admin',
      order: 'desc',
      limit: 5,
    });
    const latestAdmin = (cfgAuditRes.json as unknown as AuditQueryResult).events[0];
    assert.equal(latestAdmin?.action, 'admin.audit-config-updated');
    assert.equal(latestAdmin?.detail?.logLevel, 'error');

    // Verify inverted time range and malformed percent-encoded lease DELETE return clean 400 error codes.
    const badRange = await postJson(`${srv.baseUrl}/api/audit/query`, srv.adminToken, {
      fromTimeMs: 2_000_000,
      toTimeMs: 1_000_000,
    });
    assert.equal(badRange.status, 400);
    assert.equal(badRange.json.error, 'invalid-time-range');

    const badUriDel = await fetch(`${srv.baseUrl}/api/leases/%E0%A4%A`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(badUriDel.status, 400);
    assert.equal(((await badUriDel.json()) as { error: string }).error, 'invalid-lease-id');

    // Verify raw tokens never appear on disk.
    await srv.auditStore.flush();
    const rawDisk = await readAllAuditFilesText(dir);
    for (const secret of [revToken, expToken, bogusToken, srv.adminToken]) {
      assert.equal(rawDisk.includes(secret), false, `Audit disk must not contain secret token`);
    }
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});
