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
import { createHistoryService } from '../../src/host/service/history-service.ts';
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
import {
  projectCompactSearchRecord,
  safeUnicodeWindow,
} from '../../src/server/mcp-projection.ts';
import { runStdioProxy } from '../../src/server/stdio-proxy.ts';
import type { Observation } from '../../src/shared/protocol/generated.ts';
import { MemoryKeyProvider } from '../../src/storage/key-provider.ts';
import { SegmentStore } from '../../src/storage/segment-store.ts';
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
      inputSchema?: { properties?: Record<string, { type?: string; enum?: string[] }> };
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
    const statusSpec = readToolSpecs.find((t) => t.name === 'history_status');
    assert.equal(statusSpec?.inputSchema?.properties?.verbose?.type, 'boolean');
    const searchSpec = readToolSpecs.find((t) => t.name === 'history_search');
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('exception'));
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('discarded'));
    assert.ok(searchSpec?.inputSchema?.properties?.kind?.enum?.includes('menu'));
    assert.deepEqual(searchSpec?.inputSchema?.properties?.view?.enum, ['compact', 'full']);
    assert.deepEqual(searchSpec?.inputSchema?.properties?.textView?.enum, ['full', 'delta']);
    const readSpec = readToolSpecs.find((t) => t.name === 'history_read');
    assert.deepEqual(readSpec?.inputSchema?.properties?.view?.enum, ['compact', 'full']);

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

    // 2) Oversized multi-record history_search(view: 'full') trims trailing records to fit <= 65536 bytes.
    const searchRes = await mcpPost(srv.mcpUrl, token, {
      jsonrpc: '2.0',
      id: 'search-bulk-1',
      method: 'tools/call',
      params: { name: 'history_search', arguments: { text: 'bulk-match-', limit: 45, view: 'full' } },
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

    // 3) Default view ('compact') fits all 45 bulk records far under 64 KiB without truncating the page.
    const compactBulkRes = await mcpPost(srv.mcpUrl, token, {
      jsonrpc: '2.0',
      id: 'search-bulk-compact',
      method: 'tools/call',
      params: { name: 'history_search', arguments: { text: 'bulk-match-', limit: 45 } },
    });
    assert.equal(compactBulkRes.status, 200);
    const rawCompactBulk = await compactBulkRes.text();
    const compactBulkInnerText =
      (JSON.parse(rawCompactBulk) as { result: { content: Array<{ text: string }> } }).result.content[0]?.text ?? '{}';
    assert.ok(Buffer.byteLength(rawCompactBulk, 'utf8') < 40_000);
    assert.ok(Buffer.byteLength(compactBulkInnerText, 'utf8') < 32_000);
    const parsedCompactBulk = JSON.parse(compactBulkInnerText) as {
      records: Array<{ payload: { matchedExcerpt?: string; textTruncated?: boolean } }>;
      truncated: boolean;
      hasMore: boolean;
    };
    assert.equal(parsedCompactBulk.records.length, 45);
    assert.equal(parsedCompactBulk.truncated, false);
    assert.equal(parsedCompactBulk.hasMore, false);
    assert.equal(parsedCompactBulk.records[0]?.payload.textTruncated, true);
    assert.ok(parsedCompactBulk.records[0]?.payload.matchedExcerpt?.includes('bulk-match-'));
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

test('MCP history_status, history_search, and history_read compact defaults shrink payloads, separate pagination from truncation, and preserve full drill-down', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-compact-'));
  const keyProvider = new MemoryKeyProvider();
  (await keyProvider.getOrCreateKey()).fill(0);
  const baseTime = Date.now() - 60_000;

  const makeRichSurfaceObs = (seq: number, captureTruncated: boolean): Observation => {
    const timeMs = baseTime + seq * 1000;
    const nodes = Array.from({ length: 80 }, (_, idx) => ({
      id: `n_${idx}`,
      ...(idx > 0 ? { parentId: 'n_0' } : {}),
      role: (idx === 0 ? 'container' : idx === 1 ? 'editable' : 'text') as 'container' | 'editable' | 'text',
      axRole: idx === 0 ? 'AXWindow' : idx === 1 ? 'AXTextArea' : 'AXStaticText',
      text:
        idx === 1
          ? `Focused editor line for frame ${seq}`
          : idx >= 2 && idx <= 8
            ? `Match item #${idx} NEEDLE_NODE in frame ${seq} with context ${'M'.repeat(40)}`
            : idx % 3 === 0
              ? 'Repeated Toolbar Label'
              : `Panel cell ${idx} for snapshot ${seq} details`,
      ...(idx === 1 ? { focused: true } : {}),
      observedAtMs: timeMs,
      bounds: { x: 12, y: idx * 20, width: 640, height: 18 },
      boundsObservedAtMs: timeMs,
    }));

    return {
      protocolVersion: 1,
      type: 'observation',
      eventId: `inst-compact:${seq}`,
      instanceId: 'inst-compact',
      seq,
      eventTimeMs: timeMs,
      monotonicMs: seq * 100,
      target: {
        kind: 'resolved',
        identity: {
          deviceId: 'compact-device',
          osSessionId: 'audit-1',
          desktopId: 'console-audit-1',
          processId: 4321,
          processStartTime: '2026-12-27T00:00:00Z',
          applicationId: 'com.apple.TextEdit',
          windowId: 'win-compact-1',
          windowGeneration: 1,
        },
      },
      stamp: {
        captureEpoch: 1,
        foregroundGeneration: 1,
        focusGeneration: 1,
        policyRevision: 1,
      },
      actor: 'unknown',
      relatedActionIds: [],
      payload: {
        kind: 'surface.snapshot',
        snapshotId: `snap-compact-${seq}`,
        surfaceId: 'surf-compact-1',
        revision: seq,
        source: 'ax.tree',
        scope: 'window',
        mode: 'full',
        consistency: 'non-atomic',
        geometry: {
          coordinateSpace: 'window-top-left-point',
          windowSize: { width: 1280, height: 840 },
          observedAtMs: timeMs,
        },
        nodes,
        captureStartMs: timeMs - 5,
        captureEndMs: timeMs,
        coverage: {
          status: captureTruncated ? 'partial' : 'complete',
          truncated: captureTruncated,
          missingReasons: captureTruncated ? ['node-budget'] : [],
        },
        gate: {
          secure: 'safe',
          privateState: 'normal',
          policyRevision: 1,
        },
      },
    };
  };

  // Seed real SegmentStore with 25 80-node surface snapshots + 1 long astral-surrogate text snapshot.
  const store = await SegmentStore.open({ root: dir, keyProvider, clock: () => baseTime + 40_000 });
  const deepDoc =
    `${'\u{20BB7}a'.repeat(300)} BEFORE_MATCH DEEP_NEEDLE AFTER_MATCH ${'\u{20BB7}b'.repeat(300)}`;
  try {
    for (let seq = 1; seq <= 25; seq += 1) {
      await store.append(makeRichSurfaceObs(seq, seq === 1));
    }
    const textObs: Observation = {
      protocolVersion: 1,
      type: 'observation',
      eventId: 'inst-compact:26',
      instanceId: 'inst-compact',
      seq: 26,
      eventTimeMs: baseTime + 26_000,
      monotonicMs: 2600,
      target: {
        kind: 'resolved',
        identity: {
          deviceId: 'compact-device',
          osSessionId: 'audit-1',
          desktopId: 'console-audit-1',
          processId: 4321,
          processStartTime: '2026-12-27T00:00:00Z',
          applicationId: 'com.apple.Notes',
          windowId: 'win-notes-1',
          windowGeneration: 1,
        },
      },
      stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
      actor: 'unknown',
      relatedActionIds: [],
      payload: {
        kind: 'text.snapshot',
        snapshotId: 'snap-text-deep',
        editSessionId: 'edit-deep',
        nodeId: 'editor-1',
        source: 'ax.value',
        scope: 'field',
        valueState: 'read',
        text: deepDoc,
        range: { unit: 'utf16', start: 0, length: deepDoc.length },
        totalLength: deepDoc.length,
        composition: 'not-composing',
        captureStartMs: baseTime + 25_990,
        captureEndMs: baseTime + 26_000,
        coverage: { status: 'complete', truncated: false, missingReasons: [] },
        gate: { secure: 'safe', privateState: 'normal', policyRevision: 1 },
      },
    };
    await store.append(textObs);
  } finally {
    await store.close();
  }

  const service = createHistoryService({
    dataRoot: dir,
    keyProvider,
    platform: 'darwin',
  });
  await service.initializeKey();
  const srv = await startHttpServer({ dataDir: dir, port: 0, service });

  try {
    const { token } = await srv.authStore.createLease({ label: 'compact-reader', scopes: ['read'], ttlMs: null });
    const callTool = async (name: string, args: Record<string, unknown>) => {
      const res = await mcpPost(srv.mcpUrl, token, {
        jsonrpc: '2.0',
        id: `${name}-${Math.random()}`,
        method: 'tools/call',
        params: { name, arguments: args },
      });
      assert.equal(res.status, 200);
      return (await res.json()) as {
        result?: { content?: Array<{ text: string }>; isError?: boolean };
        error?: { code: number; message: string };
      };
    };

    // 1. history_status default (slim) vs verbose: true.
    const slimStatusRpc = await callTool('history_status', {});
    const slimStatusText = slimStatusRpc.result!.content![0]!.text;
    const slimStatus = JSON.parse(slimStatusText) as Record<string, unknown>;
    assert.equal('adapters' in slimStatus, false);
    assert.equal('mandatoryExcludedApplicationIds' in slimStatus, false);
    assert.equal((slimStatus.storage as { records: number }).records, 26);

    const verboseStatusRpc = await callTool('history_status', { verbose: true });
    const verboseStatusText = verboseStatusRpc.result!.content![0]!.text;
    const verboseStatus = JSON.parse(verboseStatusText) as Record<string, unknown>;
    assert.ok(Array.isArray(verboseStatus.adapters) && (verboseStatus.adapters as unknown[]).length > 0);
    assert.ok(
      Array.isArray(verboseStatus.mandatoryExcludedApplicationIds) &&
        (verboseStatus.mandatoryExcludedApplicationIds as unknown[]).length > 0,
    );
    assert.ok(
      Buffer.byteLength(slimStatusText, 'utf8') < Buffer.byteLength(verboseStatusText, 'utf8') * 0.4,
      `Slim status (${Buffer.byteLength(slimStatusText, 'utf8')} B) should be <40% of verbose (${Buffer.byteLength(verboseStatusText, 'utf8')} B)`,
    );

    const badVerbose = await callTool('history_status', { verbose: 'true' });
    assert.equal(badVerbose.error?.code, -32602);

    // 2. history_search(kind: 'surface', limit: 2) default view='compact' stays tiny and sets truncated=false.
    const surface2Rpc = await callTool('history_search', { kind: 'surface', limit: 2 });
    const surface2Text = surface2Rpc.result!.content![0]!.text;
    assert.ok(
      Buffer.byteLength(surface2Text, 'utf8') < 2500,
      `Expected <2.5 KB for 2 compact 80-node surfaces, got ${Buffer.byteLength(surface2Text, 'utf8')} B`,
    );
    const surface2 = JSON.parse(surface2Text) as {
      records: Array<Record<string, unknown>>;
      truncated: boolean;
      hasMore: boolean;
      nextCursor?: string;
      bytes: number;
    };
    assert.equal(surface2.records.length, 2);
    assert.equal(surface2.hasMore, true);
    assert.equal(surface2.truncated, false);
    assert.ok(typeof surface2.nextCursor === 'string' && surface2.nextCursor.length > 0);
    assert.equal(surface2.bytes, Buffer.byteLength(surface2Text, 'utf8'));

    const rec0 = surface2.records[0]!;
    const p0 = rec0.payload as Record<string, unknown>;
    assert.equal(rec0.applicationId, 'com.apple.TextEdit');
    assert.equal(rec0.windowId, 'win-compact-1');
    assert.equal('protocolVersion' in rec0, false);
    assert.equal('stamp' in rec0, false);
    assert.equal('target' in rec0, false);
    assert.equal('nodes' in p0, false);
    assert.equal('gate' in p0, false);
    assert.equal(p0.kind, 'surface.snapshot');
    assert.equal(p0.snapshotId, 'snap-compact-1');
    assert.equal(p0.nodeCount, 80);
    assert.deepEqual(p0.windowSize, { width: 1280, height: 840 });
    assert.equal(p0.captureTruncated, true);
    assert.equal(p0.focusedText, 'Focused editor line for frame 1');
    assert.equal(typeof p0.textPreview, 'string');
    assert.equal(p0.textPreviewTruncated, true);
    // Repeated label should appear only once in deduplicated textPreview.
    const previewText = p0.textPreview as string;
    assert.equal(previewText.split('Repeated Toolbar Label').length - 1 <= 1, true);

    const p1 = surface2.records[1]!.payload as Record<string, unknown>;
    assert.equal('captureTruncated' in p1, false);

    // 3. Default limit (omitted) returns 20 compact surfaces cleanly with truncated=false and paginates to page 2.
    const defaultPage1Rpc = await callTool('history_search', { kind: 'surface' });
    const defaultPage1Text = defaultPage1Rpc.result!.content![0]!.text;
    assert.ok(Buffer.byteLength(defaultPage1Text, 'utf8') < 25_000);
    const defaultPage1 = JSON.parse(defaultPage1Text) as {
      records: Array<{ eventId: string }>;
      truncated: boolean;
      hasMore: boolean;
      nextCursor?: string;
    };
    assert.equal(defaultPage1.records.length, 20);
    assert.equal(defaultPage1.hasMore, true);
    assert.equal(defaultPage1.truncated, false);
    assert.ok(defaultPage1.nextCursor);

    const defaultPage2Rpc = await callTool('history_search', {
      kind: 'surface',
      cursor: defaultPage1.nextCursor,
    });
    const defaultPage2 = JSON.parse(defaultPage2Rpc.result!.content![0]!.text) as {
      records: Array<{ eventId: string }>;
      truncated: boolean;
      hasMore: boolean;
    };
    assert.equal(defaultPage2.records.length, 5);
    assert.equal(defaultPage2.hasMore, false);
    assert.equal(defaultPage2.truncated, false);

    // 4. Cross-view cursor replay (compact cursor reused under view='full') is rejected cleanly.
    const crossViewRpc = await callTool('history_search', {
      kind: 'surface',
      view: 'full',
      cursor: defaultPage1.nextCursor,
    });
    assert.equal(crossViewRpc.result?.isError, true);

    // 5. view='full' on 25 rich 80-node surfaces hits the 48 KiB raw budget and reports truncated=true.
    const fullSurfaceRpc = await callTool('history_search', { kind: 'surface', limit: 20, view: 'full' });
    const fullSurface = JSON.parse(fullSurfaceRpc.result!.content![0]!.text) as {
      records: Array<{ protocolVersion: number; payload: { nodes: unknown[] } }>;
      truncated: boolean;
      hasMore: boolean;
    };
    assert.ok(fullSurface.records.length >= 1 && fullSurface.records.length < 20);
    assert.equal(fullSurface.truncated, true);
    assert.equal(fullSurface.hasMore, true);
    assert.equal(fullSurface.records[0]?.protocolVersion, 1);
    assert.equal(fullSurface.records[0]?.payload.nodes.length, 80);

    // 6. Substring query against surface populates bounded matchedNodes (cap 5 + matchedNodeCount).
    const needleSurfaceRpc = await callTool('history_search', {
      kind: 'surface',
      text: 'NEEDLE_NODE',
      limit: 1,
    });
    const needleSurface = JSON.parse(needleSurfaceRpc.result!.content![0]!.text) as {
      records: Array<{
        payload: {
          matchedNodes?: Array<{ id: string; role: string; text: string }>;
          matchedNodeCount?: number;
        };
      }>;
    };
    assert.equal(needleSurface.records[0]?.payload.matchedNodes?.length, 5);
    assert.equal(needleSurface.records[0]?.payload.matchedNodeCount, 7);
    assert.equal(needleSurface.records[0]?.payload.matchedNodes?.[0]?.id, 'n_2');
    assert.ok(needleSurface.records[0]?.payload.matchedNodes?.[0]?.text.includes('NEEDLE_NODE'));

    // 7. Substring query against long astral-surrogate text snapshot yields well-formed centered matchedExcerpt.
    const deepTextRpc = await callTool('history_search', { kind: 'text', text: 'DEEP_NEEDLE' });
    const deepText = JSON.parse(deepTextRpc.result!.content![0]!.text) as {
      records: Array<{
        payload: { matchedExcerpt?: string; text?: string; textTruncated?: boolean; totalLength?: number };
      }>;
    };
    const deepPayload = deepText.records[0]!.payload;
    assert.equal(deepPayload.text, undefined);
    assert.equal(deepPayload.textTruncated, true);
    assert.equal(deepPayload.totalLength, deepDoc.length);
    assert.ok(deepPayload.matchedExcerpt?.includes('DEEP_NEEDLE'));
    assert.equal(deepPayload.matchedExcerpt?.startsWith('…'), true);
    assert.equal(deepPayload.matchedExcerpt?.endsWith('…'), true);
    assert.equal(deepPayload.matchedExcerpt?.isWellFormed(), true);

    // 8. history_read default (denoised) preserves 100% full text and all 80 surface nodes while stripping noise.
    const readTextCompactRpc = await callTool('history_read', { id: 'inst-compact:26' });
    const readTextCompact = JSON.parse(readTextCompactRpc.result!.content![0]!.text) as {
      found: boolean;
      record: Record<string, unknown>;
    };
    assert.equal(readTextCompact.found, true);
    assert.equal(readTextCompact.record.applicationId, 'com.apple.Notes');
    assert.equal(readTextCompact.record.processId, 4321);
    assert.equal('protocolVersion' in readTextCompact.record, false);
    assert.equal('stamp' in readTextCompact.record, false);
    assert.equal((readTextCompact.record.payload as Record<string, unknown>).text, deepDoc);
    assert.equal('gate' in (readTextCompact.record.payload as Record<string, unknown>), false);

    const readSurfCompactRpc = await callTool('history_read', { id: 'snap-compact-1' });
    const readSurfCompactText = readSurfCompactRpc.result!.content![0]!.text;
    const readSurfCompact = JSON.parse(readSurfCompactText) as {
      found: boolean;
      record: { payload: { nodes: Array<Record<string, unknown>>; windowSize: { width: number; height: number } } };
    };
    assert.equal(readSurfCompact.found, true);
    assert.equal(readSurfCompact.record.payload.nodes.length, 80);
    assert.deepEqual(readSurfCompact.record.payload.windowSize, { width: 1280, height: 840 });
    assert.equal(readSurfCompact.record.payload.nodes[1]?.role, 'AXTextArea');
    assert.equal(readSurfCompact.record.payload.nodes[1]?.roleCategory, 'editable');
    assert.equal('observedAtMs' in readSurfCompact.record.payload.nodes[1]!, false);
    assert.equal('boundsObservedAtMs' in readSurfCompact.record.payload.nodes[1]!, false);

    const readSurfFullRpc = await callTool('history_read', { id: 'snap-compact-1', view: 'full' });
    const readSurfFullText = readSurfFullRpc.result!.content![0]!.text;
    const readSurfFull = JSON.parse(readSurfFullText) as {
      found: boolean;
      record: Observation;
    };
    assert.equal(readSurfFull.found, true);
    assert.equal(readSurfFull.record.protocolVersion, 1);
    assert.equal(readSurfFull.record.payload.kind, 'surface.snapshot');
    assert.ok(
      Buffer.byteLength(readSurfCompactText, 'utf8') < Buffer.byteLength(readSurfFullText, 'utf8') * 0.78,
      `Denoised read (${Buffer.byteLength(readSurfCompactText, 'utf8')} B) should shrink raw read (${Buffer.byteLength(readSurfFullText, 'utf8')} B)`,
    );

    // 9. Invalid view parameter and unknown arguments return JSON-RPC -32602 without echoing huge values.
    const hugeBadView = await callTool('history_search', { view: 'x'.repeat(2000) });
    assert.equal(hugeBadView.error?.code, -32602);
    assert.ok((hugeBadView.error?.message.length ?? 0) < 128);
    assert.equal((await callTool('history_read', { id: 'inst-compact:26', view: 'raw' })).error?.code, -32602);
    assert.equal((await callTool('history_status', { full: true })).error?.code, -32602);
    assert.equal((await callTool('history_search', { mode: 'full' })).error?.code, -32602);
    assert.equal((await callTool('history_read', { id: 'inst-compact:26', verbose: true })).error?.code, -32602);
  } finally {
    await srv.close();
    await keyProvider.deleteKey();
    await rm(dir, { recursive: true, force: true });
  }
});

test('MCP compact pagination preserves valid nextCursor under 64 KiB for dense CJK surfaces, limit=100, and textView=delta keyframes', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-mcp-compact-paging-'));
  const keyProvider = new MemoryKeyProvider();
  (await keyProvider.getOrCreateKey()).fill(0);
  const baseTime = Date.now() - 120_000;

  const store = await SegmentStore.open({ root: dir, keyProvider, clock: () => baseTime + 110_000 });
  try {
    // 1. Seed 20 high-density CJK surface snapshots (~4.5 KB compact each when matched with text='匹配行').
    for (let seq = 1; seq <= 20; seq += 1) {
      const timeMs = baseTime + seq * 1000;
      const nodes = [
        {
          id: 'win',
          role: 'container' as const,
          axRole: 'AXWindow',
          observedAtMs: timeMs,
          bounds: { x: 0, y: 0, width: 1200, height: 800 },
          boundsObservedAtMs: timeMs,
        },
        {
          id: 'focused',
          parentId: 'win',
          role: 'editable' as const,
          axRole: 'AXTextArea',
          focused: true,
          text: `当前聚焦内容第${seq}帧${'焦'.repeat(210)}`,
          observedAtMs: timeMs,
          bounds: { x: 10, y: 10, width: 1000, height: 80 },
          boundsObservedAtMs: timeMs,
        },
        ...Array.from({ length: 6 }, (_, i) => ({
          id: `hit_${i}`,
          parentId: 'win',
          role: 'text' as const,
          axRole: 'AXStaticText',
          text: `第${seq}帧节点${i}匹配行${'测'.repeat(170)}`,
          observedAtMs: timeMs,
          bounds: { x: 10, y: 100 + i * 30, width: 1000, height: 24 },
          boundsObservedAtMs: timeMs,
        })),
        {
          id: 'preview',
          parentId: 'win',
          role: 'text' as const,
          axRole: 'AXStaticText',
          text: `概览正文${seq}${'文'.repeat(380)}`,
          observedAtMs: timeMs,
          bounds: { x: 10, y: 320, width: 1000, height: 400 },
          boundsObservedAtMs: timeMs,
        },
      ];
      await store.append({
        protocolVersion: 1,
        type: 'observation',
        eventId: `inst-dense:${seq}`,
        instanceId: 'inst-dense',
        seq,
        eventTimeMs: timeMs,
        monotonicMs: seq * 10,
        target: {
          kind: 'resolved',
          identity: {
            deviceId: 'dense-device',
            osSessionId: 'audit-1',
            desktopId: 'console-audit-1',
            processId: 5001,
            processStartTime: '2026-12-27T00:00:00Z',
            applicationId: 'com.example.cjkapp',
            windowId: 'win-cjk-1',
            windowGeneration: 1,
          },
        },
        stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
        actor: 'unknown',
        relatedActionIds: [],
        payload: {
          kind: 'surface.snapshot',
          snapshotId: `snap-dense-${seq}`,
          surfaceId: 'surf-cjk-1',
          revision: seq,
          source: 'ax.tree',
          scope: 'window',
          mode: 'full',
          consistency: 'non-atomic',
          geometry: { coordinateSpace: 'window-top-left-point', windowSize: { width: 1200, height: 800 }, observedAtMs: timeMs },
          nodes,
          captureStartMs: timeMs - 5,
          captureEndMs: timeMs,
          coverage: { status: 'complete', truncated: false, missingReasons: [] },
          gate: { secure: 'safe', privateState: 'normal', policyRevision: 1 },
        },
      });
    }

    // 2. Seed 12 distinct large text keyframes (7,500 chars each, different windows -> all keyframes in textView='delta').
    for (let i = 1; i <= 12; i += 1) {
      const seq = 20 + i;
      const timeMs = baseTime + seq * 1000;
      const body = `KEYFRAME_${i}_` + 'K'.repeat(7480);
      await store.append({
        protocolVersion: 1,
        type: 'observation',
        eventId: `inst-dense:${seq}`,
        instanceId: 'inst-dense',
        seq,
        eventTimeMs: timeMs,
        monotonicMs: seq * 10,
        target: {
          kind: 'resolved',
          identity: {
            deviceId: 'dense-device',
            osSessionId: 'audit-1',
            desktopId: 'console-audit-1',
            processId: 5002,
            processStartTime: '2026-12-27T00:00:00Z',
            applicationId: 'com.example.deltaapp',
            windowId: `win-delta-${i}`,
            windowGeneration: 1,
          },
        },
        stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
        actor: 'unknown',
        relatedActionIds: [],
        payload: {
          kind: 'text.snapshot',
          snapshotId: `snap-kf-${i}`,
          editSessionId: `edit-kf-${i}`,
          nodeId: `node-kf-${i}`,
          source: 'ax.value',
          scope: 'field',
          valueState: 'read',
          text: body,
          range: { unit: 'utf16', start: 0, length: body.length },
          totalLength: body.length,
          composition: 'not-composing',
          captureStartMs: timeMs - 5,
          captureEndMs: timeMs,
          coverage: { status: 'complete', truncated: false, missingReasons: [] },
          gate: { secure: 'safe', privateState: 'normal', policyRevision: 1 },
        },
      });
    }
  } finally {
    await store.close();
  }

  const service = createHistoryService({ dataRoot: dir, keyProvider, platform: 'darwin' });
  await service.initializeKey();
  const srv = await startHttpServer({ dataDir: dir, port: 0, service });

  try {
    try {
      const { token } = await srv.authStore.createLease({ label: 'dense-reader', scopes: ['read'], ttlMs: null });
    const callSearch = async (args: Record<string, unknown>) => {
      const res = await mcpPost(srv.mcpUrl, token, {
        jsonrpc: '2.0',
        id: `dense-${Math.random()}`,
        method: 'tools/call',
        params: { name: 'history_search', arguments: args },
      });
      assert.equal(res.status, 200);
      const raw = await res.text();
      assert.ok(Buffer.byteLength(raw, 'utf8') <= MAX_MCP_TOOL_OUTPUT_BYTES);
      const rpc = JSON.parse(raw) as { result?: { content?: Array<{ text: string }>; isError?: boolean } };
      return {
        isError: rpc.result?.isError === true,
        payload: JSON.parse(rpc.result?.content?.[0]?.text ?? '{}') as {
          records: Array<{ eventId: string }>;
          truncated: boolean;
          hasMore: boolean;
          nextCursor?: string;
        },
      };
    };

    // A. Default limit=20 dense CJK surface query must page through ALL 20 records via nextCursor without dead-ending.
    const collectedCjk: string[] = [];
    let cursor: string | undefined;
    let pages = 0;
    while (true) {
      pages += 1;
      const { isError, payload } = await callSearch({
        applicationId: 'com.example.cjkapp',
        kind: 'surface',
        text: '匹配行',
        ...(cursor ? { cursor } : {}),
      });
      assert.equal(isError, false);
      assert.ok(payload.records.length > 0);
      collectedCjk.push(...payload.records.map((r) => r.eventId));
      if (payload.hasMore) {
        assert.equal(payload.truncated, true);
        assert.ok(typeof payload.nextCursor === 'string' && payload.nextCursor.length > 0);
        cursor = payload.nextCursor;
      } else {
        assert.equal(payload.truncated, false);
        assert.equal(payload.nextCursor, undefined);
        break;
      }
      assert.ok(pages < 10, 'pagination loop must terminate');
    }
    assert.ok(pages >= 2, 'dense CJK surface search should split cleanly across multiple pages');
    assert.equal(collectedCjk.length, 20);
    assert.equal(new Set(collectedCjk).size, 20);

    // B. textView='delta' across 12 large keyframes (90 KB total) must page cleanly with valid nextCursor
    //    AND still reject cross-view cursor replay against view='full'.
    const collectedDelta: string[] = [];
    let deltaCursor: string | undefined;
    let firstDeltaCursor: string | undefined;
    let deltaPages = 0;
    while (true) {
      deltaPages += 1;
      const { isError, payload } = await callSearch({
        applicationId: 'com.example.deltaapp',
        kind: 'text',
        textView: 'delta',
        limit: 20,
        ...(deltaCursor ? { cursor: deltaCursor } : {}),
      });
      assert.equal(isError, false);
      assert.ok(payload.records.length > 0);
      collectedDelta.push(...payload.records.map((r) => r.eventId));
      if (payload.hasMore) {
        assert.equal(payload.truncated, true);
        assert.ok(payload.nextCursor);
        if (!firstDeltaCursor) firstDeltaCursor = payload.nextCursor;
        deltaCursor = payload.nextCursor;
      } else {
        assert.equal(payload.truncated, false);
        break;
      }
      assert.ok(deltaPages < 10);
    }
    assert.ok(deltaPages >= 2);
    assert.equal(collectedDelta.length, 12);
    assert.ok(firstDeltaCursor);

    const crossDeltaReplay = await callSearch({
      applicationId: 'com.example.deltaapp',
      kind: 'text',
      textView: 'delta',
      limit: 20,
      view: 'full',
      cursor: firstDeltaCursor,
    });
      assert.equal(crossDeltaReplay.isError, true);
    } finally {
      await srv.close();
    }

    // Verify a throwing measureRecordBytes callback fails with non-fatal invalid-input without damaging SegmentStore.
    const isolatedStore = await SegmentStore.open({ root: dir, keyProvider, clock: () => baseTime + 115_000 });
    try {
      await assert.rejects(
        isolatedStore.search(
          { kind: 'text', limit: 5 },
          {
            cursorScope: 'test:throwing-measure',
            maxProjectedBytes: 16 * 1024,
            measureRecordBytes: () => {
              throw new TypeError('simulated projection bug');
            },
          },
        ),
        (err: unknown) => err instanceof Error && 'code' in err && (err as { code: string }).code === 'invalid-input',
      );
      assert.equal(isolatedStore.status().state, 'open');
      const healthyRes = await isolatedStore.search({ kind: 'text', limit: 1 });
      assert.equal(healthyRes.records.length, 1);
    } finally {
      await isolatedStore.close();
    }
  } finally {
    await keyProvider.deleteKey();
    await rm(dir, { recursive: true, force: true });
  }
});

