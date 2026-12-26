import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { lstat, mkdtemp, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer as createNetServer } from 'node:net';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { PassThrough } from 'node:stream';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { AuthStore } from '../../src/server/auth-store.ts';
import {
  consumeRestartResume,
  RESTART_EXIT_CODE,
  RESTART_RESUME_FILENAME,
  runCli,
  writeRestartResume,
} from '../../src/server/cli.ts';
import { startHttpServer } from '../../src/server/http-server.ts';
import {
  buildBoundedToolResult,
  MAX_MCP_TOOL_OUTPUT_BYTES,
  MCP_SERVER_INFO,
  UNTRUSTED_EVIDENCE_NOTE,
} from '../../src/server/mcp-handler.ts';
import { runStdioProxy } from '../../src/server/stdio-proxy.ts';
import {
  createMockHistoryService,
  makeSampleSurfaceSnapshot,
  makeSampleTextSnapshot,
} from './mock-service.ts';

const REPO_ROOT = resolve(fileURLToPath(new URL('../..', import.meta.url)));

async function mcpPost(mcpUrl: string, token: string | null, body: unknown): Promise<Response> {
  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
    Accept: 'application/json',
  };
  if (token !== null) {
    headers.Authorization = `Bearer ${token}`;
  }
  return await fetch(mcpUrl, {
    method: 'POST',
    headers,
    body: JSON.stringify(body),
  });
}

