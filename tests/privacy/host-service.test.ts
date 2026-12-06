import assert from 'node:assert/strict';
import { appendFile, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import type { TestContext } from 'node:test';
import { CollectorDebugLog } from '../../src/host/collectors/debug-log.ts';
import { EvidenceCorrelator, evidenceMetadata } from '../../src/host/collectors/evidence-correlator.ts';
import { createHistoryService } from '../../src/host/service/history-service.ts';
import type { Observation } from '../../src/shared/protocol/generated.ts';
import { MemoryKeyProvider, SegmentStore } from '../../src/storage/index.ts';

const NOW = 1_700_000_200_000;

async function makeTempDir(t: TestContext): Promise<string> {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'chmcp-host-')));
  t.after(async () => {
    await rm(dir, { recursive: true, force: true });
  });
  return dir;
}

function makeCorrelatedObservation(
  kind: 'surface' | 'selection' | 'input' | 'text',
  seq: number,
  eventTimeMs = NOW + seq * 10,
  monotonicMs = seq * 10,
): Observation {
  const gate = { secure: 'safe', privateState: 'normal', policyRevision: 1 } as const;
  const base = {
    protocolVersion: 1 as const,
    type: 'observation' as const,
    eventId: `run-1:${seq}`,
    instanceId: 'run-1',
    seq,
    eventTimeMs,
    monotonicMs,
    target: {
      kind: 'resolved' as const,
      identity: {
        deviceId: 'dev-1',
        osSessionId: 'audit-1',
        desktopId: 'console-audit-1',
        processId: 999,
        processStartTime: 'unix-ms:1700000000000.000',
        applicationId: 'com.google.antigravity-ide',
        windowId: 'win-1|pipe',
        windowGeneration: 1,
      },
    },
    stamp: {
      captureEpoch: 1,
      focusGeneration: 1,
      foregroundGeneration: 1,
      policyRevision: 1,
    },
    actor: 'unknown' as const,
    relatedActionIds: [],
  };

  if (kind === 'surface') {
    return {
      ...base,
      payload: {
        kind: 'surface.snapshot',
        snapshotId: `s-${seq}`,
        surfaceId: 'surf-1',
        revision: seq,
        source: 'ax.tree',
        scope: 'window',
        mode: 'full',
        nodes: [{ id: 'n1', role: 'text', text: 'never-cached-in-correlator', observedAtMs: eventTimeMs }],
        captureStartMs: eventTimeMs,
        captureEndMs: eventTimeMs,
        gate,
        coverage: { status: 'complete', truncated: false, missingReasons: [] },
        consistency: 'non-atomic',
      },
    };
  }
  if (kind === 'selection') {
    return {
      ...base,
      payload: {
        kind: 'selection.snapshot',
        snapshotId: `sel-${seq}`,
        surfaceId: 'surf-1',
        source: 'ax.range',
        scope: 'selection',
        text: 'selected',
        range: { unit: 'utf16', start: 0, length: 8 },
        captureStartMs: eventTimeMs,
        captureEndMs: eventTimeMs,
        gate,
        coverage: { status: 'partial', truncated: false, missingReasons: ['selection-only'] },
      },
    };
  }
  if (kind === 'input') {
    return {
      ...base,
      payload: {
        kind: 'input.text',
        source: 'cg.unicode',
        scope: 'field',
        eventKind: 'text',
        text: 'typed',
        modifiers: [],
        intervalStartMs: eventTimeMs,
        intervalEndMs: eventTimeMs,
        eventCount: 1,
        surfaceId: 'surf-1',
        gate,
        secureInput: 'inactive',
        coverage: { status: 'partial', truncated: false, missingReasons: ['input-events-partial', 'effect-unverified'] },
        effect: 'unverified',
      },
    };
  }
  return {
    ...base,
    payload: {
      kind: 'text.snapshot',
      snapshotId: `txt-${seq}`,
      editSessionId: 'edit-1',
      nodeId: 'node-1',
      source: 'ax.value',
      scope: 'field',
      valueState: 'read',
      text: 'focused-text',
      range: { unit: 'utf16', start: 0, length: 12 },
      totalLength: 12,
      composition: 'unknown',
      captureStartMs: eventTimeMs,
      captureEndMs: eventTimeMs,
      gate,
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
    },
  };
}

