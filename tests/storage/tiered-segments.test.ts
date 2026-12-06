import assert from 'node:assert/strict';
import { createCipheriv, createHash, randomBytes } from 'node:crypto';
import { mkdtemp, readdir, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import type { TestContext } from 'node:test';
import type { Observation, SurfaceSnapshot } from '../../src/shared/protocol/generated.ts';
import {
  HISTORY_MAX_BYTES,
  HISTORY_RETENTION_MS,
  HOT_CACHE_MAX_BYTES,
  HOT_CACHE_MAX_SEGMENTS,
  MemoryKeyProvider,
  SegmentStore,
  StorageError,
} from '../../src/storage/index.ts';
import type { SegmentOpenProgress } from '../../src/storage/index.ts';
import { formatBytes } from '../../src/web/format.ts';

const BASE_TIME = 1_750_000_000_000;

function makeTextObs(
  seq: number,
  text: string,
  eventTimeMs: number,
  options: {
    instanceId?: string;
    applicationId?: string;
    snapshotId?: string;
    windowId?: string;
  } = {},
): Observation {
  const instanceId = options.instanceId ?? 'inst-tiered';
  const applicationId = options.applicationId ?? 'com.example.editor';
  const snapshotId = options.snapshotId ?? `snap-${instanceId}-${seq}`;
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: `${instanceId}:${seq}`,
    instanceId,
    seq,
    eventTimeMs,
    monotonicMs: seq * 10,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'dev-1',
        osSessionId: 'audit-1',
        desktopId: 'console-audit-1',
        processId: 1000,
        processStartTime: 'unix-ms:1750000000000.000',
        applicationId,
        windowId: options.windowId ?? 'win-1',
        windowGeneration: 1,
      },
    },
    stamp: {
      captureEpoch: 1,
      focusGeneration: 1,
      foregroundGeneration: 1,
      policyRevision: 1,
    },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'text.snapshot',
      snapshotId,
      editSessionId: 'edit-1',
      nodeId: 'node-1',
      source: 'fixture',
      scope: 'field',
      valueState: 'read',
      text,
      range: { unit: 'utf16', start: 0, length: text.length },
      totalLength: text.length,
      composition: 'unknown',
      captureStartMs: eventTimeMs,
      captureEndMs: eventTimeMs,
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
    },
  };
}

function makeSurfaceObs(
  seq: number,
  label: string,
  eventTimeMs: number,
  options: {
    instanceId?: string;
    applicationId?: string;
    snapshotId?: string;
  } = {},
): Observation & { payload: SurfaceSnapshot } {
  const base = makeTextObs(seq, '', eventTimeMs, options);
  return {
    ...base,
    payload: {
      kind: 'surface.snapshot',
      snapshotId: options.snapshotId ?? `surf-${seq}`,
      surfaceId: 'surface-main',
      revision: seq,
      source: 'fixture',
      scope: 'window',
      mode: 'full',
      nodes: [
        {
          id: `n-${seq}`,
          role: 'text',
          axRole: 'AXStaticText',
          text: label,
          bounds: { x: 0, y: 0, width: 400, height: 40 },
          boundsObservedAtMs: eventTimeMs,
          observedAtMs: eventTimeMs,
          focused: true,
        },
      ],
      geometry: {
        coordinateSpace: 'window-top-left-point',
        windowSize: { width: 1200, height: 800 },
        observedAtMs: eventTimeMs,
      },
      captureStartMs: eventTimeMs,
      captureEndMs: eventTimeMs + 1,
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
      gate: { secure: 'safe', privateState: 'normal', policyRevision: 1 },
      consistency: 'non-atomic',
    },
  };
}

async function createTempEnv(t: TestContext) {
  const parent = await realpath(await mkdtemp(join(tmpdir(), 'chmcp-tiered-')));
  const root = join(parent, 'data');
  const key = randomBytes(32);
  const keyProvider = new MemoryKeyProvider(key);
  t.after(async () => {
    key.fill(0);
    await rm(parent, { recursive: true, force: true });
  });
  return { parent, root, keyProvider };
}

function expectCode(code: StorageError['code']) {
  return (err: unknown): boolean => {
    assert.ok(err instanceof StorageError);
    assert.equal(err.code, code);
    return true;
  };
}

