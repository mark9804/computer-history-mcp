import assert from 'node:assert/strict';
import { chmod, mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { AuditStore, AuditValidationError, sanitizeAuditArguments } from '../../src/server/audit-store.ts';
import type { AuditActor } from '../../src/shared/api-types.ts';

async function withTempDir(fn: (dir: string) => Promise<void>): Promise<void> {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-audit-store-'));
  try {
    await fn(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

const SAMPLE_LEASE_ACTOR: AuditActor = {
  kind: 'lease',
  leaseId: 'lease_abc',
  label: 'antigravity',
  scopes: ['read'],
  leaseStatus: 'active',
};

test('AuditStore rotates bounded ring slots, preserves monotonic seq across reopen, and enforces 0700/0600', async () => {
  await withTempDir(async (dir) => {
    let nowMs = 1_700_000_000_000;
    const store1 = await AuditStore.open({
      dataDir: dir,
      maxFiles: 3,
      maxFileBytes: 2048,
      now: () => (nowMs += 100),
    });

    assert.deepEqual(store1.getConfig(), { logLevel: 'verbose' });

    // Write enough events to wrap around all 3 ring slots (> 6 KiB total).
    for (let i = 0; i < 45; i += 1) {
      store1.record({
        level: 'info',
        category: 'mcp',
        action: 'mcp.tool-call',
        outcome: 'ok',
        actor: SAMPLE_LEASE_ACTOR,
        mcp: {
          rpcMethod: 'tools/call',
          toolName: 'history_search',
          arguments: { applicationId: 'com.example.editor', text: `query-${i}-${'x'.repeat(60)}` },
          durationMs: 4,
          responseBytes: 512,
          resultSummary: { returnedCount: 1 },
          referencedIds: [`evt_${i}`],
          referencedIdsTotal: 1,
        },
      });
    }

    const beforeClose = await store1.query({ limit: 200, order: 'desc' });
    assert.ok(beforeClose.events.length > 0 && beforeClose.events.length < 45, 'oldest slot should be evicted');
    assert.equal(beforeClose.events[0]!.seq, 45);
    assert.ok(beforeClose.status.bytes <= 3 * 2048);
    assert.equal(beforeClose.status.maxBytes, 3 * 2048);

    // Verify descending seq monotonicity.
    for (let i = 1; i < beforeClose.events.length; i += 1) {
      assert.ok(beforeClose.events[i - 1]!.seq > beforeClose.events[i]!.seq);
    }

    if (process.platform !== 'win32') {
      const dirStat = await stat(join(dir, 'audit'));
      assert.equal(dirStat.mode & 0o777, 0o700);
      const cfgStat = await stat(join(dir, 'audit', 'config.json'));
      assert.equal(cfgStat.mode & 0o777, 0o600);
      const slotStat = await stat(join(dir, 'audit', 'audit-0.jsonl'));
      assert.equal(slotStat.mode & 0o777, 0o600);
    }

    await store1.close();

    // Reopen and ensure nextSeq resumes strictly above 45 and ordering stays intact.
    const store2 = await AuditStore.open({
      dataDir: dir,
      maxFiles: 3,
      maxFileBytes: 2048,
      now: () => (nowMs += 100),
    });
    const appended = store2.record({
      level: 'warning',
      category: 'permission',
      action: 'permission.changed',
      outcome: 'ok',
      actor: { kind: 'system' },
      detail: { field: 'inputMonitoring', previous: 'granted', current: 'not-granted' },
    });
    assert.ok(appended);
    assert.equal(appended.seq, 46);

    const afterReopen = await store2.query({ limit: 5, order: 'desc' });
    assert.equal(afterReopen.events[0]!.seq, 46);
    assert.equal(afterReopen.events[1]!.seq, 45);

    // Direct read by ID works.
    const readRes = await store2.read(appended.id);
    assert.equal(readRes.found, true);
    assert.equal(readRes.event?.seq, 46);

    await store2.close();
  });
});

test('AuditStore self-heals torn EOF lines on open', async () => {
  await withTempDir(async (dir) => {
    const store1 = await AuditStore.open({ dataDir: dir, now: () => 1_700_000_001_000 });
    const e1 = store1.record({
      level: 'info',
      category: 'admin',
      action: 'admin.capture-started',
      outcome: 'ok',
      actor: { kind: 'admin' },
    });
    const e2 = store1.record({
      level: 'info',
      category: 'admin',
      action: 'admin.capture-stopped',
      outcome: 'ok',
      actor: { kind: 'admin' },
    });
    assert.ok(e1 && e2);
    await store1.close();

    // Append a malformed trailing line followed by an empty newline and an incomplete torn line.
    const slot0 = join(dir, 'audit', 'audit-0.jsonl');
    const existing = await readFile(slot0, 'utf8');
    await writeFile(
      slot0,
      `${existing}{"id":"aud_1700000001000_3","seq":3,"corrupted\n\n{"id":"aud_1700000001000_4","incomplete`,
      { mode: 0o600 },
    );

    const store2 = await AuditStore.open({ dataDir: dir, now: () => 1_700_000_002_000 });
    const queried = await store2.query({ order: 'asc' });
    assert.equal(queried.events.length, 2);
    assert.deepEqual(
      queried.events.map((e) => e.seq),
      [1, 2],
    );

    // Next write appends cleanly after healed EOF.
    const e3 = store2.record({
      level: 'info',
      category: 'admin',
      action: 'admin.lease-created',
      outcome: 'ok',
      actor: { kind: 'admin' },
    });
    assert.equal(e3?.seq, 3);
    const queriedAfter = await store2.query({ order: 'asc' });
    assert.deepEqual(
      queriedAfter.events.map((e) => e.seq),
      [1, 2, 3],
    );
    await store2.close();
  });
});

test('AuditStore enforces logLevel filtering, persistence, stateless pagination, excludeRpcMethods, and clear', async () => {
  await withTempDir(async (dir) => {
    let nowMs = 1_700_000_000_000;
    const store = await AuditStore.open({ dataDir: dir, now: () => (nowMs += 1000) });

    // Default verbose persists ping, tools/list, initialize, tools/call, warning, and error.
    store.record({
      level: 'verbose',
      category: 'mcp',
      action: 'mcp.ping',
      outcome: 'ok',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: { rpcMethod: 'ping', durationMs: 1, responseBytes: 32 },
    });
    store.record({
      level: 'verbose',
      category: 'mcp',
      action: 'mcp.tools-list',
      outcome: 'ok',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: { rpcMethod: 'tools/list', durationMs: 1, responseBytes: 400 },
    });
    store.record({
      level: 'info',
      category: 'mcp',
      action: 'mcp.initialize',
      outcome: 'ok',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: { rpcMethod: 'initialize', clientInfo: { name: 'antigravity', version: '1.0' }, durationMs: 2, responseBytes: 256 },
    });
    store.record({
      level: 'info',
      category: 'mcp',
      action: 'mcp.tool-call',
      outcome: 'ok',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: { rpcMethod: 'tools/call', toolName: 'history_read', durationMs: 3, responseBytes: 128, referencedIds: ['evt_read_1'] },
    });
    store.record({
      level: 'warning',
      category: 'mcp',
      action: 'mcp.scope-denied',
      outcome: 'forbidden',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: { rpcMethod: 'tools/call', toolName: 'history_pause', durationMs: 1, responseBytes: 90, errorCode: -32003 },
    });
    store.record({
      level: 'error',
      category: 'permission',
      action: 'collector.fault',
      outcome: 'error',
      actor: { kind: 'system' },
      detail: { reason: 'worker-exit-unconfirmed' },
    });

    // UI default exclusion hides ping / tools/list / resources/list while keeping initialize and tools/call.
    const filtered = await store.query({
      excludeRpcMethods: ['ping', 'tools/list', 'resources/list'],
      order: 'asc',
    });
    assert.deepEqual(
      filtered.events.map((e) => e.action),
      ['mcp.initialize', 'mcp.tool-call', 'mcp.scope-denied', 'collector.fault'],
    );

    // Stateless cursor pagination (desc, limit 2).
    const page1 = await store.query({ limit: 2, order: 'desc' });
    assert.equal(page1.events.length, 2);
    assert.equal(page1.hasMore, true);
    assert.ok(page1.nextCursor);

    const page2 = await store.query({ limit: 2, order: 'desc', cursor: page1.nextCursor });
    assert.equal(page2.events.length, 2);
    assert.equal(page2.hasMore, true);
    assert.ok(page2.nextCursor);

    const page3 = await store.query({ limit: 2, order: 'desc', cursor: page2.nextCursor });
    assert.equal(page3.events.length, 2);
    assert.equal(page3.hasMore, false);
    assert.equal(page3.nextCursor, undefined);
    assert.deepEqual(
      [...page1.events, ...page2.events, ...page3.events].map((e) => e.seq),
      [6, 5, 4, 3, 2, 1],
    );

    // Text filter matches referencedIds and detail.
    const textHit = await store.query({ text: 'evt_read_1' });
    assert.equal(textHit.events.length, 1);
    assert.equal(textHit.events[0]!.mcp?.toolName, 'history_read');

    // Raise logLevel to warning -> verbose and info are dropped, warning/error and bypassLevelFilter persist.
    await store.setLogLevel('warning');
    assert.equal(
      store.record({
        level: 'info',
        category: 'mcp',
        action: 'mcp.tool-call',
        outcome: 'ok',
        actor: SAMPLE_LEASE_ACTOR,
      }),
      null,
    );
    const bypassed = store.record(
      {
        level: 'info',
        category: 'admin',
        action: 'admin.audit-config-updated',
        outcome: 'ok',
        actor: { kind: 'admin' },
        detail: { previousLevel: 'verbose', logLevel: 'warning' },
      },
      { bypassLevelFilter: true },
    );
    assert.ok(bypassed);

    // Invalid cursor / log level reject cleanly.
    await assert.rejects(() => store.query({ cursor: 'not-a-seq' }), AuditValidationError);
    await assert.rejects(() => store.setLogLevel('debug'), AuditValidationError);

    // Persist level across reopen.
    await store.close();
    const reopened = await AuditStore.open({ dataDir: dir });
    assert.deepEqual(reopened.getConfig(), { logLevel: 'warning' });

    // Clear wipes all slots and keeps nextSeq monotonic.
    const clearedStatus = await reopened.clear();
    assert.equal(clearedStatus.bytes, 0);
    const afterClear = await reopened.query();
    assert.equal(afterClear.events.length, 0);

    const nextAfterClear = reopened.record({
      level: 'error',
      category: 'admin',
      action: 'admin.capture-started',
      outcome: 'error',
      actor: { kind: 'admin' },
    });
    assert.ok(nextAfterClear && nextAfterClear.seq > 7);
    await reopened.close();
  });
});

test('AuditStore rejects symlinks and overly broad permissions on POSIX', async () => {
  if (process.platform === 'win32') return;
  await withTempDir(async (dir) => {
    const decoy = join(dir, 'decoy.jsonl');
    await writeFile(decoy, '', { mode: 0o600 });
    await mkdir(join(dir, 'audit'), { mode: 0o700 });
    await symlink(decoy, join(dir, 'audit', 'audit-0.jsonl'));

    await assert.rejects(() => AuditStore.open({ dataDir: dir }));
  });

  await withTempDir(async (dir) => {
    await mkdir(join(dir, 'audit'), { mode: 0o700 });
    const badSlot = join(dir, 'audit', 'audit-0.jsonl');
    await writeFile(badSlot, '', { mode: 0o644 });
    await chmod(badSlot, 0o644);

    await assert.rejects(() => AuditStore.open({ dataDir: dir }));
  });
});

test('sanitizeAuditArguments redacts sensitive keys, snake_case variants, embedded tokens, and caps depth/size', () => {
  const embeddedToken = 'chmcp_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  const sanitized = sanitizeAuditArguments({
    applicationId: 'com.example.app',
    token: 'chmcp_super_secret',
    authorization: 'Bearer raw_secret',
    api_key: 'sk-test-123',
    access_token: 'acc-123',
    client_secret: 'sec-123',
    admin_token: 'adm-123',
    embeddedText: `leaked ${embeddedToken} here`,
    nested: {
      password: 'pw',
      deep1: { deep2: { deep3: { deep4: { deep5: 'too-deep' } } } },
    },
    longText: 'A'.repeat(2000),
  });

  assert.equal(sanitized.applicationId, 'com.example.app');
  assert.equal(sanitized.token, '[REDACTED]');
  assert.equal(sanitized.authorization, '[REDACTED]');
  assert.equal(sanitized.api_key, '[REDACTED]');
  assert.equal(sanitized.access_token, '[REDACTED]');
  assert.equal(sanitized.client_secret, '[REDACTED]');
  assert.equal(sanitized.admin_token, '[REDACTED]');
  assert.equal(sanitized.embeddedText, 'leaked [REDACTED_TOKEN] here');
  const nested = sanitized.nested as Record<string, unknown>;
  assert.equal(nested.password, '[REDACTED]');
  assert.equal((sanitized.longText as string).length, 512);
});

test('AuditStore enforces tight maxFileBytes compaction, rejects inverted time range, and guards closed state', async () => {
  await withTempDir(async (dir) => {
    const store = await AuditStore.open({
      dataDir: dir,
      maxFiles: 2,
      maxFileBytes: 2048,
      now: () => 1_700_000_005_000,
    });

    // Oversized event with huge arguments + huge resultSummary must compact <= 2048 bytes instead of being dropped or breaching maxFileBytes.
    const bigSummary: Record<string, string[]> = {};
    for (let i = 0; i < 12; i += 1) {
      bigSummary[`k${i}`] = Array.from({ length: 10 }, (_, j) => `val_${i}_${j}_${'z'.repeat(80)}`);
    }
    const recorded = store.record({
      level: 'info',
      category: 'mcp',
      action: 'mcp.tool-call',
      outcome: 'ok',
      actor: SAMPLE_LEASE_ACTOR,
      mcp: {
        rpcMethod: 'tools/call',
        toolName: 'history_search',
        arguments: { text: 'a'.repeat(500), extra: 'b'.repeat(500) },
        durationMs: 9,
        responseBytes: 4096,
        resultSummary: bigSummary,
        referencedIds: Array.from({ length: 80 }, (_, i) => `evt_long_identifier_${i}`),
        referencedIdsTotal: 80,
      },
    });
    assert.ok(recorded, 'oversized record should compact cleanly rather than drop');
    assert.ok(Buffer.byteLength(JSON.stringify(recorded) + '\n', 'utf8') <= 2048);

    const st = await store.status();
    assert.ok(st.bytes > 0 && st.bytes <= 2048);

    // Reject empty action and inverted time ranges.
    assert.equal(
      store.record({
        level: 'info',
        category: 'admin',
        action: '   ',
        outcome: 'ok',
        actor: { kind: 'admin' },
      }),
      null,
    );
    await assert.rejects(() => store.query({ fromTimeMs: 2000, toTimeMs: 1000 }), AuditValidationError);

    // Concurrent close() resolves cleanly and rejects subsequent operations.
    await Promise.all([store.close(), store.close()]);
    assert.equal(
      store.record({
        level: 'error',
        category: 'admin',
        action: 'admin.after-close',
        outcome: 'error',
        actor: { kind: 'admin' },
      }),
      null,
    );
    await assert.rejects(() => store.query(), /audit-store-closed/);
    await assert.rejects(() => store.status(), /audit-store-closed/);
    await assert.rejects(() => store.setLogLevel('error'), /audit-store-closed/);
    await assert.rejects(() => store.clear(), /audit-store-closed/);
    await assert.rejects(() => store.read(recorded.id), /audit-store-closed/);
  });
});