test('EvidenceCorrelator uses typed struct fields, preserves across same-window text, and retains zero body text', () => {
  const correlator = new EvidenceCorrelator();
  const inputObs = makeCorrelatedObservation('input', 1);
  const meta = evidenceMetadata(inputObs);
  assert.ok(meta);
  assert.equal(meta.context.applicationId, 'com.google.antigravity-ide');
  assert.equal(meta.context.surfaceId, 'surf-1');

  correlator.commit(inputObs);
  // Interleaved legacy focused text on the same resolved window preserves prior input seed.
  correlator.commit(makeCorrelatedObservation('text', 2));

  const linkedSurface = correlator.preview(makeCorrelatedObservation('surface', 3));
  assert.deepEqual(linkedSurface.relation, {
    basis: 'temporal-same-surface',
    evidenceIds: ['run-1:1'],
    effect: 'unverified',
  });
  correlator.commit(linkedSurface);

  const serialized = JSON.stringify(correlator);
  assert.equal(serialized.includes('never-cached-in-correlator'), false);
  assert.equal(serialized.includes('typed'), false);
});

test('CollectorDebugLog stays completely off unless enabled and writes rotating JSONL when enabled', async (t) => {
  const base = await makeTempDir(t);
  const disabledDir = join(base, 'disabled-log');
  const offLog = new CollectorDebugLog(disabledDir, false);
  await offLog.prepare();
  offLog.append({ timeMs: NOW, event: 'ignored' });
  await offLog.flush();
  await offLog.close();
  await assert.rejects(lstat(disabledDir), { code: 'ENOENT' });

  const enabledDir = join(base, 'enabled-log');
  const onLog = new CollectorDebugLog(enabledDir, true);
  await onLog.prepare();
  onLog.append({ timeMs: NOW, runId: 'run-42', event: 'collection-start', detail: { ok: true } });
  await onLog.flush();
  await onLog.close();

  const files = await readdir(enabledDir);
  assert.deepEqual(files, ['trace-0.jsonl']);
  const content = JSON.parse((await readFile(join(enabledDir, 'trace-0.jsonl'), 'utf8')).trim());
  assert.equal(content.event, 'collection-start');
  assert.equal(content.runId, 'run-42');
});