test('storage defaults are 14 days / 16 GiB with bounded hot cache and GiB UI formatting', () => {
  assert.equal(HISTORY_RETENTION_MS, 14 * 24 * 60 * 60 * 1000);
  assert.equal(HISTORY_MAX_BYTES, 16 * 1024 * 1024 * 1024);
  assert.equal(HOT_CACHE_MAX_BYTES, 32 * 1024 * 1024);
  assert.equal(HOT_CACHE_MAX_SEGMENTS, 16);
  assert.equal(formatBytes(HISTORY_MAX_BYTES), '16.00 GiB');
  assert.equal(formatBytes(512 * 1024 * 1024), '512.00 MiB');
});

test('cold/hot tiered SegmentStore serves read, layout, search, pagination, and latestApplicationTarget across evicted segments', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 2200,
    hotCacheMaxSegments: 2,
    hotCacheMaxBytes: 6000,
    clock: () => now,
  });

  try {
    // Write 16 distinct records across >= 8 rolled segments with two apps and two surfaces sharing a snapshotId.
    const pad = 'Z'.repeat(500);
    for (let seq = 1; seq <= 16; seq++) {
      now = BASE_TIME + seq * 1000;
      const appId = seq % 4 === 1 ? 'com.example.rare' : 'com.example.editor';
      if (seq === 2 || seq === 14) {
        await store.append(
          makeSurfaceObs(seq, `surface-${seq}-${pad}`, now, {
            applicationId: appId,
            snapshotId: 'shared-surf-snap',
          }),
        );
      } else if (seq === 3) {
        await store.append(
          makeSurfaceObs(seq, `unique-surface-${pad}`, now, {
            applicationId: 'com.example.layout',
            snapshotId: 'cold-layout-snap',
          }),
        );
      } else {
        await store.append(
          makeTextObs(seq, `rec-${seq}-${pad}`, now, {
            applicationId: appId,
            windowId: `win-${seq}`,
          }),
        );
      }
    }

    const st = store.status();
    assert.ok(st.segments >= 8, `expected >= 8 rolled segments, got ${st.segments}`);
    assert.equal(st.records, 16);
    assert.equal(st.counts.text, 13);
    assert.equal(st.counts.surface, 3);
    assert.equal(st.retainedTimeRange?.fromTimeMs, BASE_TIME + 1000);
    assert.equal(st.retainedTimeRange?.toTimeMs, BASE_TIME + 16_000);

    // Cold read by eventId and snapshotId (segment 1 is well outside the 2-segment hot cache).
    assert.equal((await store.read('inst-tiered:1'))?.eventId, 'inst-tiered:1');
    assert.equal((await store.read('snap-inst-tiered-1'))?.eventId, 'inst-tiered:1');
    assert.equal((await store.read('cold-layout-snap'))?.eventId, 'inst-tiered:3');

    // Ambiguous snapshotId spanning two separate cold/hot segments must reject with snapshot-ambiguous.
    await assert.rejects(store.read('shared-surf-snap'), expectCode('snapshot-ambiguous'));
    await assert.rejects(
      store.layout({ snapshotId: 'shared-surf-snap' }),
      expectCode('snapshot-ambiguous'),
    );

    // Cold layout query by snapshotId and eventId.
    const layoutBySnap = await store.layout({ snapshotId: 'cold-layout-snap' });
    assert.equal(layoutBySnap.found, true);
    if (layoutBySnap.found) {
      assert.equal(layoutBySnap.eventId, 'inst-tiered:3');
      assert.equal(layoutBySnap.nodes[0]?.id, 'n-3');
    }

    // Latest target for an app whose latest record lives in an older segment.
    const rareTarget = await store.latestApplicationTarget('com.example.rare');
    assert.ok(rareTarget && 'windowId' in rareTarget);
    assert.equal(rareTarget.windowId, 'win-13');
    const layoutTarget = await store.latestApplicationTarget('com.example.layout');
    assert.equal(layoutTarget?.applicationId, 'com.example.layout');
    assert.equal(await store.latestApplicationTarget('com.example.missing'), null);

    // Full DESC pagination across all cold + hot segments returns exact reverse order 16..1.
    const seenDesc: string[] = [];
    let cursor: string | undefined;
    for (;;) {
      const page = await store.search({
        limit: 4,
        order: 'desc',
        ...(cursor ? { cursor } : {}),
      });
      seenDesc.push(...page.records.map((r) => r.eventId));
      if (!page.hasMore) break;
      cursor = page.nextCursor;
      assert.ok(cursor);
    }
    assert.deepEqual(
      seenDesc,
      Array.from({ length: 16 }, (_, idx) => `inst-tiered:${16 - idx}`),
    );

    // Full ASC pagination filtered by applicationId skips unrelated segments cleanly.
    const rarePage = await store.search({ applicationId: 'com.example.rare', order: 'asc' });
    assert.deepEqual(
      rarePage.records.map((r) => r.eventId),
      ['inst-tiered:1', 'inst-tiered:5', 'inst-tiered:9', 'inst-tiered:13'],
    );
  } finally {
    await store.close();
  }
});