test('MCP HTTP endpoint enforces client lease scopes, protocol versions, and immediate revocation', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-test-'));
  let nowMs = 1_700_000_000_000;
  const authStore = await AuthStore.open({ dataDir: dir, now: () => nowMs });
  const mockService = createMockHistoryService(dir);
  await mockService.initializeKey();
  await mockService.start({});
  mockService.seedObservation(makeSampleTextSnapshot('evt_alpha', 'Design notes on segment storage'));
  mockService.seedObservation(makeSampleSurfaceSnapshot('evt_surface_alpha', 'snap_alpha', 'Main Editor Pane'));

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    authStore,
    service: mockService,
  });

  try {
    // Missing token and Admin token must both return 401 on /mcp.
    assert.equal((await mcpPost(srv.mcpUrl, null, { jsonrpc: '2.0', id: 1, method: 'ping' })).status, 401);
    assert.equal((await mcpPost(srv.mcpUrl, srv.adminToken, { jsonrpc: '2.0', id: 1, method: 'ping' })).status, 401);

    const readOnly = await authStore.createLease({ label: 'reader', scopes: ['read'], ttlMs: 30_000 });
    const readPause = await authStore.createLease({
      label: 'guardian',
      scopes: ['read', 'pause'],
      ttlMs: null,
    });

    const pkgJson = JSON.parse(await readFile(join(REPO_ROOT, 'package.json'), 'utf8')) as {
      version: string;
    };
    assert.equal(MCP_SERVER_INFO.version, '0.9.0');
    assert.equal(MCP_SERVER_INFO.version, pkgJson.version);

    // Protocol version negotiation: 2025-03-26 and 2024-11-05.
    for (const version of ['2025-03-26', '2024-11-05']) {
      const initRes = await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: `init-${version}`,
        method: 'initialize',
        params: { protocolVersion: version, capabilities: {}, clientInfo: { name: 'test', version: '1.0' } },
      });
      assert.equal(initRes.status, 200);
      const initBody = (await initRes.json()) as {
        result: {
          protocolVersion: string;
          serverInfo: { name: string; version: string };
          capabilities: { tools: object; resources: object };
          instructions?: string;
        };
      };
      assert.equal(initBody.result.protocolVersion, version);
      assert.equal(initBody.result.serverInfo.name, 'computer-history-mcp');
      assert.equal(initBody.result.serverInfo.version, '0.9.0');
      assert.equal(initBody.result.serverInfo.version, pkgJson.version);
      assert.deepEqual(initBody.result.capabilities, { tools: {}, resources: {} });
      assert.equal(typeof initBody.result.instructions, 'string');
      assert.ok(initBody.result.instructions?.includes('history_layout_guide'));
    }

    // Notification returns 202 Accepted with empty body.
    const notifRes = await mcpPost(srv.mcpUrl, readOnly.token, {
      jsonrpc: '2.0',
      method: 'notifications/initialized',
    });
    assert.equal(notifRes.status, 202);
    assert.equal(await notifRes.text(), '');

    // Batch request mixing requests and notification.
    const batchRes = await mcpPost(srv.mcpUrl, readOnly.token, [
      { jsonrpc: '2.0', id: 10, method: 'ping' },
      { jsonrpc: '2.0', method: 'notifications/initialized' },
      { jsonrpc: '2.0', id: 11, method: 'tools/list' },
    ]);
    assert.equal(batchRes.status, 200);
    const batchJson = (await batchRes.json()) as Array<{ id: number; result: Record<string, unknown> }>;
    assert.equal(batchJson.length, 2);
    assert.equal(batchJson[0]?.id, 10);
    assert.equal(batchJson[1]?.id, 11);

    // Scope filtering on tools/list: readOnly vs read+pause.
    const readToolSpecs = batchJson[1]?.result.tools as Array<{
      name: string;
      inputSchema?: { properties?: Record<string, { enum?: string[] }> };
    }>;
    const readTools = readToolSpecs.map((t) => t.name);
    assert.deepEqual(readTools, [
      'history_status',
      'history_search',
      'history_read',
      'history_layout',
      'history_layout_guide',
      'history_chat_stream',
    ]);
    const searchSpec = readToolSpecs.find((t) => t.name === 'history_search');
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('exception'));
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('discarded'));
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('menu'));
    assert.deepEqual(searchSpec?.inputSchema?.properties?.textView?.enum, ['full', 'delta']);

    const fullToolsRes = (await (
      await mcpPost(srv.mcpUrl, readPause.token, { jsonrpc: '2.0', id: 12, method: 'tools/list' })
    ).json()) as { result: { tools: Array<{ name: string }> } };
    assert.deepEqual(
      fullToolsRes.result.tools.map((t) => t.name),
      [
        'history_status',
        'history_search',
        'history_read',
        'history_layout',
        'history_layout_guide',
        'history_chat_stream',
        'history_pause',
      ],
    );

    // Execute all 4 read tools with readOnly token.
    const statusCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 20,
        method: 'tools/call',
        params: { name: 'history_status', arguments: {} },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const statusPayload = JSON.parse(statusCall.result.content[0]?.text ?? '{}') as {
      state: string;
      safetyNote: string;
      permissions?: {
        accessibility: string;
        inputMonitoring: string;
        screenRecording: string;
        desktopStatus: string;
      };
    };
    assert.equal(statusPayload.state, 'running');
    assert.equal(statusPayload.safetyNote, UNTRUSTED_EVIDENCE_NOTE);
    assert.equal(statusPayload.permissions?.screenRecording, 'granted');
    assert.equal(statusPayload.permissions?.accessibility, 'granted');
    assert.equal(statusPayload.permissions?.inputMonitoring, 'granted');

    // Second immediate history_status call hits the per-handler TTL cache without re-invoking checkPermissions.
    const permChecksAfterFirst = mockService.calls.filter((c) => c === 'checkPermissions').length;
    assert.equal(permChecksAfterFirst, 1);
    const cachedStatusCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 201,
        method: 'tools/call',
        params: { name: 'history_status', arguments: {} },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const cachedStatusPayload = JSON.parse(cachedStatusCall.result.content[0]?.text ?? '{}') as {
      permissions?: { screenRecording: string };
    };
    assert.equal(cachedStatusPayload.permissions?.screenRecording, 'granted');
    assert.equal(mockService.calls.filter((c) => c === 'checkPermissions').length, 1);

    // Explicit includePermissions: false omits the permissions block.
    const noPermStatusCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 202,
        method: 'tools/call',
        params: { name: 'history_status', arguments: { includePermissions: false } },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const noPermPayload = JSON.parse(noPermStatusCall.result.content[0]?.text ?? '{}') as Record<string, unknown>;
    assert.equal('permissions' in noPermPayload, false);

    // Non-boolean includePermissions must be rejected with JSON-RPC -32602.
    const badIncludePerm = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 203,
        method: 'tools/call',
        params: { name: 'history_status', arguments: { includePermissions: 'yes' } },
      })
    ).json()) as { error?: { code: number } };
    assert.equal(badIncludePerm.error?.code, -32602);

    const searchCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 21,
        method: 'tools/call',
        params: { name: 'history_search', arguments: { text: 'segment', kind: 'text' } },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const searchPayload = JSON.parse(searchCall.result.content[0]?.text ?? '{}') as {
      records: Array<{ eventId: string }>;
    };
    assert.equal(searchPayload.records.length, 1);
    assert.equal(searchPayload.records[0]?.eventId, 'evt_alpha');

    const readCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 22,
        method: 'tools/call',
        params: { name: 'history_read', arguments: { id: 'evt_alpha' } },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const readPayload = JSON.parse(readCall.result.content[0]?.text ?? '{}') as { found: boolean };
    assert.equal(readPayload.found, true);

    const layoutCall = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 23,
        method: 'tools/call',
        params: { name: 'history_layout', arguments: { snapshotId: 'snap_alpha', nodeIds: ['n1'] } },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const layoutPayload = JSON.parse(layoutCall.result.content[0]?.text ?? '{}') as {
      found: boolean;
      nodes: Array<{ id: string; text: string }>;
    };
    assert.equal(layoutPayload.found, true);
    assert.equal(layoutPayload.nodes.length, 1);
    assert.equal(layoutPayload.nodes[0]?.text, 'Main Editor Pane');

    // Read-only lease attempting history_pause MUST be denied.
    const deniedPause = (await (
      await mcpPost(srv.mcpUrl, readOnly.token, {
        jsonrpc: '2.0',
        id: 24,
        method: 'tools/call',
        params: { name: 'history_pause', arguments: {} },
      })
    ).json()) as { error?: { code: number; message: string } };
    assert.ok(deniedPause.error);
    assert.equal(deniedPause.error.code, -32003);

    // Neither read-only nor read+pause leases may invoke history_reload (-32003).
    for (const token of [readOnly.token, readPause.token]) {
      const deniedReload = (await (
        await mcpPost(srv.mcpUrl, token, {
          jsonrpc: '2.0',
          id: 240,
          method: 'tools/call',
          params: { name: 'history_reload', arguments: {} },
        })
      ).json()) as { error?: { code: number; message: string } };
      assert.ok(deniedReload.error);
      assert.equal(deniedReload.error.code, -32003);
    }

    // Lease with pause scope succeeds on history_pause.
    const allowedPause = (await (
      await mcpPost(srv.mcpUrl, readPause.token, {
        jsonrpc: '2.0',
        id: 25,
        method: 'tools/call',
        params: { name: 'history_pause', arguments: {} },
      })
    ).json()) as { result: { content: Array<{ text: string }> } };
    const pausePayload = JSON.parse(allowedPause.result.content[0]?.text ?? '{}') as { state: string };
    assert.equal(pausePayload.state, 'paused');

    // Expiry returns 401.
    nowMs += 31_000;
    assert.equal((await mcpPost(srv.mcpUrl, readOnly.token, { jsonrpc: '2.0', id: 26, method: 'ping' })).status, 401);

    // Revocation via DELETE /api/leases/:id immediately yields 401 on /mcp.
    const delRes = await fetch(`${srv.baseUrl}/api/leases/${readPause.lease.id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(delRes.status, 200);
    assert.equal((await mcpPost(srv.mcpUrl, readPause.token, { jsonrpc: '2.0', id: 27, method: 'ping' })).status, 401);
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('MCP tools/call strictly enforces 64 KiB (65536 UTF-8 bytes) output ceiling without splitting Unicode', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-cap-'));
  const mockService = createMockHistoryService(dir);
  await mockService.initializeKey();

  // Single oversized record (>120 KB UTF-8 with astral plane surrogate pairs \u{20BB7} and CJK).
  const astralRepeat = '\u{20BB7}\u4E2D\u6587ABC'.repeat(12_000);
  mockService.seedObservation(makeSampleTextSnapshot('evt_huge', astralRepeat));

  // Many medium records whose combined search response exceeds 64 KiB.
  for (let i = 0; i < 45; i += 1) {
    mockService.seedObservation(
      makeSampleTextSnapshot(`evt_bulk_${i}`, `bulk-match-${i}-${'X'.repeat(2400)}`, 'com.test.app', 1_700_000_100_000 + i),
    );
  }

  const srv = await startHttpServer({ dataDir: dir, port: 0, service: mockService });

  try {
    const { token } = await srv.authStore.createLease({ label: 'cap-test', scopes: ['read'], ttlMs: null });

    // 1) Oversized single history_read result capped <= 65536 bytes.
    const readRes = await mcpPost(srv.mcpUrl, token, {
      jsonrpc: '2.0',
      id: 'read-huge-1',
      method: 'tools/call',
      params: { name: 'history_read', arguments: { id: 'evt_huge' } },
    });
    assert.equal(readRes.status, 200);
    const rawReadText = await readRes.text();
    const readBytes = Buffer.byteLength(rawReadText, 'utf8');
    assert.ok(readBytes <= MAX_MCP_TOOL_OUTPUT_BYTES, `Expected <= 65536 bytes, got ${readBytes}`);
    assert.equal(rawReadText.isWellFormed(), true);

    const parsedReadRpc = JSON.parse(rawReadText) as { result: { content: Array<{ text: string }> } };
    const innerRead = JSON.parse(parsedReadRpc.result.content[0]?.text ?? '{}') as {
      truncated: boolean;
      preview: string;
    };
    assert.equal(innerRead.truncated, true);
    assert.equal(innerRead.preview.isWellFormed(), true);

    // 2) Oversized multi-record history_search result trims trailing records to fit <= 65536 bytes.
    const searchRes = await mcpPost(srv.mcpUrl, token, {
      jsonrpc: '2.0',
      id: 'search-bulk-1',
      method: 'tools/call',
      params: { name: 'history_search', arguments: { text: 'bulk-match-', limit: 45 } },
    });
    assert.equal(searchRes.status, 200);
    const rawSearchText = await searchRes.text();
    const searchBytes = Buffer.byteLength(rawSearchText, 'utf8');
    assert.ok(searchBytes <= MAX_MCP_TOOL_OUTPUT_BYTES, `Expected <= 65536 bytes, got ${searchBytes}`);

    const parsedSearchRpc = JSON.parse(rawSearchText) as { result: { content: Array<{ text: string }> } };
    const innerSearch = JSON.parse(parsedSearchRpc.result.content[0]?.text ?? '{}') as {
      records: unknown[];
      truncated: boolean;
      hasMore: boolean;
    };
    assert.equal(innerSearch.truncated, true);
    assert.equal(innerSearch.hasMore, true);
    assert.ok(innerSearch.records.length > 0 && innerSearch.records.length < 45);
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('buildBoundedToolResult prunes textDeltas to kept records and drops textDeltas when only keyframes remain', () => {
  // Case (a): multi-record truncation keeps keyframe + subset of delta records, pruning dropped eventIds from textDeltas.
  const keyframe = makeSampleTextSnapshot('evt_kf', 'K'.repeat(2000));
  const deltaRecords = Array.from({ length: 40 }, (_, i) => {
    const rec = makeSampleTextSnapshot(`evt_d_${i + 1}`, 'x', 'com.test.app', 1_700_000_002_000 + i);
    if (rec.payload.kind === 'text.snapshot') {
      delete rec.payload.text;
    }
    return rec;
  });
  const manyDeltas: Record<string, { baseEventId: string; start: number; deleteCount: number; insert: string; totalLength: number }> = {};
  for (let i = 0; i < deltaRecords.length; i += 1) {
    manyDeltas[`evt_d_${i + 1}`] = {
      baseEventId: i === 0 ? 'evt_kf' : `evt_d_${i}`,
      start: 2000 + i,
      deleteCount: 0,
      insert: 'P'.repeat(1800),
      totalLength: 2000 + (i + 1) * 1800,
    };
  }
  const trimmedMulti = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      records: [keyframe, ...deltaRecords],
      textDeltas: manyDeltas,
      truncated: false,
      hasMore: false,
      bytes: 120_000,
    },
    'req-delta-trim-a',
  );
  const rawMulti = JSON.stringify({ jsonrpc: '2.0', id: 'req-delta-trim-a', result: trimmedMulti });
  assert.ok(Buffer.byteLength(rawMulti, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const parsedMulti = JSON.parse(trimmedMulti.content[0]!.text) as {
    records: Array<{ eventId: string }>;
    textDeltas?: Record<string, unknown>;
    truncated: boolean;
    hasMore: boolean;
  };
  assert.equal(parsedMulti.truncated, true);
  assert.equal(parsedMulti.hasMore, true);
  assert.ok(parsedMulti.records.length >= 2 && parsedMulti.records.length < 41);
  assert.ok(parsedMulti.textDeltas);
  const keptDeltaIds = parsedMulti.records.slice(1).map((r) => r.eventId);
  assert.deepEqual(Object.keys(parsedMulti.textDeltas).sort(), [...keptDeltaIds].sort());

  // Case (b): truncation leaving ONLY the leading keyframe deletes textDeltas completely.
  const hugeKeyframe = makeSampleTextSnapshot('evt_kf_large', 'H'.repeat(45_000));
  const trailingDelta = makeSampleTextSnapshot('evt_d_trimmed', 'x');
  if (trailingDelta.payload.kind === 'text.snapshot') {
    delete trailingDelta.payload.text;
  }
  const trimmedToKeyframe = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      records: [hugeKeyframe, trailingDelta],
      textDeltas: {
        evt_d_trimmed: {
          baseEventId: 'evt_kf_large',
          start: 45_000,
          deleteCount: 0,
          insert: 'Z'.repeat(25_000),
          totalLength: 70_000,
        },
      },
      truncated: false,
      hasMore: false,
      bytes: 80_000,
    },
    'req-delta-trim-b',
  );
  const rawKeyframeOnly = JSON.stringify({ jsonrpc: '2.0', id: 'req-delta-trim-b', result: trimmedToKeyframe });
  assert.ok(Buffer.byteLength(rawKeyframeOnly, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const parsedKeyframeOnly = JSON.parse(trimmedToKeyframe.content[0]!.text) as {
    records: Array<{ eventId: string }>;
    textDeltas?: Record<string, unknown>;
    truncated: boolean;
    hasMore: boolean;
  };
  assert.equal(parsedKeyframeOnly.truncated, true);
  assert.equal(parsedKeyframeOnly.hasMore, true);
  assert.deepEqual(
    parsedKeyframeOnly.records.map((r) => r.eventId),
    ['evt_kf_large'],
  );
  assert.equal('textDeltas' in parsedKeyframeOnly, false);
});

test('buildBoundedToolResult strips stale nextCursor when slicing records or layout nodes to fit 64 KiB', () => {
  // 1. Trimmed search records drop stale nextCursor (which pointed past the un-trimmed page) and update bytes.
  const bulkRecords = Array.from({ length: 40 }, (_, i) =>
    makeSampleTextSnapshot(`evt_cur_${i}`, `payload-${i}-${'Q'.repeat(2400)}`, 'com.test.app', 1_700_000_200_000 + i),
  );
  const trimmedSearch = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      records: bulkRecords,
      truncated: false,
      hasMore: true,
      nextCursor: 'stale-search-cursor-past-40',
      bytes: 100_000,
    },
    'req-cursor-trim-search',
  );
  const rawSearchRpc = JSON.stringify({ jsonrpc: '2.0', id: 'req-cursor-trim-search', result: trimmedSearch });
  assert.ok(Buffer.byteLength(rawSearchRpc, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const parsedSearch = JSON.parse(trimmedSearch.content[0]!.text) as {
    records: unknown[];
    truncated: boolean;
    hasMore: boolean;
    truncationReason?: string;
    bytes: number;
    nextCursor?: string;
  };
  assert.equal(parsedSearch.truncated, true);
  assert.equal(parsedSearch.hasMore, true);
  assert.equal(parsedSearch.truncationReason, 'mcp-output-ceiling-64kib');
  assert.equal('nextCursor' in parsedSearch, false);
  assert.ok(parsedSearch.records.length > 0 && parsedSearch.records.length < 40);
  assert.ok(parsedSearch.bytes > 0 && parsedSearch.bytes < 100_000);

  // 2. Trimmed layout nodes drop stale nextCursor and reconcile projection counts & coverage.
  const bulkNodes = Array.from({ length: 40 }, (_, i) => ({
    id: `node_${i}`,
    role: 'text',
    text: `node-body-${i}-${'L'.repeat(2400)}`,
    bounds: { x: 0, y: i * 20, width: 400, height: 18 },
  }));
  const trimmedLayout = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      found: true,
      nodes: bulkNodes,
      projection: { totalNodes: 40, matchedNodes: 40, returnedNodes: 40, returnedTextUnits: 96_000 },
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
      missingReasons: [],
      truncated: false,
      hasMore: true,
      nextCursor: 'stale-layout-cursor-past-40',
    },
    'req-cursor-trim-layout',
  );
  const rawLayoutRpc = JSON.stringify({ jsonrpc: '2.0', id: 'req-cursor-trim-layout', result: trimmedLayout });
  assert.ok(Buffer.byteLength(rawLayoutRpc, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const parsedLayout = JSON.parse(trimmedLayout.content[0]!.text) as {
    nodes: Array<{ text: string }>;
    projection: { returnedNodes: number; returnedTextUnits: number };
    coverage: { status: string; truncated: boolean; missingReasons: string[] };
    missingReasons: string[];
    truncated: boolean;
    hasMore: boolean;
    truncationReason?: string;
    nextCursor?: string;
  };
  assert.equal(parsedLayout.truncated, true);
  assert.equal(parsedLayout.hasMore, true);
  assert.equal(parsedLayout.truncationReason, 'mcp-output-ceiling-64kib');
  assert.equal('nextCursor' in parsedLayout, false);
  assert.ok(parsedLayout.nodes.length > 0 && parsedLayout.nodes.length < 40);
  assert.equal(parsedLayout.projection.returnedNodes, parsedLayout.nodes.length);
  assert.equal(
    parsedLayout.projection.returnedTextUnits,
    parsedLayout.nodes.reduce((sum, n) => sum + n.text.length, 0),
  );
  assert.equal(parsedLayout.coverage.status, 'partial');
  assert.equal(parsedLayout.coverage.truncated, true);
  assert.ok(parsedLayout.coverage.missingReasons.includes('page-truncated'));
  assert.ok(parsedLayout.missingReasons.includes('page-truncated'));

  // 3. Oversized single-record payload falls back to bounded preview and omits nextCursor.
  const singleOversized = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      records: [makeSampleTextSnapshot('evt_single_huge', 'H'.repeat(80_000))],
      truncated: false,
      hasMore: true,
      nextCursor: 'stale-single-cursor',
    },
    'req-cursor-single-huge',
  );
  const rawSingleRpc = JSON.stringify({ jsonrpc: '2.0', id: 'req-cursor-single-huge', result: singleOversized });
  assert.ok(Buffer.byteLength(rawSingleRpc, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const parsedSingle = JSON.parse(singleOversized.content[0]!.text) as Record<string, unknown>;
  assert.equal(parsedSingle.truncated, true);
  assert.equal(parsedSingle.truncationReason, 'mcp-output-ceiling-64kib');
  assert.equal('nextCursor' in parsedSingle, false);

  // 4. Untrimmed response preserves nextCursor and truncation fields untouched.
  const untrimmed = buildBoundedToolResult(
    {
      safetyNote: UNTRUSTED_EVIDENCE_NOTE,
      records: bulkRecords.slice(0, 2),
      truncated: false,
      hasMore: true,
      nextCursor: 'valid-cursor-after-2',
    },
    'req-cursor-untrimmed',
  );
  const parsedUntrimmed = JSON.parse(untrimmed.content[0]!.text) as Record<string, unknown>;
  assert.equal(parsedUntrimmed.nextCursor, 'valid-cursor-after-2');
  assert.equal(parsedUntrimmed.truncated, false);
  assert.equal('truncationReason' in parsedUntrimmed, false);
});

test('stdio-proxy and CLI serve/stdio complete live round-trip over ephemeral-port http-server', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-stdio-test-'));
  const mockService = createMockHistoryService(dir);
  await mockService.initializeKey();
  mockService.seedObservation(makeSampleTextSnapshot('evt_stdio_1', 'Terminal workflow captured'));

  const abortController = new AbortController();
  const serveOut = new PassThrough();
  let bannerText = '';

  const servePromise = runCli(['serve', '--port', '0', '--data-dir', dir], {
    stdout: serveOut,
    stderr: new PassThrough(),
    signal: abortController.signal,
    createService: () => mockService,
  });

  // Wait for startup banner containing Web UI token URL and MCP HTTP URL.
  const { baseUrl, adminToken, mcpUrl } = await new Promise<{
    baseUrl: string;
    adminToken: string;
    mcpUrl: string;
  }>((resolveBanner, rejectBanner) => {
    const timeout = setTimeout(() => rejectBanner(new Error(`Timed out waiting for serve banner: ${bannerText}`)), 5000);
    serveOut.on('data', (chunk: Buffer) => {
      bannerText += chunk.toString('utf8');
      const webMatch = /^Web UI:\s+(http:\/\/127\.0\.0\.1:\d+)\/#token=([0-9a-f]{64})$/m.exec(bannerText);
      const mcpMatch = /^MCP HTTP:\s+(http:\/\/127\.0\.0\.1:\d+\/mcp)$/m.exec(bannerText);
      if (webMatch?.[1] && webMatch[2] && mcpMatch?.[1]) {
        clearTimeout(timeout);
        resolveBanner({
          baseUrl: webMatch[1],
          adminToken: webMatch[2],
          mcpUrl: mcpMatch[1],
        });
      }
    });
  });

  try {
    // Issue a client lease over HTTP Admin API.
    const createRes = await fetch(`${baseUrl}/api/leases`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${adminToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ label: 'stdio-client', scopes: ['read'], ttlMs: null }),
    });
    assert.equal(createRes.status, 201);
    const { token: clientToken, lease } = (await createRes.json()) as {
      token: string;
      lease: { id: string };
    };

    // Spawn real CLI `stdio` subprocess and run full JSON-RPC round-trip!
    const child = spawn(process.execPath, [join(REPO_ROOT, 'src/server/cli.ts'), 'stdio', '--url', mcpUrl], {
      cwd: REPO_ROOT,
      env: {
        ...process.env,
        COMPUTER_HISTORY_TOKEN: clientToken,
      },
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    const stdoutLines: string[] = [];
    let stdoutBuf = '';
    child.stdout.on('data', (chunk: Buffer) => {
      stdoutBuf += chunk.toString('utf8');
      const parts = stdoutBuf.split('\n');
      stdoutBuf = parts.pop() ?? '';
      for (const line of parts) {
        if (line.trim() !== '') stdoutLines.push(line);
      }
    });

    child.stdin.write(
      `${JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } })}\n`,
    );
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`);
    child.stdin.write(
      `${JSON.stringify({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'history_read', arguments: { id: 'evt_stdio_1' } },
      })}\n`,
    );
    child.stdin.end();

    const exitCode = await new Promise<number | null>((resolveExit) => {
      child.once('close', (code) => resolveExit(code));
    });
    assert.equal(exitCode, 0);
    // Notification produced no stdout line -> exactly 3 responses for ids 1, 2, 3.
    assert.equal(stdoutLines.length, 3);

    const r1 = JSON.parse(stdoutLines[0] ?? '{}') as { id: number; result: { serverInfo: { name: string } } };
    const r2 = JSON.parse(stdoutLines[1] ?? '{}') as { id: number; result: { tools: Array<{ name: string }> } };
    const r3 = JSON.parse(stdoutLines[2] ?? '{}') as {
      id: number;
      result: { content: Array<{ text: string }> };
    };
    assert.equal(r1.id, 1);
    assert.equal(r1.result.serverInfo.name, 'computer-history-mcp');
    assert.equal(r2.id, 2);
    assert.equal(r2.result.tools.length, 6);
    assert.equal(r3.id, 3);
    assert.match(r3.result.content[0]?.text ?? '', /Terminal workflow captured/);

    // Revoke lease and verify in-process runStdioProxy surfaces immediate 401 error without hanging.
    await fetch(`${baseUrl}/api/leases/${lease.id}`, {
      method: 'DELETE',
      headers: { Authorization: `Bearer ${adminToken}` },
    });

    const inStream = new PassThrough();
    const outStream = new PassThrough();
    let revokedOut = '';
    outStream.on('data', (c: Buffer) => {
      revokedOut += c.toString('utf8');
    });

    inStream.end(`${JSON.stringify({ jsonrpc: '2.0', id: 99, method: 'tools/list' })}\n`);
    await runStdioProxy({
      url: mcpUrl,
      token: clientToken,
      input: inStream,
      output: outStream,
      errorOutput: new PassThrough(),
    });

    const errResp = JSON.parse(revokedOut.trim()) as {
      id: number;
      error: { code: number; message: string; data?: { status: number } };
    };
    assert.equal(errResp.id, 99);
    assert.equal(errResp.error.code, -32001);
    assert.equal(errResp.error.data?.status, 401);
  } finally {
    abortController.abort();
    const serveExit = await servePromise;
    assert.equal(serveExit, 0);
    await rm(dir, { recursive: true, force: true });
  }
});