test('HistoryService exposes built-in adapters, defaults debugTrace to false, and implements HistoryServiceContract', async (t) => {
  const base = await makeTempDir(t);
  const dataRoot = join(base, 'service-data');
  const keyProvider = new MemoryKeyProvider();

  const service = createHistoryService({
    dataRoot,
    deviceId: 'dev-1',
    keyProvider,
  });

  try {
    const initial = await service.status();
    assert.equal(initial.state, 'not-initialized');

    // reloadCollector on not-initialized service must not touch keys or start capture.
    const reloadedUninit = await service.reloadCollector();
    assert.equal(reloadedUninit.state, 'not-initialized');
    assert.equal(reloadedUninit.storage, null);
    assert.equal(reloadedUninit.collector, null);
    assert.deepEqual(
      initial.adapters.map((a) => a.id),
      ['generic', 'vscode-family', 'browser-family', 'terminal-family', 'qq', 'feishu', 'wechat', 'slack', 'typora', 'figma'],
    );
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'wechat')?.bundleIds,
      ['com.tencent.xinWeChat', 'wechat.exe', 'weixin.exe'],
    );
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'slack')?.bundleIds,
      ['com.tinyspeck.slackmacgap', 'slack.exe', '91750d7e.slack'],
    );
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'typora')?.bundleIds,
      ['abnerworks.Typora', 'typora.exe'],
    );
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'figma')?.bundleIds,
      ['com.figma.Desktop', 'figma.exe'],
    );
    assert.equal(initial.adapters.find((a) => a.id === 'figma')?.mode, 'custom');
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'qq')?.bundleIds,
      ['com.tencent.qq', 'qq.exe'],
    );
    assert.deepEqual(
      initial.adapters.find((a) => a.id === 'feishu')?.bundleIds,
      ['com.electron.lark', 'com.bytedance.feishu', 'feishu.exe', 'lark.exe'],
    );
    for (const id of ['com.google.antigravity', 'com.google.antigravity-ide', 'antigravity.exe', 'antigravityide.exe', 'code.exe', 'cursor.exe']) {
      assert.ok(
        initial.adapters.find((a) => a.id === 'vscode-family')?.bundleIds.includes(id),
        `expected vscode-family to include ${id}`,
      );
    }
    for (const id of ['com.google.Chrome', 'chrome.exe', 'msedge.exe', 'firefox.exe']) {
      assert.ok(
        initial.adapters.find((a) => a.id === 'browser-family')?.bundleIds.includes(id),
        `expected browser-family to include ${id}`,
      );
    }
    for (const id of ['com.apple.Terminal', 'windowsterminal.exe', 'wt.exe']) {
      assert.ok(
        initial.adapters.find((a) => a.id === 'terminal-family')?.bundleIds.includes(id),
        `expected terminal-family to include ${id}`,
      );
    }

    const initialized = await service.initializeKey();
    assert.equal(initialized.state, 'stopped');
    assert.equal(initialized.storage?.records, 0);
    // reloadCollector on stopped service keeps state stopped and never starts capture.
    const reloadedStopped = await service.reloadCollector();
    assert.equal(reloadedStopped.state, 'stopped');
    assert.equal(reloadedStopped.collector, null);
    // Default debugTrace=false creates no debug-log directory.
    await assert.rejects(lstat(join(dataRoot, 'debug-log')), { code: 'ENOENT' });
    await service.close();

    // Seed one recent surface record via SegmentStore, then reopen HistoryService and query via contract.
    const recentNow = Date.now();
    const seededStore = await SegmentStore.open({ root: dataRoot, keyProvider, clock: () => recentNow });
    await seededStore.append(makeCorrelatedObservation('surface', 1, recentNow));
    await seededStore.close();

    const reopenedService = createHistoryService({
      dataRoot,
      deviceId: 'dev-1',
      keyProvider,
    });
    try {
      const searchRes = await reopenedService.search({ applicationId: 'com.google.antigravity-ide' });
      assert.equal(searchRes.records.length, 1);

      const readRes = await reopenedService.read('s-1');
      assert.equal(readRes.found, true);
      assert.equal(readRes.record?.eventId, 'run-1:1');

      const layoutRes = await reopenedService.layout({ snapshotId: 's-1' });
      assert.equal(layoutRes.found, true);

      const forgetRes = await reopenedService.forget({ all: true });
      assert.equal(forgetRes.deletedSegments, 1);
      assert.equal(forgetRes.remainingRecords, 0);
    } finally {
      await reopenedService.close();
    }

    // Reopening without explicit deviceId reuses persisted device.id instead of fluctuating OS hostname.
    const autoDeviceService = createHistoryService({
      dataRoot,
      keyProvider,
    });
    try {
      const autoStatus = await autoDeviceService.status();
      assert.equal(autoStatus.deviceId, 'dev-1');
    } finally {
      await autoDeviceService.close();
    }
  } finally {
    await service.close();
  }
});