test('cold/hot tiered search preserves exact global ordering with overlapping/out-of-order timestamps across segments', async (t) => {
  const env = await createTempEnv(t);
  const now = BASE_TIME + 50_000;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 1,
    clock: () => now,
  });

  try {
    // Deliberately interleave eventTimeMs across segments (including exact timestamp ties).
    const schedule = [
      { seq: 1, t: BASE_TIME + 5000 },
      { seq: 2, t: BASE_TIME + 2000 },
      { seq: 3, t: BASE_TIME + 4000 },
      { seq: 4, t: BASE_TIME + 4000 },
      { seq: 5, t: BASE_TIME + 1000 },
      { seq: 6, t: BASE_TIME + 6000 },
      { seq: 7, t: BASE_TIME + 3000 },
      { seq: 8, t: BASE_TIME + 4000 },
    ];
    const pad = 'Q'.repeat(500);
    for (const item of schedule) {
      await store.append(makeTextObs(item.seq, `item-${item.seq}-${pad}`, item.t));
    }
    assert.ok(store.status().segments >= 4);

    // Expected ASC order: seq 5 (1000), 2 (2000), 7 (3000), 3 (4000), 4 (4000), 8 (4000), 1 (5000), 6 (6000).
    const expectedAsc = [5, 2, 7, 3, 4, 8, 1, 6].map((s) => `inst-tiered:${s}`);
    const ascGot: string[] = [];
    let cursor: string | undefined;
    for (;;) {
      const page = await store.search({ limit: 2, order: 'asc', ...(cursor ? { cursor } : {}) });
      ascGot.push(...page.records.map((r) => r.eventId));
      if (!page.hasMore) break;
      cursor = page.nextCursor;
    }
    assert.deepEqual(ascGot, expectedAsc);

    // Expected DESC order: exact reverse of ASC (including tie order: 8, 4, 3 at t=4000).
    const expectedDesc = [...expectedAsc].reverse();
    const descGot: string[] = [];
    cursor = undefined;
    for (;;) {
      const page = await store.search({ limit: 3, order: 'desc', ...(cursor ? { cursor } : {}) });
      descGot.push(...page.records.map((r) => r.eventId));
      if (!page.hasMore) break;
      cursor = page.nextCursor;
    }
    assert.deepEqual(descGot, expectedDesc);
  } finally {
    await store.close();
  }
});