test('MCP history_reload enforces opt-in reload scope and handles collector and server modes', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-reload-'));
  const mockService = createMockHistoryService(dir);
  await mockService.initializeKey();
  await mockService.start({ captureScope: 'window' });

  let restartInvoked = 0;
  let resolveRestart!: () => void;
  const restartDone = new Promise<void>((resolveDone) => {
    resolveRestart = resolveDone;
  });

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    onRequestServerRestart: async () => {
      restartInvoked += 1;
      resolveRestart();
    },
  });

  try {
    const readPause = await srv.authStore.createLease({
      label: 'no-reload',
      scopes: ['read', 'pause'],
      ttlMs: null,
    });
    const reloadLease = await srv.authStore.createLease({
      label: 'opt-in-reloader',
      scopes: ['read', 'reload'],
      ttlMs: null,
    });

    // read+pause does not list history_reload and receives -32003 if calling it directly.
    const noReloadList = (await (
      await mcpPost(srv.mcpUrl, readPause.token, { jsonrpc: '2.0', id: 1, method: 'tools/list' })
    ).json()) as { result: { tools: Array<{ name: string }> } };
    assert.equal(
      noReloadList.result.tools.some((t) => t.name === 'history_reload'),
      false,
    );

    const denied = (await (
      await mcpPost(srv.mcpUrl, readPause.token, {
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'history_reload', arguments: { mode: 'collector' } },
      })
    ).json()) as { error?: { code: number } };
    assert.equal(denied.error?.code, -32003);

    // Opt-in reload lease sees history_reload in tools/list.
    const reloadList = (await (
      await mcpPost(srv.mcpUrl, reloadLease.token, { jsonrpc: '2.0', id: 3, method: 'tools/list' })
    ).json()) as { result: { tools: Array<{ name: string }> } };
    assert.deepEqual(
      reloadList.result.tools.map((t) => t.name),
      [
        'history_status',
        'history_search',
        'history_read',
        'history_layout',
        'history_layout_guide',
        'history_chat_stream',
        'history_reload',
      ],
    );

    // Invalid mode returns -32602.
    const badMode = (await (
      await mcpPost(srv.mcpUrl, reloadLease.token, {
        jsonrpc: '2.0',
        id: 4,
        method: 'tools/call',
        params: { name: 'history_reload', arguments: { mode: 'invalid' } },
      })
    ).json()) as { error?: { code: number } };
    assert.equal(badMode.error?.code, -32602);

    // Default mode ('collector') reloads running collector and preserves running state.
    const colReload = (await (
      await mcpPost(srv.mcpUrl, reloadLease.token, {
        jsonrpc: '2.0',
        id: 5,
        method: 'tools/call',
        params: { name: 'history_reload', arguments: {} },
      })
    ).json()) as { result: { content: Array<{ text: string }>; isError?: boolean } };
    assert.notEqual(colReload.result.isError, true);
    const colPayload = JSON.parse(colReload.result.content[0]?.text ?? '{}') as {
      ok: boolean;
      mode: string;
      restarted: boolean;
      resumed: boolean;
      status: { state: string };
    };
    assert.equal(colPayload.ok, true);
    assert.equal(colPayload.mode, 'collector');
    assert.equal(colPayload.restarted, true);
    assert.equal(colPayload.resumed, true);
    assert.equal(colPayload.status.state, 'running');

    // Mode 'server' returns ok + resumed=true and triggers restart callback after flush.
    const srvReload = (await (
      await mcpPost(srv.mcpUrl, reloadLease.token, {
        jsonrpc: '2.0',
        id: 6,
        method: 'tools/call',
        params: { name: 'history_reload', arguments: { mode: 'server' } },
      })
    ).json()) as { result: { content: Array<{ text: string }>; isError?: boolean } };
    assert.notEqual(srvReload.result.isError, true);
    assert.deepEqual(JSON.parse(srvReload.result.content[0]?.text ?? '{}'), {
      ok: true,
      mode: 'server',
      restarted: true,
      resumed: true,
    });
    await restartDone;
    assert.equal(restartInvoked, 1);
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('restart-resume.json enforces 0600 permissions, immediate unlink, TTL expiry, symlink rejection, and worker handoff', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-restart-handoff-'));
  try {
    const scope = {
      applicationScope: 'allowlist' as const,
      allowedApplicationIds: ['com.tencent.xinWeChat'],
      excludedApplicationIds: ['com.apple.Safari'],
      allowBrowserContent: false,
      fieldSecurity: 'denylist' as const,
      axCompatibility: true,
      textMarkers: true,
      captureScope: 'window' as const,
      maxTreeNodes: 48,
      inputText: true,
      selectionCapture: true,
      inputActivity: true,
      menuActions: true,
      textRange: 'prefix' as const,
      maxTextCodeUnits: 4096,
      sampleIntervalMs: 1000,
      visualFallbackApplicationIds: [],
      visualOcrLanguages: ['en-US' as const],
    };

    // 1. writeRestartResume creates 0600 file; consumeRestartResume reads and immediately unlinks.
    const now = 1_700_000_000_000;
    await writeRestartResume(dir, scope, now);
    const resumePath = join(dir, RESTART_RESUME_FILENAME);
    if (process.platform !== 'win32') {
      const info = await stat(resumePath);
      assert.equal(info.mode & 0o777, 0o600);
    }
    const consumed = await consumeRestartResume(dir, now + 5_000);
    assert.deepEqual(consumed, scope);
    await assert.rejects(lstat(resumePath), { code: 'ENOENT' });
    assert.equal(await consumeRestartResume(dir, now + 5_000), null);

    // 2. Expired TTL (> 30s) returns null AND still immediately unlinks the file.
    await writeRestartResume(dir, scope, now);
    assert.equal(await consumeRestartResume(dir, now + 31_000), null);
    await assert.rejects(lstat(resumePath), { code: 'ENOENT' });

    // 3. Symlinked restart-resume.json is refused without following.
    const outsideTarget = join(dir, 'outside-scope.json');
    await writeFile(outsideTarget, JSON.stringify({ activeScope: scope, expiresAtMs: now + 30_000 }), 'utf8');
    let createdResumeSymlink = true;
    try {
      await symlink(outsideTarget, resumePath);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      if (process.platform === 'win32' && (code === 'EPERM' || code === 'EACCES')) {
        createdResumeSymlink = false;
      } else {
        throw err;
      }
    }
    if (createdResumeSymlink) {
      assert.equal(await consumeRestartResume(dir, now + 1_000), null);
      await rm(resumePath);
    }

    // 4. Worker mode self-restart while running writes restart-resume.json, exits 75, and next worker resumes exact scope.
    const mock1 = createMockHistoryService(dir);
    await mock1.initializeKey();
    await mock1.start({
      applicationScope: 'allowlist',
      allowedApplicationIds: ['com.tencent.xinWeChat'],
      captureScope: 'region',
    });

    const out1 = new PassThrough();
    let banner1 = '';
    const worker1Promise = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
      stdout: out1,
      stderr: new PassThrough(),
      createService: () => mock1,
    });
    const info1 = await new Promise<{ baseUrl: string; adminToken: string }>((resolveBanner, rejectBanner) => {
      const timeout = setTimeout(() => rejectBanner(new Error(`Worker 1 banner timeout: ${banner1}`)), 5000);
      out1.on('data', (chunk: Buffer) => {
        banner1 += chunk.toString('utf8');
        const m = /^Web UI:\s+(http:\/\/127\.0\.0\.1:\d+)\/#token=([0-9a-f]{64})$/m.exec(banner1);
        if (m?.[1] && m[2]) {
          clearTimeout(timeout);
          resolveBanner({ baseUrl: m[1], adminToken: m[2] });
        }
      });
    });

    const restartRes = await fetch(`${info1.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${info1.adminToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ mode: 'server' }),
    });
    assert.equal(restartRes.status, 202);
    assert.deepEqual(await restartRes.json(), {
      ok: true,
      mode: 'server',
      restarted: true,
      resumed: true,
    });
    assert.equal(await worker1Promise, RESTART_EXIT_CODE);
    assert.equal(mock1.closed, true);

    // Boot worker 2: consumes & unlinks restart-resume.json and automatically starts exact prior scope.
    const mock2 = createMockHistoryService(dir);
    const ac2 = new AbortController();
    const out2 = new PassThrough();
    let banner2 = '';
    const worker2Promise = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
      stdout: out2,
      stderr: new PassThrough(),
      signal: ac2.signal,
      createService: () => mock2,
    });
    const info2 = await new Promise<{ baseUrl: string; adminToken: string }>((resolveBanner, rejectBanner) => {
      const timeout = setTimeout(() => rejectBanner(new Error(`Worker 2 banner timeout: ${banner2}`)), 5000);
      out2.on('data', (chunk: Buffer) => {
        banner2 += chunk.toString('utf8');
        const m = /^Web UI:\s+(http:\/\/127\.0\.0\.1:\d+)\/#token=([0-9a-f]{64})$/m.exec(banner2);
        if (m?.[1] && m[2]) {
          clearTimeout(timeout);
          resolveBanner({ baseUrl: m[1], adminToken: m[2] });
        }
      });
    });

    // File must already be unlinked on boot, and service resumed with exact prior scope.
    await assert.rejects(lstat(resumePath), { code: 'ENOENT' });
    const resumedStatus = await mock2.status();
    assert.equal(resumedStatus.state, 'running');
    assert.equal(resumedStatus.activeScope?.applicationScope, 'allowlist');
    assert.deepEqual(resumedStatus.activeScope?.allowedApplicationIds, ['com.tencent.xinWeChat']);
    assert.equal(resumedStatus.activeScope?.captureScope, 'region');

    // Pause capture, then trigger server restart -> must NOT write restart-resume.json and must exit 75.
    await mock2.pause();
    const pausedRestartRes = await fetch(`${info2.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${info2.adminToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ mode: 'server' }),
    });
    assert.equal(pausedRestartRes.status, 202);
    assert.deepEqual(await pausedRestartRes.json(), {
      ok: true,
      mode: 'server',
      restarted: true,
      resumed: false,
    });
    assert.equal(await worker2Promise, RESTART_EXIT_CODE);
    await assert.rejects(lstat(resumePath), { code: 'ENOENT' });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('CLI serve supervisor respawns worker on exit code 75 and forwards SIGTERM cleanly', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-supervisor-test-'));
  const port = await new Promise<number>((resolvePort, rejectPort) => {
    const probe = createNetServer();
    probe.once('error', rejectPort);
    probe.listen(0, '127.0.0.1', () => {
      const addr = probe.address() as AddressInfo;
      probe.close(() => resolvePort(addr.port));
    });
  });

  const child = spawn(
    process.execPath,
    [join(REPO_ROOT, 'src/server/cli.ts'), 'serve', '--port', String(port), '--data-dir', dir],
    {
      cwd: REPO_ROOT,
      stdio: ['ignore', 'pipe', 'pipe'],
    },
  );

  let output = '';
  const waitForBannerCount = (expected: number): Promise<string> =>
    new Promise((resolveBanner, rejectBanner) => {
      const check = () => {
        const matches = [...output.matchAll(/^Web UI:\s+http:\/\/127\.0\.0\.1:\d+\/#token=([0-9a-f]{64})$/gm)];
        if (matches.length >= expected) {
          clearTimeout(timeout);
          child.stdout.off('data', onData);
          resolveBanner(matches[expected - 1]![1]!);
        }
      };
      const onData = (chunk: Buffer) => {
        output += chunk.toString('utf8');
        check();
      };
      const timeout = setTimeout(
        () => rejectBanner(new Error(`Timed out waiting for banner #${expected}: ${output}`)),
        10_000,
      );
      child.stdout.on('data', onData);
      check();
    });

  try {
    const adminToken = await waitForBannerCount(1);
    const baseUrl = `http://127.0.0.1:${port}`;

    const reloadRes = await fetch(`${baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${adminToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ mode: 'server' }),
    });
    assert.equal(reloadRes.status, 202);
    assert.deepEqual(await reloadRes.json(), {
      ok: true,
      mode: 'server',
      restarted: true,
      resumed: false,
    });

    // Supervisor catches exit 75 and respawns a fresh worker on the same port.
    const secondToken = await waitForBannerCount(2);
    assert.equal(secondToken, adminToken);

    const statusRes = await fetch(`${baseUrl}/api/auth/check`, {
      headers: { Authorization: `Bearer ${adminToken}` },
    });
    assert.equal(statusRes.status, 200);
    assert.deepEqual(await statusRes.json(), { authenticated: true });

    const exitPromise = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolveExit) => {
      child.once('exit', (code, signal) => resolveExit({ code, signal }));
    });
    child.kill('SIGTERM');
    const exited = await exitPromise;
    if (process.platform === 'win32') {
      assert.ok(exited.code !== null || exited.signal !== null);
      // On Windows, SIGTERM terminates the supervisor via TerminateProcess;
      // verify the --worker observed IPC disconnect and closed its HTTP listener promptly.
      const deadline = Date.now() + 2_000;
      let listenerClosed = false;
      while (Date.now() < deadline) {
        try {
          await fetch(`${baseUrl}/api/auth/check`, {
            headers: { Authorization: `Bearer ${adminToken}` },
          });
        } catch {
          listenerClosed = true;
          break;
        }
        await new Promise((resolveDelay) => setTimeout(resolveDelay, 50));
      }
      assert.equal(listenerClosed, true, 'worker HTTP listener should close promptly after supervisor terminates');
    } else {
      assert.equal(exited.code, 0);
    }
  } finally {
    if (child.exitCode === null && child.signalCode === null) {
      child.kill('SIGKILL');
    }
    await rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
  }
});

test('MCP history_status coalesces concurrent permission checks, sanitizes error codes, and never blocks on storageInitProgress', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-perm-hardening-'));
  const authStore = await AuthStore.open({ dataDir: dir });
  const baseService = createMockHistoryService(dir);
  await baseService.initializeKey();

  let initializing = false;
  let permCheckCount = 0;
  let permBehavior: 'slow-ok' | 'unsafe-code' | 'sync-throw' | 'timeout-code' = 'slow-ok';
  let releaseSlowCheck: (() => void) | null = null;

  const customService = {
    ...baseService,
    async status() {
      const base = await baseService.status();
      if (initializing) {
        return {
          ...base,
          storageInitProgress: {
            phase: 'loading' as const,
            segmentsLoaded: 1,
            segmentsTotal: 4,
            bytesLoaded: 1024,
            bytesTotal: 4096,
          },
        };
      }
      return base;
    },
    checkPermissions() {
      permCheckCount += 1;
      if (permBehavior === 'sync-throw') {
        const err = new Error('sync boom') as Error & { code?: string };
        err.code = 'RAW_LEAK:/private/secret';
        throw err;
      }
      if (permBehavior === 'unsafe-code') {
        const err = new Error('unsafe') as Error & { code?: string };
        err.code = 'ENOENT:/Users/alice/secret';
        return Promise.reject(err);
      }
      if (permBehavior === 'timeout-code') {
        const err = new Error('timed out') as Error & { code?: string };
        err.code = 'permission-action-timeout';
        return Promise.reject(err);
      }
      return new Promise<Awaited<ReturnType<typeof baseService.checkPermissions>>>((resolveCheck) => {
        releaseSlowCheck = () => {
          void baseService.checkPermissions().then(resolveCheck);
        };
      });
    },
  };

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    authStore,
    service: customService,
  });

  try {
    const { token } = await authStore.createLease({ label: 'perm-test', scopes: ['read'], ttlMs: null });
    const callStatus = async (id: number) => {
      const res = await mcpPost(srv.mcpUrl, token, {
        jsonrpc: '2.0',
        id,
        method: 'tools/call',
        params: { name: 'history_status', arguments: {} },
      });
      assert.equal(res.status, 200);
      const body = (await res.json()) as { result: { content: Array<{ text: string }> } };
      return JSON.parse(body.result.content[0]?.text ?? '{}') as {
        permissions?: {
          accessibility: string;
          screenRecording: string;
          desktopStatus: string;
          desktopReason: string;
        };
      };
    };

    // 1. storageInitProgress active with cold cache returns honest 'storage-initializing' without invoking checkPermissions.
    initializing = true;
    const initPayload = await callStatus(1);
    assert.equal(permCheckCount, 0);
    assert.equal(initPayload.permissions?.desktopReason, 'storage-initializing');
    assert.equal(initPayload.permissions?.screenRecording, 'unknown');

    // 2. Concurrent history_status calls coalesce into a single in-flight checkPermissions call.
    initializing = false;
    const p1 = callStatus(2);
    const p2 = callStatus(3);
    for (let i = 0; i < 20 && !releaseSlowCheck; i++) {
      await new Promise((r) => setTimeout(r, 5));
    }
    assert.equal(permCheckCount, 1);
    releaseSlowCheck!();
    const [r1, r2] = await Promise.all([p1, p2]);
    assert.equal(permCheckCount, 1);
    assert.equal(r1.permissions?.screenRecording, 'granted');
    assert.equal(r2.permissions?.screenRecording, 'granted');

    // 3. Separate handler instance verifies unsafe error.code sanitization and synchronous throws.
    for (const [behavior, expectedReason] of [
      ['unsafe-code', 'permission-helper-unavailable'],
      ['sync-throw', 'permission-helper-unavailable'],
      ['timeout-code', 'permission-action-timeout'],
    ] as const) {
      permBehavior = behavior;
      const errSrv = await startHttpServer({
        dataDir: dir,
        port: 0,
        authStore,
        service: customService,
      });
      try {
        const res = await mcpPost(errSrv.mcpUrl, token, {
          jsonrpc: '2.0',
          id: 10,
          method: 'tools/call',
          params: { name: 'history_status', arguments: {} },
        });
        assert.equal(res.status, 200);
        const body = (await res.json()) as { result: { content: Array<{ text: string }> } };
        const parsed = JSON.parse(body.result.content[0]?.text ?? '{}') as {
          permissions?: { desktopReason: string; screenRecording: string };
        };
        assert.equal(parsed.permissions?.desktopReason, expectedReason);
        assert.equal(parsed.permissions?.screenRecording, 'unknown');

        // During storageInitializing, a degraded error cache must NOT be reused instead of 'storage-initializing'.
        initializing = true;
        const initRes = await mcpPost(errSrv.mcpUrl, token, {
          jsonrpc: '2.0',
          id: 11,
          method: 'tools/call',
          params: { name: 'history_status', arguments: {} },
        });
        const initBody = (await initRes.json()) as { result: { content: Array<{ text: string }> } };
        const initParsed = JSON.parse(initBody.result.content[0]?.text ?? '{}') as {
          permissions?: { desktopReason: string };
        };
        assert.equal(initParsed.permissions?.desktopReason, 'storage-initializing');
        initializing = false;
      } finally {
        await errSrv.close();
      }
    }
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});