test('HistoryService exposes live storageInitProgress during initializeKey and clears it on success and failure', async (t) => {
  const base = await makeTempDir(t);
  const dataRoot = join(base, 'progress-data');
  const backingKey = new MemoryKeyProvider();
  const keyBytes = await backingKey.getOrCreateKey();

  // Seed a small multi-segment store first.
  const recentNow = Date.now();
  const seeded = await SegmentStore.open({
    root: dataRoot,
    keyProvider: backingKey,
    maxSegmentBytes: 1800,
    clock: () => recentNow,
  });
  for (let seq = 1; seq <= 4; seq++) {
    await seeded.append(makeCorrelatedObservation('surface', seq, recentNow + seq * 10));
  }
  await seeded.close();

  // Controlled key provider that pauses inside getOrCreateKey so status() can observe live init progress.
  let enteredGetOrCreate!: () => void;
  const inGetOrCreate = new Promise<void>((resolve) => {
    enteredGetOrCreate = resolve;
  });
  let releaseGetOrCreate!: () => void;
  const gate = new Promise<void>((resolve) => {
    releaseGetOrCreate = resolve;
  });

  const gatedProvider = {
    getOrCreateKey: async () => {
      enteredGetOrCreate();
      await gate;
      return Buffer.from(keyBytes);
    },
    readKey: async () => Buffer.from(keyBytes),
    deleteKey: async () => {},
  };

  const service = createHistoryService({
    dataRoot,
    deviceId: 'dev-progress',
    keyProvider: gatedProvider,
    maxSegmentBytes: 1800,
  });

  try {
    assert.equal((await service.status()).storageInitProgress, undefined);

    const initPromise = service.initializeKey();
    await inGetOrCreate;

    // status() is non-blocking even while initializeKey() holds exclusive().
    const duringKey = await service.status();
    assert.equal(duringKey.state, 'not-initialized');
    assert.deepEqual(duringKey.storageInitProgress, {
      phase: 'key',
      segmentsLoaded: 0,
      segmentsTotal: 0,
      bytesLoaded: 0,
      bytesTotal: 0,
    });

    releaseGetOrCreate();
    const afterInit = await initPromise;
    assert.equal(afterInit.state, 'stopped');
    assert.equal(afterInit.storageInitProgress, undefined);
    assert.equal(afterInit.storage?.records, 4);
    assert.equal((await service.status()).storageInitProgress, undefined);
  } finally {
    await service.close();
  }

  // Failure path: storageInitProgress must be cleared when key initialization rejects.
  const failingService = createHistoryService({
    dataRoot: join(base, 'failing-data'),
    deviceId: 'dev-fail',
    keyProvider: {
      getOrCreateKey: async () => {
        throw new Error('keychain-denied');
      },
      readKey: async () => {
        throw new Error('keychain-denied');
      },
      deleteKey: async () => {},
    },
  });
  try {
    await assert.rejects(failingService.initializeKey());
    assert.equal((await failingService.status()).storageInitProgress, undefined);
  } finally {
    await failingService.close();
  }
});