test('cold/hot tiered append enforces dedup, out-of-order, cold text.changed baseline, and cold text-delta recovery', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 2400,
    hotCacheMaxSegments: 1,
    clock: () => now,
  });

  try {
    // Segment 1: keyframe + v2 delta frame in the same segment.
    const docBase = 'Paragraph zero '.repeat(40); // ~600 chars
    const obs1 = makeTextObs(1, docBase, now + 100);
    const obs2 = makeTextObs(2, `${docBase}edit-1`, now + 200);
    await store.append(obs1);
    await store.append(obs2);

    // Push several more large records to force segment 1 out of the 1-segment hot cache.
    for (let seq = 3; seq <= 8; seq++) {
      now = BASE_TIME + seq * 1000;
      await store.append(makeTextObs(seq, `${seq}:${'M'.repeat(700)}`, now, { instanceId: 'inst-other' }));
    }
    assert.ok(store.status().segments >= 4);

    // Idempotent duplicate of cold obs1 succeeds; conflicting payload or duplicate cold snapshotId rejects.
    await store.append(obs1);
    await assert.rejects(
      store.append(makeTextObs(1, 'tampered-payload', BASE_TIME + 100)),
      expectCode('duplicate-conflict'),
    );
    await assert.rejects(
      store.append(makeTextObs(99, 'different-seq-same-snap', now + 50, { snapshotId: 'snap-inst-tiered-1' })),
      expectCode('duplicate-conflict'),
    );

    // text.changed referencing a baseline living in evicted cold segment 1 succeeds!
    now += 100;
    const coldDeltaChange: Observation = {
      ...makeTextObs(3, '', now),
      payload: {
        kind: 'text.changed',
        baseSnapshotId: 'snap-inst-tiered-2',
        after: {
          kind: 'text.snapshot',
          snapshotId: 'snap-inst-tiered-3',
          editSessionId: 'edit-1',
          nodeId: 'node-1',
          source: 'fixture',
          scope: 'field',
          valueState: 'read',
          text: `${docBase}edit-1-and-2`,
          range: { unit: 'utf16', start: 0, length: `${docBase}edit-1-and-2`.length },
          totalLength: `${docBase}edit-1-and-2`.length,
          composition: 'unknown',
          captureStartMs: now,
          captureEndMs: now,
          coverage: { status: 'complete', truncated: false, missingReasons: [] },
        },
      },
    };
    await store.append(coldDeltaChange);
    const readChanged = await store.read('inst-tiered:3');
    assert.equal(readChanged?.payload.kind, 'text.snapshot');
    if (readChanged?.payload.kind === 'text.snapshot') {
      assert.equal(readChanged.payload.text, `${docBase}edit-1-and-2`);
    }

    // Partial forget right between obs1 (t+100) and obs2 (t+200) inside cold segment 1:
    // obs2 must still materialize full text on cold reload and elide dangling delta in textView='delta'.
    await store.forget({ beforeMs: BASE_TIME + 150 });
    assert.equal(await store.read('inst-tiered:1'), null);
    const obs2AfterForget = await store.read('inst-tiered:2');
    assert.equal(obs2AfterForget?.payload.kind, 'text.snapshot');
    if (obs2AfterForget?.payload.kind === 'text.snapshot') {
      assert.equal(obs2AfterForget.payload.text, `${docBase}edit-1`);
    }
    const deltaView = await store.search({ text: 'edit-1', textView: 'delta', order: 'asc' });
    const rec2 = deltaView.records.find((r) => r.eventId === 'inst-tiered:2');
    assert.ok(rec2 && rec2.payload.kind === 'text.snapshot');
    assert.equal(rec2.payload.text, `${docBase}edit-1`);
    assert.equal(deltaView.textDeltas?.['inst-tiered:2'], undefined);
  } finally {
    await store.close();
  }
});

test('post-open tampering of a cold segment fails closed with invalid-store on cache miss', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 1,
    clock: () => now,
  });

  try {
    const pad = 'T'.repeat(600);
    for (let seq = 1; seq <= 6; seq++) {
      now = BASE_TIME + seq * 1000;
      await store.append(makeTextObs(seq, `rec-${seq}-${pad}`, now));
    }
    assert.ok(store.status().segments >= 4);

    // Corrupt a byte inside cold closed seg-00000001.cah after open().
    const seg1Path = join(env.root, 'seg-00000001.cah');
    const raw = Buffer.from(await readFile(seg1Path));
    raw[raw.length - 1] = (raw[raw.length - 1] ?? 0) ^ 0xff;
    await writeFile(seg1Path, raw, { mode: 0o600 });

    // Reading from cold seg-00000001.cah must detect AEAD tampering and fail closed.
    await assert.rejects(store.read('inst-tiered:1'), expectCode('invalid-store'));
    assert.equal(store.status().state, 'failed');
    assert.equal((await readdir(env.root)).some((f) => f.endsWith('.idx')), false);
  } finally {
    await store.close();
  }
});