test('mcp-projection safeUnicodeWindow preserves trailing surrogate matches and exact-first matchedNodes priority', () => {
  // Empty string never reports clippedStart/clippedEnd.
  assert.deepEqual(safeUnicodeWindow('', 5, 10), { slice: '', clippedStart: false, clippedEnd: false });

  // Trailing ASCII match when window start lands on a low surrogate (P1-2 repro 1).
  const trailingAscii = `${'A'.repeat(41)}\u{20BB7}${'B'.repeat(358)}Z`;
  const textObsAscii = makeSampleTextSnapshot('evt_trail_ascii', trailingAscii);
  const compactAscii = projectCompactSearchRecord(textObsAscii, { queryText: 'Z' }).payload as {
    matchedExcerpt?: string;
    textTruncated?: boolean;
  };
  assert.equal(compactAscii.textTruncated, true);
  assert.equal(compactAscii.matchedExcerpt?.endsWith('Z'), true);
  assert.equal(compactAscii.matchedExcerpt?.startsWith('…'), true);
  assert.equal(compactAscii.matchedExcerpt?.endsWith('…'), false);
  assert.equal(compactAscii.matchedExcerpt?.isWellFormed(), true);

  // Trailing astral surrogate pair match when window start lands on a low surrogate (P1-2 repro 2).
  const trailingAstral = `${'A'.repeat(41)}\u{10437}${'B'.repeat(357)}\u{20BB7}`;
  const textObsAstral = makeSampleTextSnapshot('evt_trail_astral', trailingAstral);
  const compactAstral = projectCompactSearchRecord(textObsAstral, { queryText: '\u{20BB7}' }).payload as {
    matchedExcerpt?: string;
    textTruncated?: boolean;
  };
  assert.equal(compactAstral.textTruncated, true);
  assert.equal(compactAstral.matchedExcerpt?.endsWith('\u{20BB7}'), true);
  assert.equal(compactAstral.matchedExcerpt?.startsWith('…'), true);
  assert.equal(compactAstral.matchedExcerpt?.endsWith('…'), false);
  assert.equal(compactAstral.matchedExcerpt?.isWellFormed(), true);

  // Exact-first surface matchedNodes: 5 earlier lowercase hits must NOT crowd out exact 'ERROR' hit (P2-1).
  const surfaceObs = makeSampleSurfaceSnapshot('evt_exact_prio', 'snap_exact_prio', 'header');
  if (surfaceObs.payload.kind === 'surface.snapshot') {
    const now = surfaceObs.eventTimeMs;
    surfaceObs.payload.nodes = [
      ...Array.from({ length: 5 }, (_, i) => ({
        id: `low_${i}`,
        role: 'text' as const,
        axRole: 'AXStaticText',
        text: `minor error entry ${i}`,
        observedAtMs: now,
      })),
      {
        id: 'exact_5',
        role: 'text' as const,
        axRole: 'AXStaticText',
        text: 'FATAL ERROR CODE 500',
        observedAtMs: now,
      },
    ];
  }
  const exactCompact = projectCompactSearchRecord(surfaceObs, { queryText: 'ERROR' }).payload as {
    matchedNodes?: Array<{ id: string; text: string }>;
    matchedNodeCount?: number;
  };
  assert.deepEqual(
    exactCompact.matchedNodes?.map((n) => n.id),
    ['exact_5'],
  );
  assert.equal(exactCompact.matchedNodeCount, undefined);

  // When no exact match exists, case-insensitive fallback still populates matchedNodes.
  const foldCompact = projectCompactSearchRecord(surfaceObs, { queryText: 'MINOR' }).payload as {
    matchedNodes?: Array<{ id: string }>;
  };
  assert.equal(foldCompact.matchedNodes?.length, 5);
  assert.equal(foldCompact.matchedNodes?.[0]?.id, 'low_0');
});