test('CollectorDebugLog resumes newest ring slot on restart, evicts oldest slot, and rejects symlinks/invalid options', async (t) => {
  const base = await makeTempDir(t);
  assert.throws(() => new CollectorDebugLog(base, true, { filePrefix: '../escape' }), /invalid-debug-log-options/);
  assert.throws(() => new CollectorDebugLog(base, true, { filePrefix: 'a'.repeat(33) }), /invalid-debug-log-options/);
  assert.throws(() => new CollectorDebugLog(base, true, { maxFiles: 0 }), /invalid-debug-log-options/);
  assert.throws(() => new CollectorDebugLog(base, true, { maxFileBytes: 128 }), /invalid-debug-log-options/);

  const ringDir = join(base, 'ring-resume');
  const opts = { filePrefix: 'lifecycle', maxFiles: 3, maxFileBytes: 1024 };
  const log1 = new CollectorDebugLog(ringDir, true, opts);
  await log1.prepare();

  const filler = 'x'.repeat(200);
  // Each line is ~265 B: 3 lines fit in slot 0 (~795 B), 4th spills into slot 1 (~265 B, partial).
  for (let i = 0; i < 4; i++) {
    log1.append({ timeMs: NOW + i, event: `run1-ev-${i}`, detail: { pad: filler } });
  }
  await log1.close();

  const slot0Path = join(ringDir, 'lifecycle-0.jsonl');
  const slot1Path = join(ringDir, 'lifecycle-1.jsonl');
  const slot2Path = join(ringDir, 'lifecycle-2.jsonl');
  // Make slot 0 strictly older than slot 1 so mtime ordering is deterministic on every filesystem.
  await utimes(slot0Path, new Date(NOW - 60_000), new Date(NOW - 60_000));
  await utimes(slot1Path, new Date(NOW), new Date(NOW));

  const preRestartSlot1 = await readFile(slot1Path, 'utf8');
  assert.ok(preRestartSlot1.includes('run1-ev-3'));

  // Reopen after simulated crash/restart: must append into newest slot 1, then rotate into slot 2 (never truncating slot 1 first).
  const log2 = new CollectorDebugLog(ringDir, true, opts);
  await log2.prepare();
  for (let i = 0; i < 4; i++) {
    log2.append({ timeMs: NOW + 1000 + i, event: `run2-ev-${i}`, detail: { pad: filler } });
  }
  await log2.close();

  const postRestartSlot1 = await readFile(slot1Path, 'utf8');
  assert.ok(postRestartSlot1.includes('run1-ev-3'), 'newest pre-crash slot must not be truncated on restart');
  assert.ok(postRestartSlot1.includes('run2-ev-0'), 'restart must resume appending to newest pre-crash slot');
  const slot2Content = await readFile(slot2Path, 'utf8');
  assert.ok(slot2Content.includes('run2-ev-3'), 'rotation after resuming slot 1 must advance into slot 2');

  // Wrap-around with identical mtime: slot 2 is nearly full while wrapped slot 0 is fresh/smaller;
  // resume must pick smaller slot 0 rather than older higher-index slot 2.
  const wrapDir = join(base, 'ring-wrap');
  await mkdir(wrapDir, { recursive: true, mode: 0o700 });
  const wrapSlot0 = join(wrapDir, 'lifecycle-0.jsonl');
  const wrapSlot1 = join(wrapDir, 'lifecycle-1.jsonl');
  const wrapSlot2 = join(wrapDir, 'lifecycle-2.jsonl');
  await writeFile(wrapSlot0, JSON.stringify({ timeMs: NOW, event: 'wrap-newest-slot0' }) + '\n', { mode: 0o600 });
  await writeFile(wrapSlot1, 'a'.repeat(900) + '\n', { mode: 0o600 });
  await writeFile(wrapSlot2, 'b'.repeat(900) + '\n', { mode: 0o600 });
  const sameTime = new Date(NOW);
  await utimes(wrapSlot1, new Date(NOW - 10_000), new Date(NOW - 10_000));
  await utimes(wrapSlot2, sameTime, sameTime);
  await utimes(wrapSlot0, sameTime, sameTime);

  const wrapLog = new CollectorDebugLog(wrapDir, true, opts);
  await wrapLog.prepare();
  wrapLog.append({ timeMs: NOW + 50, event: 'wrap-appended-to-slot0' });
  await Promise.all([wrapLog.close(), wrapLog.close()]);
  const postWrapSlot0 = await readFile(wrapSlot0, 'utf8');
  assert.ok(postWrapSlot0.includes('wrap-newest-slot0'));
  assert.ok(postWrapSlot0.includes('wrap-appended-to-slot0'));

  const dirLinkType = process.platform === 'win32' ? 'junction' : undefined;

  // Symlinked slot file must fail closed without following or overwriting the target.
  const symDir = join(base, 'sym-log');
  const outsideTarget = join(base, 'outside.txt');
  await writeFile(outsideTarget, 'untouched', 'utf8');
  const symLogSetup = new CollectorDebugLog(symDir, true, { filePrefix: 'lifecycle', maxFiles: 2, maxFileBytes: 1024 });
  await symLogSetup.prepare();
  await symLogSetup.close();
  await rm(join(symDir, 'lifecycle-0.jsonl'));
  let fileSymlinkCreated = false;
  try {
    await symlink(outsideTarget, join(symDir, 'lifecycle-0.jsonl'));
    fileSymlinkCreated = true;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    if (!(process.platform === 'win32' && (code === 'EPERM' || code === 'EACCES'))) {
      throw error;
    }
  }
  if (fileSymlinkCreated) {
    const symLog = new CollectorDebugLog(symDir, true, { filePrefix: 'lifecycle', maxFiles: 2, maxFileBytes: 1024 });
    await symLog.prepare();
    symLog.append({ timeMs: NOW, event: 'should-not-write' });
    await symLog.close();
    assert.equal(await readFile(outsideTarget, 'utf8'), 'untouched');
  }

  // Symlinked log directory itself must fail closed without creating files in the target directory.
  const outsideDir = join(base, 'outside-dir');
  await mkdir(outsideDir, { recursive: true, mode: 0o700 });
  const symlinkedLogDir = join(base, 'symlinked-debug-log');
  await symlink(outsideDir, symlinkedLogDir, dirLinkType);
  const symDirLog = new CollectorDebugLog(symlinkedLogDir, true, { filePrefix: 'lifecycle', maxFiles: 2, maxFileBytes: 1024 });
  await symDirLog.prepare();
  symDirLog.append({ timeMs: NOW, event: 'should-not-write-dir' });
  await symDirLog.close();
  assert.deepEqual(await readdir(outsideDir), []);
});