test('SegmentStore.open emits monotonic onProgress phases, isolates throwing observers, and validates option type', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;

  // Invalid onProgress type must fail closed with invalid-input.
  await assert.rejects(
    SegmentStore.open({
      root: env.root,
      keyProvider: env.keyProvider,
      onProgress: 'not-a-fn' as unknown as (p: SegmentOpenProgress) => void,
    }),
    expectCode('invalid-input'),
  );

  // Brand-new empty store emits scanning(0/0) -> evicting(0/0).
  const emptyEvents: SegmentOpenProgress[] = [];
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 2,
    clock: () => now,
    onProgress: (p) => emptyEvents.push({ ...p }),
  });

  let expectedSegmentCount = 0;
  try {
    assert.deepEqual(
      emptyEvents.map((e) => e.phase),
      ['scanning', 'evicting'],
    );
    assert.equal(emptyEvents[0]!.segmentsTotal, 0);
    assert.equal(emptyEvents[1]!.bytesTotal, 0);

    const pad = 'P'.repeat(600);
    for (let seq = 1; seq <= 8; seq++) {
      now = BASE_TIME + seq * 1000;
      await store.append(makeTextObs(seq, `progress-${seq}-${pad}`, now));
    }
    expectedSegmentCount = store.status().segments;
    assert.ok(expectedSegmentCount >= 5, `expected >= 5 segments, got ${expectedSegmentCount}`);
  } finally {
    await store.close();
  }

  // Reopen multi-segment store and verify strict phase order + monotonic byte/segment counts.
  const events: SegmentOpenProgress[] = [];
  const reopened = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 2,
    clock: () => now,
    onProgress: (p) => events.push({ ...p }),
  });
  try {
    assert.equal(events[0]?.phase, 'scanning');
    assert.equal(events[0]?.segmentsTotal, expectedSegmentCount);
    assert.equal(events[events.length - 1]?.phase, 'evicting');

    const loadingEvents = events.filter((e) => e.phase === 'loading');
    assert.equal(loadingEvents.length, expectedSegmentCount + 1);
    assert.equal(loadingEvents[0]?.segmentsLoaded, 0);
    assert.equal(loadingEvents[0]?.bytesLoaded, 0);
    assert.ok((loadingEvents[0]?.bytesTotal ?? 0) > 0);

    const totalBytes = loadingEvents[0]!.bytesTotal;
    for (let i = 1; i < loadingEvents.length; i++) {
      const prev = loadingEvents[i - 1]!;
      const cur = loadingEvents[i]!;
      assert.equal(cur.segmentsLoaded, i);
      assert.equal(cur.segmentsTotal, expectedSegmentCount);
      assert.equal(cur.bytesTotal, totalBytes);
      assert.ok(cur.bytesLoaded >= prev.bytesLoaded);
      assert.ok(cur.bytesLoaded <= totalBytes);
    }
    const lastLoad = loadingEvents[loadingEvents.length - 1]!;
    assert.equal(lastLoad.segmentsLoaded, expectedSegmentCount);
    assert.equal(lastLoad.bytesLoaded, totalBytes);

    const evictEvent = events[events.length - 1]!;
    assert.equal(evictEvent.segmentsLoaded, expectedSegmentCount);
    assert.equal(evictEvent.bytesLoaded, totalBytes);
  } finally {
    await reopened.close();
  }

  // Throwing observer must not abort store open.
  const resilient = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 2,
    clock: () => now,
    onProgress: () => {
      throw new Error('observer-boom');
    },
  });
  try {
    assert.equal(resilient.status().records, 8);
  } finally {
    await resilient.close();
  }

  // Short tail-healed segment still reports complete monotonic progress.
  const tailSeq = expectedSegmentCount + 1;
  await writeFile(join(env.root, `seg-${String(tailSeq).padStart(8, '0')}.cah`), Buffer.alloc(12, 0), {
    mode: 0o600,
  });
  const healedEvents: SegmentOpenProgress[] = [];
  const healed = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 2,
    clock: () => now,
    onProgress: (p) => healedEvents.push({ ...p }),
  });
  try {
    const lastEvict = healedEvents[healedEvents.length - 1]!;
    assert.equal(lastEvict.phase, 'evicting');
    assert.equal(lastEvict.segmentsLoaded, expectedSegmentCount + 1);
    assert.equal(lastEvict.segmentsTotal, expectedSegmentCount + 1);
    assert.equal(lastEvict.bytesLoaded, lastEvict.bytesTotal);
    assert.equal(healed.status().records, 8);
  } finally {
    await healed.close();
  }
});

test('SegmentStore.open rejects duplicate textSnapshot.snapshotId across cold segments', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 1,
    clock: () => now,
  });

  let storeId = '';
  let nextSegSeq = 0;
  try {
    const pad = 'D'.repeat(600);
    for (let seq = 1; seq <= 4; seq++) {
      now = BASE_TIME + seq * 1000;
      await store.append(makeTextObs(seq, `dup-check-${seq}-${pad}`, now));
    }
    storeId = store.storeId;
    nextSegSeq = store.status().segments + 1;
    assert.ok(nextSegSeq >= 4);
  } finally {
    await store.close();
  }

  // Forge an authenticated extra segment whose textSnapshot.snapshotId duplicates seq=1 from cold seg-1.
  const rawKey = await env.keyProvider.readKey();
  assert.ok(rawKey);
  const key = Buffer.from(rawKey);
  const dupObs = makeTextObs(99, 'duplicate-snapshot-id-body', now + 5000, {
    snapshotId: 'snap-inst-tiered-1',
  });
  const frameObj = {
    version: 1,
    inputHash: createHash('sha256').update(JSON.stringify(dupObs)).digest('hex'),
    receivedAtMs: now + 5000,
    record: dupObs,
  };
  const plain = Buffer.from(JSON.stringify(frameObj), 'utf8');
  const nonce = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', key, nonce);
  cipher.setAAD(Buffer.from(`${storeId}:${nextSegSeq}:0`, 'utf8'));
  const ct = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  const lenHeader = Buffer.alloc(4);
  lenHeader.writeUInt32BE(nonce.length + ct.length + tag.length, 0);

  const segHeader = Buffer.alloc(32, 0);
  Buffer.from('CAHS\x01', 'binary').copy(segHeader, 0);
  segHeader.writeBigUInt64BE(BigInt(nextSegSeq), 8);
  segHeader.writeBigUInt64BE(BigInt(now + 5000), 16);

  await writeFile(
    join(env.root, `seg-${String(nextSegSeq).padStart(8, '0')}.cah`),
    Buffer.concat([segHeader, lenHeader, nonce, ct, tag]),
    { mode: 0o600 },
  );

  await assert.rejects(
    SegmentStore.open({
      root: env.root,
      keyProvider: env.keyProvider,
      maxSegmentBytes: 1800,
      hotCacheMaxSegments: 1,
      clock: () => now + 6000,
    }),
    expectCode('invalid-store'),
  );
});

test('SegmentStore.open drains in-flight prefetched read cleanly when an earlier segment is corrupted', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 1800,
    hotCacheMaxSegments: 2,
    clock: () => now,
  });

  try {
    const pad = 'C'.repeat(600);
    for (let seq = 1; seq <= 6; seq++) {
      now = BASE_TIME + seq * 1000;
      await store.append(makeTextObs(seq, `mid-corrupt-${seq}-${pad}`, now));
    }
    assert.ok(store.status().segments >= 4);
  } finally {
    await store.close();
  }

  // Corrupt middle segment 2 while segments 3+ exist and will be prefetched during #load().
  const seg2Path = join(env.root, 'seg-00000002.cah');
  const raw = Buffer.from(await readFile(seg2Path));
  raw[raw.length - 1] = (raw[raw.length - 1] ?? 0) ^ 0xff;
  await writeFile(seg2Path, raw, { mode: 0o600 });

  await assert.rejects(
    SegmentStore.open({
      root: env.root,
      keyProvider: env.keyProvider,
      maxSegmentBytes: 1800,
      hotCacheMaxSegments: 2,
      clock: () => now + 1000,
    }),
    expectCode('invalid-store'),
  );
});