test('HistoryService logs storage-tail-healed and storage-opened into dedicated lifecycle log when debugTrace=true', async (t) => {
  const base = await makeTempDir(t);
  const dataRoot = join(base, 'healed-service');
  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();

  const recentNow = Date.now();
  const seeded = await SegmentStore.open({ root: dataRoot, keyProvider, clock: () => recentNow });
  await seeded.append(makeCorrelatedObservation('surface', 1, recentNow));
  await seeded.close();

  // Append a 17-byte partial frame (valid 4-byte length header > remaining bytes) simulating crash mid-write.
  const partial17 = Buffer.alloc(17, 0xcd);
  partial17.writeUInt32BE(200, 0);
  await appendFile(join(dataRoot, 'seg-00000001.cah'), partial17);

  // With debugTrace=false, lastRecovery is surfaced via status() without creating debug-log/.
  const quietSvc = createHistoryService({ dataRoot, deviceId: 'dev-quiet', keyProvider, debugTrace: false });
  try {
    const st = await quietSvc.initializeKey();
    assert.equal(st.storage?.lastRecovery?.action, 'truncated-tail');
    assert.equal(st.storage?.lastRecovery?.droppedBytes, 17);
    await assert.rejects(lstat(join(dataRoot, 'debug-log')), { code: 'ENOENT' });
  } finally {
    await quietSvc.close();
  }

  // Append another partial tail write and open with debugTrace=true to verify lifecycle-0.jsonl persistence.
  const partial19 = Buffer.alloc(19, 0xef);
  partial19.writeUInt32BE(200, 0);
  await appendFile(join(dataRoot, 'seg-00000001.cah'), partial19);
  const tracedSvc = createHistoryService({ dataRoot, deviceId: 'dev-traced', keyProvider, debugTrace: true });
  try {
    const st = await tracedSvc.initializeKey();
    assert.equal(st.storage?.lastRecovery?.action, 'truncated-tail');
    assert.equal(st.storage?.lastRecovery?.droppedBytes, 19);

    const lifecyclePath = join(dataRoot, 'debug-log', 'lifecycle-0.jsonl');
    const entries = (await readFile(lifecyclePath, 'utf8'))
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as { event: string; detail?: Record<string, unknown> });

    const healedEntry = entries.find((e) => e.event === 'storage-tail-healed');
    assert.ok(healedEntry);
    assert.equal(healedEntry.detail?.segmentSeq, 1);
    assert.equal(healedEntry.detail?.action, 'truncated-tail');
    assert.equal(healedEntry.detail?.droppedBytes, 19);

    const openedEntry = entries.find((e) => e.event === 'storage-opened');
    assert.ok(openedEntry);
    assert.equal(openedEntry.detail?.healed, true);
    assert.equal(openedEntry.detail?.records, 1);
  } finally {
    await tracedSvc.close();
  }

  // Verify service-close entry queued right before close() was drained and persisted cleanly.
  const finalEntries = (await readFile(join(dataRoot, 'debug-log', 'lifecycle-0.jsonl'), 'utf8'))
    .trim()
    .split('\n')
    .map((line) => JSON.parse(line) as { event: string; detail?: Record<string, unknown> });
  assert.ok(finalEntries.some((e) => e.event === 'service-close' && e.detail?.failed === false));

  const dirLinkType = process.platform === 'win32' ? 'junction' : undefined;

  // Security & non-creation invariants when debugTrace=true:
  // 1) Symlinked dataRoot must fail with unsafe-path and never create debug-log/ in the symlink target.
  const outsideTargetDir = join(base, 'symlink-target-root');
  await mkdir(outsideTargetDir, { recursive: true, mode: 0o700 });
  const symlinkedDataRoot = join(base, 'symlink-data-root');
  await symlink(outsideTargetDir, symlinkedDataRoot, dirLinkType);
  const symRootSvc = createHistoryService({
    dataRoot: symlinkedDataRoot,
    deviceId: 'dev-sym-root',
    keyProvider,
    debugTrace: true,
  });
  try {
    await assert.rejects(symRootSvc.initializeKey(), { message: 'unsafe-path' });
    assert.deepEqual(await readdir(outsideTargetDir), []);
  } finally {
    await symRootSvc.close();
  }

  // 2) Ancestor symlink with existing 0o700 leaf + existing store.lock + missing key must never write
  // debug-log/ through the symlink chain (specifically exercising assertExistingSafeDirectory).
  const ancestorReal = join(base, 'ancestor-real');
  const ancestorLeaf = join(ancestorReal, 'leaf-data');
  await mkdir(ancestorLeaf, { recursive: true, mode: 0o700 });
  await writeFile(join(ancestorLeaf, 'store.lock'), '', { mode: 0o600 });
  const ancestorLink = join(base, 'ancestor-link');
  await symlink(ancestorReal, ancestorLink, dirLinkType);
  const ancestorMissingKeySvc = createHistoryService({
    dataRoot: join(ancestorLink, 'leaf-data'),
    deviceId: 'dev-anc-sym',
    keyProvider: new MemoryKeyProvider(),
    debugTrace: true,
  });
  try {
    await assert.rejects(ancestorMissingKeySvc.search({}));
    assert.deepEqual(await readdir(ancestorLeaf), ['store.lock']);
  } finally {
    await ancestorMissingKeySvc.close();
  }

  // 3) Live lock contention (both same-key already-owned and pre-lock missing-key failure)
  // must never create or write into the active daemon's debug-log/.
  const ownedRoot = join(base, 'owned-root');
  const ownerStore = await SegmentStore.open({ root: ownedRoot, keyProvider, clock: () => recentNow });
  const contenderSvc = createHistoryService({
    dataRoot: ownedRoot,
    deviceId: 'dev-contender',
    keyProvider,
    debugTrace: true,
  });
  const missingKeyContenderSvc = createHistoryService({
    dataRoot: ownedRoot,
    deviceId: 'dev-contender-nokey',
    keyProvider: new MemoryKeyProvider(),
    debugTrace: true,
  });
  try {
    await assert.rejects(contenderSvc.initializeKey(), { message: 'already-owned' });
    await assert.rejects(missingKeyContenderSvc.search({}));
    await assert.rejects(lstat(join(ownedRoot, 'debug-log')), { code: 'ENOENT' });
  } finally {
    await contenderSvc.close();
    await missingKeyContenderSvc.close();
    await ownerStore.close();
  }

  // Once the owner releases store.lock, a failed open on the initialized store records
  // storage-open-failed under an ephemeral lock and releases both lock and FD immediately.
  const wrongKey = new MemoryKeyProvider();
  await wrongKey.getOrCreateKey();
  const wrongKeySvc = createHistoryService({
    dataRoot: ownedRoot,
    deviceId: 'dev-wrong-key',
    keyProvider: wrongKey,
    debugTrace: true,
  });
  try {
    await assert.rejects(wrongKeySvc.search({}), { message: 'authentication-failed' });
    const failEntries = (await readFile(join(ownedRoot, 'debug-log', 'lifecycle-0.jsonl'), 'utf8'))
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as { event: string; detail?: Record<string, unknown> });
    assert.ok(failEntries.some((e) => e.event === 'storage-open-failed' && e.detail?.reason === 'authentication-failed'));

    // Verify ephemeral lock was released so a valid opener can acquire store.lock immediately.
    const validReopen = await SegmentStore.open({ root: ownedRoot, keyProvider, clock: () => recentNow });
    await validReopen.close();
  } finally {
    await wrongKeySvc.close();
  }

  // 4) Failed openStore() when key is missing and dataRoot does not exist must not create dataRoot or debug-log/.
  const missingRoot = join(base, 'never-created-root');
  const uninitKeyProvider = new MemoryKeyProvider();
  const missingKeySvc = createHistoryService({
    dataRoot: missingRoot,
    deviceId: 'dev-missing-key',
    keyProvider: uninitKeyProvider,
    debugTrace: true,
  });
  try {
    await assert.rejects(missingKeySvc.search({}));
    await assert.rejects(lstat(missingRoot), { code: 'ENOENT' });
  } finally {
    await missingKeySvc.close();
  }
});