test('SegmentStore.open records lastRecovery telemetry for truncated-tail and removed-short-tail and clears on clean reopen', async (t) => {
  const env = await createTempEnv(t);
  let now = BASE_TIME;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 64 * 1024,
    clock: () => now,
  });

  try {
    assert.equal(store.lastRecovery, null);
    assert.equal(store.status().lastRecovery, undefined);
    await store.append(makeTextObs(1, 'before-crash-1', now + 10));
    await store.append(makeTextObs(2, 'before-crash-2', now + 20));
  } finally {
    await store.close();
  }

  // Append a partial unauthenticated tail frame (23 bytes) simulating power loss mid-write.
  const seg1Path = join(env.root, 'seg-00000001.cah');
  const cleanBytes = Buffer.from(await readFile(seg1Path));
  const partialTail = Buffer.alloc(23, 0xab);
  partialTail.writeUInt32BE(200, 0);
  await writeFile(seg1Path, Buffer.concat([cleanBytes, partialTail]), { mode: 0o600 });

  now = BASE_TIME + 5000;
  const truncatedStore = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 64 * 1024,
    clock: () => now,
  });
  try {
    const expected = {
      segmentSeq: 1,
      action: 'truncated-tail' as const,
      originalBytes: cleanBytes.length + 23,
      healedBytes: cleanBytes.length,
      droppedBytes: 23,
      recoveredAtMs: now,
    };
    assert.deepEqual(truncatedStore.lastRecovery, expected);
    assert.deepEqual(truncatedStore.status().lastRecovery, expected);
    assert.equal(truncatedStore.status().records, 2);
    assert.ok(await truncatedStore.read('inst-tiered:2'));
  } finally {
    await truncatedStore.close();
  }

  // Clean reopen must report no recovery event.
  const cleanReopen = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 64 * 1024,
    clock: () => now + 1000,
  });
  try {
    assert.equal(cleanReopen.lastRecovery, null);
    assert.equal(cleanReopen.status().lastRecovery, undefined);
  } finally {
    await cleanReopen.close();
  }

  // Write a short (< 32-byte) tail segment simulating crash during segment creation.
  await writeFile(join(env.root, 'seg-00000002.cah'), Buffer.alloc(12, 0), { mode: 0o600 });
  now = BASE_TIME + 9000;
  const removedShortStore = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    maxSegmentBytes: 64 * 1024,
    clock: () => now,
  });
  try {
    const expected = {
      segmentSeq: 2,
      action: 'removed-short-tail' as const,
      originalBytes: 12,
      healedBytes: 0,
      droppedBytes: 12,
      recoveredAtMs: now,
    };
    assert.deepEqual(removedShortStore.lastRecovery, expected);
    assert.deepEqual(removedShortStore.status().lastRecovery, expected);
    assert.equal(removedShortStore.status().records, 2);
    assert.equal((await readdir(env.root)).includes('seg-00000002.cah'), false);

    // forget({ all: true }) rotates storeId and must clear stale lastRecovery metadata.
    await removedShortStore.forget({ all: true });
    assert.equal(removedShortStore.lastRecovery, null);
    assert.equal(removedShortStore.status().lastRecovery, undefined);
  } finally {
    await removedShortStore.close();
  }
});

test('SegmentStore validates activeSyncIntervalMs and flushes active segment cleanly on idle and inline sync', async (t) => {
  const env = await createTempEnv(t);
  for (const invalidInterval of [5, 0, -10, 400_000]) {
    await assert.rejects(
      SegmentStore.open({
        root: env.root,
        keyProvider: env.keyProvider,
        activeSyncIntervalMs: invalidInterval,
      }),
      expectCode('invalid-input'),
    );
  }

  const now = BASE_TIME;
  const syncIntervalMs = 100;
  const store = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    activeSyncIntervalMs: syncIntervalMs,
    clock: () => now,
  });
  try {
    await store.append(makeTextObs(1, 'sync-idle-frame', now + 10));
    assert.equal(store.activeSyncCount, 0, 'first frame within sync interval must not force immediate datasync');

    // Bounded poll waiting for the one-shot idle sync timer to flush via #enqueue.
    const deadline = Date.now() + 2000;
    while (store.activeSyncCount < 1 && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.equal(store.activeSyncCount, 1, 'idle sync timer must flush dirty active segment once');

    // Remaining idle past another interval must not reschedule or spin timers.
    await new Promise((resolve) => setTimeout(resolve, syncIntervalMs + 60));
    assert.equal(store.activeSyncCount, 1, 'clean active segment must not wake repeatedly while idle');

    // Subsequent append after interval elapsed must trigger inline periodic sync.
    await store.append(makeTextObs(2, 'sync-inline-frame', now + 20));
    assert.equal(store.activeSyncCount, 2, 'append after interval elapsed must sync inline');
  } finally {
    await store.close();
  }

  const reopened = await SegmentStore.open({
    root: env.root,
    keyProvider: env.keyProvider,
    clock: () => now + 100,
  });
  try {
    assert.equal(reopened.status().records, 2);
    assert.equal(reopened.lastRecovery, null);
  } finally {
    await reopened.close();
  }
});
