import assert from 'node:assert/strict';
import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';
import { lstat, readdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { performance } from 'node:perf_hooks';
import test from 'node:test';
import { LIMITS } from '../../src/shared/protocol/generated.ts';
import type { Observation, SurfaceNode, SurfaceSnapshot } from '../../src/shared/protocol/generated.ts';
import { validateMessage } from '../../src/shared/protocol/validate.ts';
import { normalizeHistoryLayoutRequest, projectHistoryLayout } from '../../src/host/service/history-layout.ts';
import {
  applySurfaceNodesPatch,
  computeSurfaceNodesPatch,
  DEFAULT_MAX_SURFACE_DELTA_CHAIN_DEPTH,
  MIN_SURFACE_DELTA_BYTES,
  SEGMENT_HEADER_BYTES,
  SegmentStore,
  shouldStoreSurfacePatch,
  StorageError,
} from '../../src/storage/index.ts';
import { APP, NOW, observation, temporary } from '../integration/history-store-fixtures.ts';

const SEGMENT_MAGIC = Buffer.from('CAHS\x01', 'binary');
const GCM_NONCE_BYTES = 12;
const GCM_TAG_BYTES = 16;

function expectStorageCode(code: StorageError['code']): (err: unknown) => boolean {
  return (err: unknown) => err instanceof StorageError && err.code === code;
}

function sha256Hex(value: string): string {
  return createHash('sha256').update(value, 'utf8').digest('hex');
}

function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  if (Array.isArray(value)) return '[' + value.map(canonicalJson).join(',') + ']';
  const obj = value as Record<string, unknown>;
  return (
    '{' +
    Object.keys(obj)
      .sort()
      .map((k) => JSON.stringify(k) + ':' + canonicalJson(obj[k]))
      .join(',') +
    '}'
  );
}

function encodeSegmentHeader(segmentSeq: number, createdAtMs: number): Buffer {
  const header = Buffer.alloc(SEGMENT_HEADER_BYTES, 0);
  SEGMENT_MAGIC.copy(header, 0);
  header.writeBigUInt64BE(BigInt(segmentSeq), 8);
  header.writeBigUInt64BE(BigInt(createdAtMs), 16);
  return header;
}

function encryptRawPlaintext(
  plainUtf8: string,
  key: Buffer,
  storeId: string,
  segmentSeq: number,
  frameIndex: number,
): Buffer {
  const plain = Buffer.from(plainUtf8, 'utf8');
  const nonce = randomBytes(GCM_NONCE_BYTES);
  const cipher = createCipheriv('aes-256-gcm', key, nonce);
  cipher.setAAD(Buffer.from(`${storeId}:${segmentSeq}:${frameIndex}`, 'utf8'));
  const encrypted = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  const bodyLen = GCM_NONCE_BYTES + encrypted.length + GCM_TAG_BYTES;
  const lenBuf = Buffer.allocUnsafe(4);
  lenBuf.writeUInt32BE(bodyLen, 0);
  return Buffer.concat([lenBuf, nonce, encrypted, tag]);
}

function encryptRawFrame(
  payload: unknown,
  key: Buffer,
  storeId: string,
  segmentSeq: number,
  frameIndex: number,
): Buffer {
  return encryptRawPlaintext(canonicalJson(payload), key, storeId, segmentSeq, frameIndex);
}

async function decryptSegmentFrames(
  filePath: string,
  key: Buffer,
  storeId: string,
  segmentSeq: number,
): Promise<Array<Record<string, unknown>>> {
  const raw = await readFile(filePath);
  let offset = SEGMENT_HEADER_BYTES;
  let frameIndex = 0;
  const frames: Array<Record<string, unknown>> = [];
  while (offset < raw.length) {
    const bodyLen = raw.readUInt32BE(offset);
    const body = raw.subarray(offset + 4, offset + 4 + bodyLen);
    const nonce = body.subarray(0, GCM_NONCE_BYTES);
    const ciphertext = body.subarray(GCM_NONCE_BYTES, body.length - GCM_TAG_BYTES);
    const tag = body.subarray(body.length - GCM_TAG_BYTES);
    const decipher = createDecipheriv('aes-256-gcm', key, nonce);
    decipher.setAAD(Buffer.from(`${storeId}:${segmentSeq}:${frameIndex}`, 'utf8'));
    decipher.setAuthTag(tag);
    const plain = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
    frames.push(JSON.parse(plain.toString('utf8')) as Record<string, unknown>);
    offset += 4 + bodyLen;
    frameIndex += 1;
  }
  return frames;
}

function makeRealisticNodes(
  captureStartMs: number,
  options: {
    count?: number;
    idPrefix?: string;
    scrollOffsetY?: number;
    focusedIndex?: number;
    overrideText?: Record<number, string>;
    boundsLagMs?: number;
    withGeometry?: boolean;
  } = {},
): SurfaceNode[] {
  const count = options.count ?? 48;
  const idPrefix = options.idPrefix ?? '550e8400-e29b-41d4-a716-44665544';
  const scrollY = options.scrollOffsetY ?? 0;
  const focusedIndex = options.focusedIndex ?? 2;
  const boundsLagMs = options.boundsLagMs ?? 0;
  const withGeometry = options.withGeometry ?? true;

  const nodes: SurfaceNode[] = [];
  const rootId = `${idPrefix}0000`;
  nodes.push({
    id: rootId,
    role: 'container',
    observedAtMs: captureStartMs,
    ...(withGeometry
      ? {
          bounds: { x: 0, y: 0, width: 1440, height: 900 },
          boundsObservedAtMs: captureStartMs + boundsLagMs,
        }
      : {}),
    axRole: 'AXWindow',
    focused: false,
  });

  for (let i = 1; i < count; i++) {
    const id = `${idPrefix}${String(i).padStart(4, '0')}`;
    const obsAt = captureStartMs + (i % 12);
    const defaultText = `Parameter-${i}: steady value reading ${(i * 1.25).toFixed(2)} units (中文注释 𠮷) in inspector panel row ${i}`;
    const text = options.overrideText?.[i] ?? defaultText;
    nodes.push({
      id,
      parentId: rootId,
      role: i % 5 === 0 ? 'editable' : 'text',
      text,
      observedAtMs: obsAt,
      ...(withGeometry
        ? {
            bounds: { x: 24 + (i % 3) * 160, y: 40 + i * 22 - scrollY, width: 320, height: 20 },
            boundsObservedAtMs: obsAt + boundsLagMs,
          }
        : {}),
      axRole: i % 5 === 0 ? 'AXTextField' : 'AXStaticText',
      focused: i === focusedIndex,
    });
  }
  return nodes;
}

function makeSurfaceObservation(
  seq: number,
  nodes: SurfaceNode[],
  options: {
    eventTimeMs?: number;
    captureStartMs?: number;
    captureEndMs?: number;
    surfaceId?: string;
    windowId?: string;
    windowGeneration?: number;
    scope?: 'window' | 'region';
    source?: SurfaceSnapshot['source'];
    mode?: 'full' | 'diff';
    revision?: number;
    baseRevision?: number;
    changes?: { added: string[]; updated: string[]; removed: string[] };
    complete?: boolean;
    withGeometry?: boolean;
  } = {},
): Observation {
  const captureStartMs = options.captureStartMs ?? options.eventTimeMs ?? NOW + seq * 1000;
  const captureEndMs = options.captureEndMs ?? captureStartMs + 20;
  const eventTimeMs = options.eventTimeMs ?? captureEndMs;
  const complete = options.complete ?? false;
  const withGeometry = options.withGeometry ?? true;
  const mode = options.mode ?? 'full';

  const payload: SurfaceSnapshot = {
    kind: 'surface.snapshot',
    snapshotId: `surface-snap-${seq}`,
    surfaceId: options.surfaceId ?? 'surface-main',
    revision: options.revision ?? seq,
    source: options.source ?? 'ax.tree',
    scope: options.scope ?? 'window',
    mode,
    nodes,
    ...(mode === 'diff'
      ? {
          baseRevision: options.baseRevision ?? Math.max(0, (options.revision ?? seq) - 1),
          changes: options.changes ?? { added: [], updated: [], removed: [] },
        }
      : {}),
    ...(withGeometry
      ? {
          geometry: {
            coordinateSpace: 'window-top-left-point',
            windowSize: { width: 1440, height: 900 },
            observedAtMs: captureEndMs,
          },
        }
      : {}),
    captureStartMs,
    captureEndMs,
    coverage: complete
      ? { status: 'complete', truncated: false, missingReasons: [] }
      : { status: 'partial', truncated: true, missingReasons: ['bounded-ax-tree', 'tree-output-budget'] },
    gate: { secure: 'safe', privateState: 'normal', policyRevision: 1 },
    consistency: 'non-atomic',
  };

  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: `synthetic-instance:${seq}`,
    instanceId: 'synthetic-instance',
    seq,
    eventTimeMs,
    monotonicMs: seq * 10,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'synthetic-device',
        osSessionId: 'synthetic-session',
        desktopId: 'synthetic-desktop',
        processId: 123,
        processStartTime: 'synthetic-start',
        applicationId: APP,
        windowId: options.windowId ?? 'synthetic-window-1',
        windowGeneration: options.windowGeneration ?? 1,
      },
    },
    stamp: { captureEpoch: 1, focusGeneration: 1, foregroundGeneration: 1, policyRevision: 1 },
    actor: 'unknown',
    relatedActionIds: [],
    payload,
  };
}

test('computeSurfaceNodesPatch & applySurfaceNodesPatch round-trip lossless across tuples, bounds shifts, reorders, and reject malformed patches', () => {
  const t1 = NOW;
  const t2 = NOW + 5000;
  const before: SurfaceNode[] = [
    {
      id: 'n-root',
      role: 'container',
      observedAtMs: t1,
      bounds: { x: 0, y: 0, width: 1200, height: 800 },
      boundsObservedAtMs: t1,
      axRole: 'AXWindow',
      focused: false,
    },
    {
      id: 'n-unchanged-same-ts',
      parentId: 'n-root',
      role: 'text',
      text: 'Exposure: 72.5 中文 𠮷',
      observedAtMs: t1 + 2,
      bounds: { x: 10, y: 20, width: 200, height: 18 },
      boundsObservedAtMs: t1 + 2,
      axRole: 'AXStaticText',
      focused: false,
    },
    {
      id: 'n-unchanged-split-ts',
      parentId: 'n-root',
      role: 'text',
      text: 'Gain: 1.50',
      observedAtMs: t1 + 3,
      bounds: { x: 10, y: 44, width: 200, height: 18 },
      boundsObservedAtMs: t1 + 5,
      axRole: 'AXStaticText',
    },
    {
      id: 'n-scroll-shifted',
      parentId: 'n-root',
      role: 'text',
      text: 'Long paragraph that stays identical while scrolling across negative & fractional Retina coords',
      observedAtMs: t1 + 4,
      bounds: { x: 10, y: 120, width: 400, height: 36 },
      boundsObservedAtMs: t1 + 4,
      axRole: 'AXStaticText',
      focused: false,
    },
    {
      id: 'n-no-bounds',
      parentId: 'n-root',
      role: 'other',
      text: 'Status',
      observedAtMs: t1 + 5,
    },
    {
      id: 'n-bounds-appear',
      parentId: 'n-root',
      role: 'text',
      text: 'Deferred layout',
      observedAtMs: t1 + 6,
    },
    {
      id: 'n-bounds-disappear',
      parentId: 'n-root',
      role: 'text',
      text: 'Geometry dropped',
      observedAtMs: t1 + 7,
      bounds: { x: 10, y: 200, width: 100, height: 16 },
      boundsObservedAtMs: t1 + 7,
    },
    {
      id: 'n-removed',
      parentId: 'n-root',
      role: 'text',
      text: 'Gone in frame 2',
      observedAtMs: t1 + 8,
    },
    {
      id: 'n-focus-diff',
      parentId: 'n-root',
      role: 'editable',
      text: 'Input value',
      observedAtMs: t1 + 9,
      focused: false,
    },
    {
      id: 'n-empty-text',
      parentId: 'n-root',
      role: 'editable',
      text: '',
      observedAtMs: t1 + 10,
    },
  ];

  const after: SurfaceNode[] = [
    // Reordered: n-root stays 0, n-scroll-shifted moves before n-unchanged-same-ts.
    {
      id: 'n-root',
      role: 'container',
      observedAtMs: t2,
      bounds: { x: 0, y: 0, width: 1200, height: 800 },
      boundsObservedAtMs: t2,
      axRole: 'AXWindow',
      focused: false,
    },
    {
      id: 'n-scroll-shifted',
      parentId: 'n-root',
      role: 'text',
      text: 'Long paragraph that stays identical while scrolling across negative & fractional Retina coords',
      observedAtMs: t2 + 1,
      bounds: { x: -12.5, y: -40.25, width: 400.5, height: 36 },
      boundsObservedAtMs: t2 + 3,
      axRole: 'AXStaticText',
      focused: false,
    },
    {
      id: 'n-unchanged-same-ts',
      parentId: 'n-root',
      role: 'text',
      text: 'Exposure: 72.5 中文 𠮷',
      observedAtMs: t2 + 4,
      bounds: { x: 10, y: 20, width: 200, height: 18 },
      boundsObservedAtMs: t2 + 4,
      axRole: 'AXStaticText',
      focused: false,
    },
    {
      id: 'n-unchanged-split-ts',
      parentId: 'n-root',
      role: 'text',
      text: 'Gain: 1.50',
      observedAtMs: t2 + 5,
      bounds: { x: 10, y: 44, width: 200, height: 18 },
      boundsObservedAtMs: t2 + 9,
      axRole: 'AXStaticText',
    },
    {
      id: 'n-no-bounds',
      parentId: 'n-root',
      role: 'other',
      text: 'Status',
      observedAtMs: t2 + 6,
    },
    {
      id: 'n-bounds-appear',
      parentId: 'n-root',
      role: 'text',
      text: 'Deferred layout',
      observedAtMs: t2 + 7,
      bounds: { x: 50, y: 60, width: 140, height: 22 },
      boundsObservedAtMs: t2 + 8,
    },
    {
      id: 'n-bounds-disappear',
      parentId: 'n-root',
      role: 'text',
      text: 'Geometry dropped',
      observedAtMs: t2 + 10,
    },
    // focused: false -> omitted (undefined) must stay full node to preserve canonicalJson exactness.
    {
      id: 'n-focus-diff',
      parentId: 'n-root',
      role: 'editable',
      text: 'Input value',
      observedAtMs: t2 + 11,
    },
    // text: "" -> omitted (undefined) must stay full node to preserve canonicalJson exactness.
    {
      id: 'n-empty-text',
      parentId: 'n-root',
      role: 'editable',
      observedAtMs: t2 + 11,
    },
    {
      id: 'n-added',
      parentId: 'n-root',
      role: 'text',
      text: 'Brand new row',
      observedAtMs: t2 + 12,
      bounds: { x: 10, y: 300, width: 220, height: 20 },
      boundsObservedAtMs: t2 + 12,
      axRole: 'AXStaticText',
      focused: true,
    },
  ];

  const patch = computeSurfaceNodesPatch(before, after, t2, t2 + 20);
  // Check exact compact tuple forms selected.
  assert.deepEqual(patch.nodes[0], [0, 0]);
  assert.deepEqual(patch.nodes[1], [3, 1, 3, [-12.5, -40.25, 400.5, 36]]);
  assert.deepEqual(patch.nodes[2], [1, 4]);
  assert.deepEqual(patch.nodes[3], [2, 5, 9]);
  assert.deepEqual(patch.nodes[4], [4, 6]);
  assert.deepEqual(patch.nodes[5], [5, 7, 8, [50, 60, 140, 22]]);
  assert.equal(Array.isArray(patch.nodes[6]), false, 'bounds disappearance emits full object');
  assert.equal(Array.isArray(patch.nodes[7]), false, 'focused false vs undefined emits full object');
  assert.equal(Array.isArray(patch.nodes[8]), false, 'text empty string vs undefined emits full object');
  assert.equal(Array.isArray(patch.nodes[9]), false, 'added node emits full object');

  const reconstructed = applySurfaceNodesPatch(before, patch, t2, t2 + 20);
  assert.ok(reconstructed);
  assert.deepEqual(reconstructed, after);
  assert.equal(canonicalJson(reconstructed), canonicalJson(after));
  // Inherited bounds objects must be cloned so mutating reconstructed never mutates before.
  reconstructed[0]!.bounds!.x = 999;
  assert.equal(before[0]!.bounds!.x, 0);

  // Strict rejection checks.
  assert.equal(applySurfaceNodesPatch(before, null, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [], extra: 1 }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[-1, 0]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[before.length, 0]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch([], { nodes: [[0, 0]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0], [0, 1]] }, t2, t2 + 20), null, 'duplicate baseIndex');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, -1]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 21]] }, t2, t2 + 20), null, 'obsOffset > window');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[4, 0, 0]] }, t2, t2 + 20), null, '3-tuple on base without bounds');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0, 21]] }, t2, t2 + 20), null, 'boundsObsOffset > window');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0, 0, [0, 0, -1, 10]]] }, t2, t2 + 20), null, 'negative width');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0, 0, [-2_000_000, 0, 10, 10]]] }, t2, t2 + 20), null, 'coord out of range');
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0, 0, [0, 0, NaN, 10]]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [[0, 0, 0, [0, 0, 1, 1], 0]] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [{ id: '' }] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [42] }, t2, t2 + 20), null);
  assert.equal(applySurfaceNodesPatch(before, { nodes: [] }, t2 + 20, t2), null, 'captureEndMs < captureStartMs');
  assert.equal(
    applySurfaceNodesPatch(before, { nodes: new Array(LIMITS.maxCollectionItems + 1).fill({ id: 'x' }) }, t2, t2 + 20),
    null,
    'exceeds maxCollectionItems',
  );
});

test('shouldStoreSurfacePatch enforces 512-byte minimum, <60% ratio boundary, and chainDepth=32 keyframe reset', () => {
  assert.equal(DEFAULT_MAX_SURFACE_DELTA_CHAIN_DEPTH, 32);
  assert.equal(MIN_SURFACE_DELTA_BYTES, 512);

  // Empty and small (< 512 bytes) node arrays always return false.
  assert.equal(shouldStoreSurfacePatch([], { nodes: [] }, 0), false);
  const tinyNodes: SurfaceNode[] = [{ id: 'n1', role: 'text', text: 'hi', observedAtMs: NOW }];
  assert.ok(Buffer.byteLength(JSON.stringify(tinyNodes), 'utf8') < MIN_SURFACE_DELTA_BYTES);
  assert.equal(shouldStoreSurfacePatch(tinyNodes, { nodes: [[0, 0]] }, 0), false);

  // Realistic node list obeys chainDepth [0..31] -> true, 32 -> false, -1 -> false.
  const nodes = makeRealisticNodes(NOW, { count: 16 });
  const smallPatch = computeSurfaceNodesPatch(nodes, makeRealisticNodes(NOW + 1000, { count: 16 }), NOW + 1000, NOW + 1020);
  assert.equal(shouldStoreSurfacePatch(nodes, smallPatch, 0), true);
  assert.equal(shouldStoreSurfacePatch(nodes, smallPatch, 31), true);
  assert.equal(shouldStoreSurfacePatch(nodes, smallPatch, 32), false);
  assert.equal(shouldStoreSurfacePatch(nodes, smallPatch, 4, 4), false);
  assert.equal(shouldStoreSurfacePatch(nodes, smallPatch, -1), false);

  // Ratio boundary: construct exact 60% vs <60% patch sizes.
  const fullNodes: SurfaceNode[] = [
    { id: 'node-padding-target', role: 'text', text: 'X'.repeat(600), observedAtMs: NOW },
  ];
  const fullBytes = Buffer.byteLength(JSON.stringify(fullNodes), 'utf8');
  assert.ok(fullBytes >= MIN_SURFACE_DELTA_BYTES);
  const exact60Threshold = Math.floor((fullBytes * 3) / 5);
  const probePatch = { nodes: [{ id: 'p', role: 'text' as const, text: '', observedAtMs: NOW }] };
  const probeOverhead = Buffer.byteLength(JSON.stringify(probePatch), 'utf8');
  const underFill = exact60Threshold - probeOverhead - 1;
  const atOrOverFill = exact60Threshold - probeOverhead + ((fullBytes * 3) % 5 === 0 ? 0 : 1);
  const patchUnder = { nodes: [{ id: 'p', role: 'text' as const, text: 'y'.repeat(underFill), observedAtMs: NOW }] };
  const patchAtOrOver = {
    nodes: [{ id: 'p', role: 'text' as const, text: 'y'.repeat(atOrOverFill), observedAtMs: NOW }],
  };
  assert.equal(shouldStoreSurfacePatch(fullNodes, patchUnder, 0), true);
  assert.equal(shouldStoreSurfacePatch(fullNodes, patchAtOrOver, 0), false);
});

test('SegmentStore stores v3 surface-node-patch-v1 frames for partial snapshots, enforces chainDepth=32 & >=60% fallback, compresses >70%, and survives restart', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });
  const expectedByEventId = new Map<string, Observation>();
  let rawV1BaselineBytes = 0;

  try {
    // seq 1: keyframe (depth 0)
    // seq 2..33: 32 v3 deltas (depth 1..32) covering slider readout updates, focus moves, and bounds scrolls
    // seq 34: chainDepth=32 -> v1 keyframe reset (depth 0)
    // seq 35: v3 delta referencing seq 34 (depth 1)
    for (let seq = 1; seq <= 35; seq++) {
      now += 200;
      const nodes = makeRealisticNodes(now, {
        count: 48,
        scrollOffsetY: seq >= 10 && seq <= 15 ? (seq - 9) * 32 : 0,
        focusedIndex: seq % 2 === 0 ? 5 : 10,
        overrideText: {
          5: `Exposure: ${(50 + seq * 0.5).toFixed(1)}`,
          10: seq === 17 ? 'NEEDLE-SURFACE-VALUE-17' : `Contrast: ${seq}`,
        },
        boundsLagMs: seq % 4 === 0 ? 2 : 0,
      });
      const obs = makeSurfaceObservation(seq, nodes, { captureStartMs: now, captureEndMs: now + 25 });
      expectedByEventId.set(obs.eventId, obs);
      rawV1BaselineBytes +=
        4 +
        GCM_NONCE_BYTES +
        Buffer.byteLength(
          canonicalJson({ version: 1, inputHash: sha256Hex(canonicalJson(obs)), receivedAtMs: now, record: obs }),
          'utf8',
        ) +
        GCM_TAG_BYTES;
      await store.append(obs);
    }

    const compressed35Bytes = store.status().bytes - (await lstat(join(temp.root, 'store.meta'))).size;
    assert.ok(
      compressed35Bytes < rawV1BaselineBytes * 0.3,
      `expected >70% savings on 35 partial surface frames: compressed=${compressed35Bytes}, rawV1=${rawV1BaselineBytes}`,
    );

    // seq 36: full screen replacement (all 48 new IDs -> >=60%) must fall back to v1 keyframe.
    now += 200;
    const replacedNodes = makeRealisticNodes(now, { count: 48, idPrefix: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee' });
    const obs36 = makeSurfaceObservation(36, replacedNodes, { captureStartMs: now, captureEndMs: now + 25 });
    expectedByEventId.set(obs36.eventId, obs36);
    await store.append(obs36);

    // seq 37: small readout update after full replacement becomes v3 referencing seq 36.
    now += 200;
    const nodes37 = makeRealisticNodes(now, {
      count: 48,
      idPrefix: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee',
      overrideText: { 5: 'Exposure: 99.9' },
    });
    const obs37 = makeSurfaceObservation(37, nodes37, { captureStartMs: now, captureEndMs: now + 25 });
    expectedByEventId.set(obs37.eventId, obs37);
    await store.append(obs37);

    // Idempotent duplicate append on v3 frame succeeds; conflicting append rejects.
    await store.append(structuredClone(obs37));
    const conflict37 = makeSurfaceObservation(
      37,
      makeRealisticNodes(now, {
        count: 48,
        idPrefix: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee',
        overrideText: { 5: 'Exposure: 100.0' },
      }),
      { captureStartMs: now, captureEndMs: now + 25 },
    );
    await assert.rejects(store.append(conflict37), expectStorageCode('duplicate-conflict'));

    const storeId = store.storeId;
    const segPath = join(temp.root, 'seg-00000001.cah');
    await store.close();

    // Inspect raw decrypted frames on disk.
    const frames = await decryptSegmentFrames(segPath, temp.key, storeId, 1);
    assert.equal(frames.length, 37);
    assert.equal(frames[0]!.version, 1);
    for (let i = 1; i <= 32; i++) {
      assert.equal(frames[i]!.version, 3, `frame ${i} should be v3 surface delta`);
      assert.equal(frames[i]!.encoding, 'surface-node-patch-v1');
      assert.equal(frames[i]!.baseEventId, `synthetic-instance:${i}`);
      assert.equal(Object.hasOwn((frames[i]!.record as Record<string, unknown>).payload as object, 'nodes'), false);
    }
    assert.equal(frames[33]!.version, 1, 'seq 34 resets to v1 keyframe at chainDepth=32');
    assert.equal(frames[34]!.version, 3, 'seq 35 chains off seq 34');
    assert.equal(frames[34]!.baseEventId, 'synthetic-instance:34');
    assert.equal(frames[35]!.version, 1, 'seq 36 full replacement falls back to v1 keyframe');
    assert.equal(frames[36]!.version, 3, 'seq 37 chains off seq 36');
    assert.equal(frames[36]!.baseEventId, 'synthetic-instance:36');

    // Reopen from disk and verify bit-exact materialization on read, search, layout, and post-restart delta continuation.
    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    assert.equal(store.status().records, 37);
    assert.equal(store.status().counts.surface, 37);

    const allRes = await store.search({ kind: 'surface', limit: 100, maxBytes: 256 * 1024 });
    // Fetch remaining pages if maxBytes truncated.
    const seen = new Map<string, Observation>();
    let page = allRes;
    while (true) {
      for (const rec of page.records) {
        seen.set(rec.eventId, rec);
      }
      if (!page.hasMore || !page.nextCursor) break;
      page = await store.search({ kind: 'surface', limit: 100, maxBytes: 256 * 1024, cursor: page.nextCursor });
    }
    assert.equal(seen.size, 37);
    for (const [eventId, expected] of expectedByEventId) {
      const actual = seen.get(eventId);
      assert.ok(actual, `missing ${eventId}`);
      assert.equal(canonicalJson(actual), canonicalJson(expected), `lossless round-trip mismatch at ${eventId}`);
    }

    // Substring search hits materialized node text in v3 frame.
    const needle = await store.search({ kind: 'surface', text: 'NEEDLE-SURFACE-VALUE-17' });
    assert.deepEqual(
      needle.records.map((r) => r.eventId),
      ['synthetic-instance:17'],
    );

    // read() by eventId and snapshotId returns exact materialized Observation.
    const readByEvent = await store.read('synthetic-instance:37');
    assert.equal(canonicalJson(readByEvent), canonicalJson(obs37));
    const readBySnap = await store.read('surface-snap-17');
    assert.equal(canonicalJson(readBySnap), canonicalJson(expectedByEventId.get('synthetic-instance:17')));

    // layout() projects cleanly from v3 materialized record.
    const layoutRes = await store.layout({ eventId: 'synthetic-instance:37' });
    assert.equal(layoutRes.found, true);
    assert.equal(layoutRes.nodes.some((n) => n.text === 'Exposure: 99.9'), true);

    // Append seq 38 after reopen: must continue v3 chain seamlessly off seq 37 in the same segment!
    now += 200;
    const nodes38 = makeRealisticNodes(now, {
      count: 48,
      idPrefix: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee',
      overrideText: { 5: 'Exposure: 99.8' },
    });
    const obs38 = makeSurfaceObservation(38, nodes38, { captureStartMs: now, captureEndMs: now + 25 });
    await store.append(obs38);
    await store.close();

    const framesAfterRestart = await decryptSegmentFrames(segPath, temp.key, storeId, 1);
    assert.equal(framesAfterRestart.length, 38);
    assert.equal(framesAfterRestart[37]!.version, 3);
    assert.equal(framesAfterRestart[37]!.baseEventId, 'synthetic-instance:37');
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore rollover forces v1 keyframe in new segment and cold-segment reload & eviction stay readable', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({
    root: temp.root,
    keyProvider: temp.provider,
    maxSegmentBytes: 24 * 1024,
    clock: () => now,
  });
  const expected = new Map<string, Observation>();

  try {
    for (let seq = 1; seq <= 25; seq++) {
      now += 100;
      const obs = makeSurfaceObservation(
        seq,
        makeRealisticNodes(now, { count: 40, overrideText: { 3: `Value-${seq}` } }),
        { captureStartMs: now, captureEndMs: now + 20 },
      );
      expected.set(obs.eventId, obs);
      await store.append(obs);
    }
    const storeId = store.storeId;
    const segCount = store.status().segments;
    assert.ok(segCount >= 2, `expected rollover into >=2 segments, got ${segCount}`);
    await store.close();

    // Every segment must start with a v1 full keyframe (delta chains never cross segment boundaries).
    for (let s = 1; s <= segCount; s++) {
      const segPath = join(temp.root, `seg-${String(s).padStart(8, '0')}.cah`);
      const frames = await decryptSegmentFrames(segPath, temp.key, storeId, s);
      if (frames.length > 0) {
        assert.equal(frames[0]!.version, 1, `segment ${s} frame 0 must be a v1 keyframe`);
      }
    }

    // Reopen with hotCacheMaxSegments=1 and tight maxBytes forcing oldest segment eviction;
    // cold segments containing v3 frames must reload cleanly from disk on cache miss.
    store = await SegmentStore.open({
      root: temp.root,
      keyProvider: temp.provider,
      maxSegmentBytes: 24 * 1024,
      maxBytes: 48 * 1024,
      hotCacheMaxSegments: 1,
      clock: () => now + 100,
    });
    assert.ok(store.status().segments >= 2 && store.status().segments < segCount);
    const earliestSurviving = await store.search({ kind: 'surface', limit: 1, order: 'asc' });
    assert.equal(earliestSurviving.records.length, 1);
    assert.equal(
      canonicalJson(earliestSurviving.records[0]),
      canonicalJson(expected.get(earliestSurviving.records[0]!.eventId)),
    );
    const latest = await store.read('synthetic-instance:25');
    assert.equal(canonicalJson(latest), canonicalJson(expected.get('synthetic-instance:25')));
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore falls back to full v1 keyframe when maxBytes eviction closes the only active segment before surface write', async () => {
  const temp = await temporary();
  let now = NOW;
  // Measure exact sizes of 1 full v1 surface frame + 1 v3 delta in a single non-rolling segment.
  let store = await SegmentStore.open({
    root: temp.root,
    keyProvider: temp.provider,
    maxSegmentBytes: 1024 * 1024,
    clock: () => now,
  });

  try {
    const obs1 = makeSurfaceObservation(
      1,
      makeRealisticNodes(now, { count: 40, overrideText: { 3: 'Frame-1' } }),
      { captureStartMs: now, captureEndMs: now + 20 },
    );
    now += 100;
    const obs2 = makeSurfaceObservation(
      2,
      makeRealisticNodes(now, { count: 40, overrideText: { 3: 'Frame-2' } }),
      { captureStartMs: now, captureEndMs: now + 20 },
    );
    await store.append(obs1);
    await store.append(obs2);
    const storeId = store.storeId;
    const metaBytes = (await lstat(join(temp.root, 'store.meta'))).size;
    const seg1Bytes = (await lstat(join(temp.root, 'seg-00000001.cah'))).size;
    const framesBefore = await decryptSegmentFrames(join(temp.root, 'seg-00000001.cah'), temp.key, storeId, 1);
    assert.equal(framesBefore.length, 2);
    assert.equal(framesBefore[0]!.version, 1);
    assert.equal(framesBefore[1]!.version, 3, 'setup must hold a live v3 baseline in segment 1');
    await store.close();

    // Set maxBytes strictly above seg1+meta (so open() keeps seg1 intact) and above header+obs3_v1+meta,
    // yet strictly below seg1+meta+obs3_v3 (so appending obs3 forces #evictOverBudget to close & unlink seg1,
    // creating seg2 and triggering the active.seq !== deltaCandidate.segmentSeq v3->v1 fallback).
    now += 100;
    const obs3 = makeSurfaceObservation(
      3,
      makeRealisticNodes(now, { count: 40, overrideText: { 3: 'Frame-3' } }),
      { captureStartMs: now, captureEndMs: now + 20 },
    );
    const obs3FullFrameBytes =
      4 +
      GCM_NONCE_BYTES +
      Buffer.byteLength(
        canonicalJson({ version: 1, inputHash: sha256Hex(canonicalJson(obs3)), receivedAtMs: now, record: obs3 }),
        'utf8',
      ) +
      GCM_TAG_BYTES;
    const tightMaxBytes = metaBytes + seg1Bytes + 256;
    assert.ok(
      metaBytes + SEGMENT_HEADER_BYTES + obs3FullFrameBytes <= tightMaxBytes,
      'tightMaxBytes must still fit a fresh segment containing full v1 obs3',
    );

    store = await SegmentStore.open({
      root: temp.root,
      keyProvider: temp.provider,
      maxSegmentBytes: 1024 * 1024,
      maxBytes: tightMaxBytes,
      clock: () => now,
    });
    assert.equal(store.status().segments, 1);
    assert.equal(store.status().records, 2);

    await store.append(obs3);
    assert.equal(store.status().segments, 1);
    assert.equal(store.status().records, 1);
    assert.equal(canonicalJson(await store.read('synthetic-instance:3')), canonicalJson(obs3));
    await store.close();

    const segFiles = (await readdir(temp.root)).filter((f) => f.endsWith('.cah')).sort();
    assert.deepEqual(segFiles, ['seg-00000002.cah'], 'segment 1 must be evicted and replaced by segment 2');
    const seg2Frames = await decryptSegmentFrames(join(temp.root, 'seg-00000002.cah'), temp.key, storeId, 2);
    assert.equal(seg2Frames.length, 1);
    assert.equal(seg2Frames[0]!.version, 1, 'eviction fallback must write obs3 as a v1 keyframe');

    // Reopen to confirm no dangling baseEventId reference exists in segment 2.
    store = await SegmentStore.open({
      root: temp.root,
      keyProvider: temp.provider,
      maxSegmentBytes: 1024 * 1024,
      maxBytes: tightMaxBytes,
      clock: () => now + 100,
    });
    assert.equal(canonicalJson(await store.read('synthetic-instance:3')), canonicalJson(obs3));
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore handles empty nodes=[] surface snapshots and transitions back to v3 cleanly', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });

  try {
    const obs1 = makeSurfaceObservation(1, makeRealisticNodes(now, { count: 20 }), {
      captureStartMs: now,
      captureEndMs: now + 20,
    });
    now += 100;
    const obsEmpty = makeSurfaceObservation(2, [], {
      captureStartMs: now,
      captureEndMs: now + 20,
      withGeometry: false,
    });
    now += 100;
    const obs3 = makeSurfaceObservation(3, makeRealisticNodes(now, { count: 20, overrideText: { 2: 'Restored' } }), {
      captureStartMs: now,
      captureEndMs: now + 20,
    });
    now += 100;
    const obs4 = makeSurfaceObservation(4, makeRealisticNodes(now, { count: 20, overrideText: { 2: 'Restored-2' } }), {
      captureStartMs: now,
      captureEndMs: now + 20,
    });

    for (const obs of [obs1, obsEmpty, obs3, obs4]) {
      await store.append(obs);
    }
    const storeId = store.storeId;
    await store.close();

    const frames = await decryptSegmentFrames(join(temp.root, 'seg-00000001.cah'), temp.key, storeId, 1);
    assert.equal(frames[0]!.version, 1);
    assert.equal(frames[1]!.version, 1, 'empty nodes=[] stays v1 keyframe');
    assert.equal(frames[2]!.version, 1, 'full restoration from empty baseline stays v1 keyframe');
    assert.equal(frames[3]!.version, 3, 'subsequent edit chains v3 off obs3');
    assert.equal(frames[3]!.baseEventId, 'synthetic-instance:3');

    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    for (const obs of [obs1, obsEmpty, obs3, obs4]) {
      assert.equal(canonicalJson(await store.read(obs.eventId)), canonicalJson(obs));
    }
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore handles partial forget inside a v3 surface delta chain across reopen cleanly', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });

  try {
    const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 32, overrideText: { 2: 'S1' } }), {
      captureStartMs: NOW,
      captureEndMs: NOW + 20,
      eventTimeMs: NOW + 20,
    });
    const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 1000, { count: 32, overrideText: { 2: 'S2' } }), {
      captureStartMs: NOW + 1000,
      captureEndMs: NOW + 1020,
      eventTimeMs: NOW + 1020,
    });
    const obs3 = makeSurfaceObservation(3, makeRealisticNodes(NOW + 2000, { count: 32, overrideText: { 2: 'S3' } }), {
      captureStartMs: NOW + 2000,
      captureEndMs: NOW + 2020,
      eventTimeMs: NOW + 2020,
    });
    now = NOW + 20;
    await store.append(obs1);
    now = NOW + 1020;
    await store.append(obs2);
    now = NOW + 2020;
    await store.append(obs3);

    // Forget seq 1 & seq 2 while seq 3 (a v3 delta chained through seq 2 -> seq 1) remains live.
    const forgetRes = await store.forget({ beforeMs: NOW + 1500 });
    assert.equal(forgetRes.remainingRecords, 1);
    assert.equal(await store.read('synthetic-instance:1'), null);
    assert.equal(await store.read('synthetic-instance:2'), null);
    assert.equal(canonicalJson(await store.read('synthetic-instance:3')), canonicalJson(obs3));

    const storeId = store.storeId;
    await store.close();

    // Reopen: seq 3 must still decode cleanly even though its base frames (1 & 2) are below forgetBeforeMs!
    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => NOW + 3000 });
    assert.equal(store.status().records, 1);
    assert.equal(await store.read('synthetic-instance:1'), null);
    assert.equal(await store.read('synthetic-instance:2'), null);
    assert.equal(canonicalJson(await store.read('synthetic-instance:3')), canonicalJson(obs3));

    // Appending seq 4 chains cleanly off live seq 3.
    const obs4 = makeSurfaceObservation(4, makeRealisticNodes(NOW + 3000, { count: 32, overrideText: { 2: 'S4' } }), {
      captureStartMs: NOW + 3000,
      captureEndMs: NOW + 3020,
      eventTimeMs: NOW + 3020,
    });
    await store.append(obs4);
    await store.close();

    const frames = await decryptSegmentFrames(join(temp.root, 'seg-00000001.cah'), temp.key, storeId, 1);
    assert.equal(frames.length, 4);
    assert.equal(frames[3]!.version, 3);
    assert.equal(frames[3]!.baseEventId, 'synthetic-instance:3');
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore isolates interleaved multi-window/multi-scope surface and text baselines and compresses Wire v1 mode=diff', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });

  try {
    const winA1 = makeSurfaceObservation(1, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'A1' } }), {
      windowId: 'win-A',
      surfaceId: 'surf-A',
      scope: 'window',
      captureStartMs: now,
      captureEndMs: now + 20,
      complete: true,
    });
    now += 100;
    const winB1 = makeSurfaceObservation(2, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'B1' } }), {
      windowId: 'win-B',
      surfaceId: 'surf-B',
      scope: 'window',
      captureStartMs: now,
      captureEndMs: now + 20,
    });
    now += 100;
    const text1 = observation(3, 'T'.repeat(300), now);
    now += 100;
    // Wire v1 mode='diff' on win-A (complete coverage, baseRevision=1, changes)
    const winA2Nodes = makeRealisticNodes(now, { count: 24, overrideText: { 2: 'A2' } });
    const winA2 = makeSurfaceObservation(4, winA2Nodes, {
      windowId: 'win-A',
      surfaceId: 'surf-A',
      scope: 'window',
      mode: 'diff',
      revision: 2,
      baseRevision: 1,
      changes: { added: [], updated: [winA2Nodes[2]!.id], removed: [] },
      complete: true,
      captureStartMs: now,
      captureEndMs: now + 20,
    });
    now += 100;
    // Same window win-A but different scope='region' -> must NOT chain off scope='window'!
    const winARegion = makeSurfaceObservation(5, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'A-region' } }), {
      windowId: 'win-A',
      surfaceId: 'surf-A',
      scope: 'region',
      captureStartMs: now,
      captureEndMs: now + 20,
    });
    now += 100;
    const text2 = observation(6, 'T'.repeat(300) + ' edited', now);
    now += 100;
    const winB2 = makeSurfaceObservation(7, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'B2' } }), {
      windowId: 'win-B',
      surfaceId: 'surf-B',
      scope: 'window',
      captureStartMs: now,
      captureEndMs: now + 20,
    });

    const all = [winA1, winB1, text1, winA2, winARegion, text2, winB2];
    for (const obs of all) {
      await store.append(obs);
    }

    const storeId = store.storeId;
    await store.close();

    const frames = await decryptSegmentFrames(join(temp.root, 'seg-00000001.cah'), temp.key, storeId, 1);
    assert.equal(frames.length, 7);
    assert.equal(frames[0]!.version, 1); // winA1
    assert.equal(frames[1]!.version, 1); // winB1
    assert.equal(frames[2]!.version, 1); // text1
    assert.equal(frames[3]!.version, 3); // winA2 (mode='diff')
    assert.equal(frames[3]!.baseEventId, 'synthetic-instance:1');
    assert.equal(frames[4]!.version, 1); // winARegion (different scope -> isolated baseline)
    assert.equal(frames[5]!.version, 2); // text2
    assert.equal(frames[5]!.baseEventId, 'synthetic-instance:3');
    assert.equal(frames[6]!.version, 3); // winB2
    assert.equal(frames[6]!.baseEventId, 'synthetic-instance:2');

    // Reopen and verify every single record matches bit-for-bit.
    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    for (const obs of all) {
      assert.equal(canonicalJson(await store.read(obs.eventId)), canonicalJson(obs));
    }
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore stays backward compatible with legacy v1-only surface segments and chains v3 on reopen', async () => {
  const temp = await temporary();
  try {
    let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => NOW });
    const storeId = store.storeId;
    await store.close();

    const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 24, overrideText: { 2: 'Legacy-1' } }), {
      captureStartMs: NOW,
      captureEndMs: NOW + 20,
    });
    const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 24, overrideText: { 2: 'Legacy-2' } }), {
      captureStartMs: NOW + 100,
      captureEndMs: NOW + 120,
    });
    const f0 = encryptRawFrame(
      { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
      temp.key,
      storeId,
      1,
      0,
    );
    const f1 = encryptRawFrame(
      { version: 1, inputHash: sha256Hex(canonicalJson(obs2)), receivedAtMs: NOW + 100, record: obs2 },
      temp.key,
      storeId,
      1,
      1,
    );
    await writeFile(join(temp.root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
      mode: 0o600,
    });

    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => NOW + 200 });
    try {
      assert.equal(canonicalJson(await store.read('synthetic-instance:1')), canonicalJson(obs1));
      assert.equal(canonicalJson(await store.read('synthetic-instance:2')), canonicalJson(obs2));

      const obs3 = makeSurfaceObservation(3, makeRealisticNodes(NOW + 200, { count: 24, overrideText: { 2: 'Delta-3' } }), {
        captureStartMs: NOW + 200,
        captureEndMs: NOW + 220,
      });
      await store.append(obs3);
      assert.equal(canonicalJson(await store.read('synthetic-instance:3')), canonicalJson(obs3));
    } finally {
      await store.close();
    }

    const frames = await decryptSegmentFrames(join(temp.root, 'seg-00000001.cah'), temp.key, storeId, 1);
    assert.equal(frames.length, 3);
    assert.equal(frames[0]!.version, 1);
    assert.equal(frames[1]!.version, 1);
    assert.equal(frames[2]!.version, 3);
    assert.equal(frames[2]!.baseEventId, 'synthetic-instance:2');
  } finally {
    await temp.cleanup();
  }
});

test('SegmentStore heals truncated v3 tail frame and continues delta chain cleanly', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });
  const obs1 = makeSurfaceObservation(1, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'T1' } }), {
    captureStartMs: now,
    captureEndMs: now + 20,
  });
  now += 100;
  const obs2 = makeSurfaceObservation(2, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'T2' } }), {
    captureStartMs: now,
    captureEndMs: now + 20,
  });
  now += 100;
  const obs3 = makeSurfaceObservation(3, makeRealisticNodes(now, { count: 24, overrideText: { 2: 'T3' } }), {
    captureStartMs: now,
    captureEndMs: now + 20,
  });

  try {
    await store.append(obs1);
    await store.append(obs2);
    await store.append(obs3);
    const storeId = store.storeId;
    await store.close();

    // Truncate the tail mid-way through frame 3 (v3 frame).
    const segPath = join(temp.root, 'seg-00000001.cah');
    const fullBytes = await readFile(segPath);
    await writeFile(segPath, fullBytes.subarray(0, fullBytes.length - 12), { mode: 0o600 });

    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    assert.equal(store.status().records, 2);
    assert.equal(store.lastRecovery?.action, 'truncated-tail');
    assert.equal(canonicalJson(await store.read('synthetic-instance:2')), canonicalJson(obs2));

    // Appending seq 3 again should write a v3 delta referencing seq 2.
    await store.append(obs3);
    await store.close();

    const frames = await decryptSegmentFrames(segPath, temp.key, storeId, 1);
    assert.equal(frames.length, 3);
    assert.equal(frames[2]!.version, 3);
    assert.equal(frames[2]!.baseEventId, 'synthetic-instance:2');
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore fails closed with invalid-store on tampered/invalid v3 frames', async () => {
  const stripNodes = (obs: Observation): Record<string, unknown> => {
    const { nodes: _omitted, ...restPayload } = obs.payload as SurfaceSnapshot;
    return { ...obs, payload: restPayload };
  };

  const cases: Array<{
    name: string;
    corrupt: (root: string, key: Buffer, storeId: string) => Promise<void>;
  }> = [
    {
      name: 'missing baseEventId in segment',
      corrupt: async (root, key, storeId) => {
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 8 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0]] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          1,
          0,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'cross-segment baseEventId reference',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 8 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 8 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0]] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          2,
          0,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0]), {
          mode: 0o600,
        });
        await writeFile(join(root, 'seg-00000002.cah'), Buffer.concat([encodeSegmentHeader(2, NOW + 100), f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'baseEventId points to text.snapshot instead of surface.snapshot',
      corrupt: async (root, key, storeId) => {
        const textObs = observation(1, 'hello', NOW);
        const surfObs = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 8 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(textObs)), receivedAtMs: NOW, record: textObs },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(surfObs)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [] },
            record: stripNodes(surfObs),
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame illegally includes payload.nodes on disk',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 8 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 8 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0]] },
            record: obs2,
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame includes forbidden materializedBase field',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 8 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 8 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            materializedBase: 'illegal',
            patch: { nodes: [[0, 0]] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame inherits bounds when snapshot geometry is omitted',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4, withGeometry: true }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
          withGeometry: true,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 4, withGeometry: false }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
          withGeometry: false,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0]] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame rejects wrong encoding tag',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 4 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'text-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0]] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame produces two focused nodes (violates Wire v1 invariant)',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4, focusedIndex: 1 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 4, focusedIndex: 1 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const secondFocused: SurfaceNode = {
          id: 'extra-focused',
          parentId: (obs1.payload as SurfaceSnapshot).nodes[0]!.id,
          role: 'text',
          text: 'conflict focus',
          observedAtMs: NOW + 105,
          focused: true,
        };
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(
          {
            version: 3,
            encoding: 'surface-node-patch-v1',
            inputHash: sha256Hex(canonicalJson(obs2)),
            receivedAtMs: NOW + 100,
            baseEventId: 'synthetic-instance:1',
            patch: { nodes: [[0, 0], [1, 1], secondFocused] },
            record: stripNodes(obs2),
          },
          key,
          storeId,
          1,
          1,
        );
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame materialized size exceeds maxFrameBytes while schema-valid',
      corrupt: async (root, key, storeId) => {
        // 95 schema-valid nodes (maxItems is 96) with \u0001 chars (1 UTF-16 unit, 6 JSON bytes each)
        // so obs1 stays <= 65536 bytes and passes validateMessage cleanly.
        const baseNodes: SurfaceNode[] = [];
        for (let i = 0; i < 95; i++) {
          baseNodes.push({
            id: `n-${String(i).padStart(4, '0')}-${'a'.repeat(40)}`,
            role: 'text',
            text: '\u0001'.repeat(65),
            observedAtMs: NOW,
            bounds: { x: 100, y: i * 10, width: 300, height: 18 },
            boundsObservedAtMs: NOW,
            axRole: 'AXStaticText',
            focused: false,
          });
        }
        const obs1 = makeSurfaceObservation(1, baseNodes, { captureStartMs: NOW, captureEndMs: NOW + 20 });
        validateMessage(obs1, { trustedJson: true });
        assert.ok(
          Buffer.byteLength(canonicalJson(obs1), 'utf8') + 1 <= LIMITS.maxFrameBytes,
          'base obs1 must fit within maxFrameBytes so frame 0 decodes cleanly',
        );

        // Frame 1 (v3) inherits all 95 base nodes and adds 1 inline node with 1900 \u0001 chars:
        // Total = 96 nodes (<= 96) and 8075 UTF-16 code units (<= 8192) -> schema-valid,
        // yet serialized JSON exceeds LIMITS.maxFrameBytes (65536) while the v3 frame itself fits easily.
        const extraInline: SurfaceNode = {
          id: 'extra-oversize-inline-node',
          role: 'text',
          text: '\u0001'.repeat(1900),
          observedAtMs: NOW + 100,
          bounds: { x: 200, y: 100, width: 300, height: 18 },
          boundsObservedAtMs: NOW + 100,
          axRole: 'AXStaticText',
          focused: false,
        };
        const materializedNodes: SurfaceNode[] = [
          ...baseNodes.map((n) => ({ ...n, observedAtMs: NOW + 100, boundsObservedAtMs: NOW + 100 })),
          extraInline,
        ];
        const obs2Full = makeSurfaceObservation(2, materializedNodes, {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        validateMessage(obs2Full, { trustedJson: true });
        assert.ok(
          Buffer.byteLength(canonicalJson(obs2Full), 'utf8') + 1 > LIMITS.maxFrameBytes,
          'materialized obs2 must exceed maxFrameBytes',
        );

        const patchEntries = [...baseNodes.map((_, idx) => [idx, 0] as const), extraInline];
        const v3Payload = {
          version: 3,
          encoding: 'surface-node-patch-v1',
          inputHash: sha256Hex(canonicalJson(obs2Full)),
          receivedAtMs: NOW + 100,
          baseEventId: 'synthetic-instance:1',
          patch: { nodes: patchEntries },
          record: stripNodes(obs2Full),
        };
        assert.ok(
          Buffer.byteLength(canonicalJson(v3Payload), 'utf8') < LIMITS.maxFrameBytes,
          'on-disk v3 frame itself must fit inside frame body limit',
        );
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const f1 = encryptRawFrame(v3Payload, key, storeId, 1, 1);
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame inline node smuggles literal __proto__ own property',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 4 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const inlineWithProto = `{"__proto__":{"polluted":true},"id":"evil-proto","observedAtMs":${NOW + 100},"role":"text","text":"x"}`;
        const rawV3Json =
          `{"baseEventId":"synthetic-instance:1","encoding":"surface-node-patch-v1",` +
          `"inputHash":${JSON.stringify(sha256Hex(canonicalJson(obs2)))},` +
          `"patch":{"nodes":[[0,0],${inlineWithProto}]},` +
          `"receivedAtMs":${NOW + 100},"record":${canonicalJson(stripNodes(obs2))},"version":3}`;
        const f1 = encryptRawPlaintext(rawV3Json, key, storeId, 1, 1);
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
    {
      name: 'v3 frame inline node contains lone UTF-16 surrogate escape',
      corrupt: async (root, key, storeId) => {
        const obs1 = makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4 }), {
          captureStartMs: NOW,
          captureEndMs: NOW + 20,
        });
        const obs2 = makeSurfaceObservation(2, makeRealisticNodes(NOW + 100, { count: 4 }), {
          captureStartMs: NOW + 100,
          captureEndMs: NOW + 120,
        });
        const f0 = encryptRawFrame(
          { version: 1, inputHash: sha256Hex(canonicalJson(obs1)), receivedAtMs: NOW, record: obs1 },
          key,
          storeId,
          1,
          0,
        );
        const inlineLoneSurrogate = `{"id":"bad-utf16","observedAtMs":${NOW + 100},"role":"text","text":"broken \\ud800 surrogate"}`;
        const rawV3Json =
          `{"baseEventId":"synthetic-instance:1","encoding":"surface-node-patch-v1",` +
          `"inputHash":${JSON.stringify(sha256Hex(canonicalJson(obs2)))},` +
          `"patch":{"nodes":[[0,0],${inlineLoneSurrogate}]},` +
          `"receivedAtMs":${NOW + 100},"record":${canonicalJson(stripNodes(obs2))},"version":3}`;
        const f1 = encryptRawPlaintext(rawV3Json, key, storeId, 1, 1);
        await writeFile(join(root, 'seg-00000001.cah'), Buffer.concat([encodeSegmentHeader(1, NOW), f0, f1]), {
          mode: 0o600,
        });
      },
    },
  ];

  for (const tc of cases) {
    const temp = await temporary();
    try {
      const store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => NOW });
      await store.append(makeSurfaceObservation(1, makeRealisticNodes(NOW, { count: 4 }), { captureStartMs: NOW, captureEndMs: NOW + 20 }));
      const storeId = store.storeId;
      await store.close();

      await tc.corrupt(temp.root, temp.key, storeId);

      await assert.rejects(
        SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => NOW + 200 }),
        expectStorageCode('invalid-store'),
        `expected invalid-store for case: ${tc.name}`,
      );
    } finally {
      await temp.cleanup();
    }
  }
});

test('SegmentStore.open decodes 200 realistic 48-node v3 surface snapshots quickly with >75% disk savings', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });
  let rawV1Bytes = 0;

  try {
    for (let seq = 1; seq <= 200; seq++) {
      now += 150;
      const nodes = makeRealisticNodes(now, {
        count: 48,
        scrollOffsetY: seq % 10 === 0 ? (seq / 10) * 24 : 0,
        overrideText: { 4: `Slider: ${(seq * 0.5).toFixed(1)}` },
      });
      const obs = makeSurfaceObservation(seq, nodes, { captureStartMs: now, captureEndMs: now + 20 });
      rawV1Bytes +=
        4 +
        GCM_NONCE_BYTES +
        Buffer.byteLength(
          canonicalJson({ version: 1, inputHash: sha256Hex(canonicalJson(obs)), receivedAtMs: now, record: obs }),
          'utf8',
        ) +
        GCM_TAG_BYTES;
      await store.append(obs);
    }
    const v3Bytes = store.status().bytes - (await lstat(join(temp.root, 'store.meta'))).size;
    assert.ok(
      v3Bytes < rawV1Bytes * 0.25,
      `expected >75% savings over 200 frames: v3=${v3Bytes} vs rawV1=${rawV1Bytes}`,
    );
    await store.close();

    const t0 = performance.now();
    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    const openMs = performance.now() - t0;
    assert.equal(store.status().records, 200);
    assert.ok(openMs < 2000, `opening 200 v3 48-node frames took ${openMs.toFixed(1)}ms, expected < 2000ms`);
  } finally {
    await store.close();
    await temp.cleanup();
  }
});

test('SegmentStore v3 compresses vision.ocr slider updates, isolates ax.tree/vision.ocr baselines, and projects honest history_layout roles', async () => {
  const temp = await temporary();
  let now = NOW;
  let store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now });

  const makeVisionNodes = (ts: number, roughness: string): SurfaceNode[] => {
    const nodes: SurfaceNode[] = [
      {
        id: 'node-1',
        role: 'container',
        axRole: 'AXWindow',
        text: 'scene.blend — Blender 5.3.1 (/Users/test/scene.blend)',
        observedAtMs: ts,
        bounds: { x: 0, y: 0, width: 1920, height: 1250 },
        boundsObservedAtMs: ts,
      },
    ];
    for (let i = 0; i < 35; i++) {
      nodes.push({
        id: `ocr-r${i * 3}-c80`,
        parentId: 'node-1',
        role: 'text',
        text: i === 12 ? `Roughness ${roughness}` : `Parameter ${i} ${(i * 0.125).toFixed(3)}`,
        observedAtMs: ts,
        bounds: { x: 1400, y: 80 + i * 28, width: 220, height: 18 },
        boundsObservedAtMs: ts,
      });
    }
    return nodes;
  };

  try {
    // 1. Layer 0 AX keyframe on same windowId/surfaceId.
    const axObs = makeSurfaceObservation(
      1,
      [
        {
          id: 'node-1',
          role: 'container',
          axRole: 'AXWindow',
          text: 'scene.blend — Blender 5.3.1 (/Users/test/scene.blend)',
          observedAtMs: now,
          bounds: { x: 0, y: 0, width: 1920, height: 1250 },
          boundsObservedAtMs: now,
        },
      ],
      { source: 'ax.tree', captureStartMs: now, captureEndMs: now + 5, complete: true },
    );
    await store.append(axObs);

    // 2. Transition to vision.ocr keyframe followed by 10 localized slider updates.
    const visionRecords: Observation[] = [];
    for (let step = 0; step < 11; step++) {
      now += 200;
      const obs = makeSurfaceObservation(
        step + 2,
        makeVisionNodes(now, (0.25 + step * 0.05).toFixed(3)),
        { source: 'vision.ocr', captureStartMs: now, captureEndMs: now + 25, complete: true },
      );
      visionRecords.push(obs);
      await store.append(obs);
    }

    const segmentFiles = (await readdir(temp.root)).filter((f) => f.startsWith('seg-')).sort();
    assert.equal(segmentFiles.length, 1);
    const frames = await decryptSegmentFrames(join(temp.root, segmentFiles[0]!), temp.key, store.storeId, 1);
    assert.equal(frames.length, 12);
    // Frame 0: ax.tree v1 keyframe; Frame 1: vision.ocr v1 keyframe (isolated from ax.tree); Frames 2..11: v3 surface-node-patch-v1 deltas.
    assert.equal(frames[0]?.version, 1);
    assert.equal(frames[1]?.version, 1);
    for (let i = 2; i < frames.length; i++) {
      assert.equal(frames[i]?.version, 3, `expected vision.ocr slider update ${i} to use v3 delta encoding`);
      assert.equal(frames[i]?.encoding, 'surface-node-patch-v1');
    }

    // Reopen and verify exact materialization + history_layout projection provenance.
    await store.close();
    store = await SegmentStore.open({ root: temp.root, keyProvider: temp.provider, clock: () => now + 100 });
    const lastExpected = visionRecords[visionRecords.length - 1]!;
    const loaded = await store.read(lastExpected.eventId);
    assert.deepEqual(loaded, lastExpected);

    const layoutPage = await store.layout({ eventId: lastExpected.eventId, maxNodes: 48 });
    assert.equal(layoutPage.found, true);
    if (layoutPage.found) {
      assert.equal(layoutPage.evidenceSource, 'vision.ocr');
      assert.equal(layoutPage.nodes[0]?.role, 'AXWindow');
      assert.equal(layoutPage.nodes[0]?.roleSource, 'ax');
      const roughnessNode = layoutPage.nodes.find((n) => n.text?.includes('Roughness 0.750'));
      assert.ok(roughnessNode, 'expected updated Roughness OCR readout in projected layout');
      assert.equal(roughnessNode.role, 'text');
      assert.equal(roughnessNode.roleSource, 'category');
    }
    const directProjection = projectHistoryLayout(
      loaded!,
      normalizeHistoryLayoutRequest({ eventId: lastExpected.eventId, maxNodes: 48 }),
    );
    assert.equal(directProjection.page.evidenceSource, 'vision.ocr');
  } finally {
    await store.close();
    await temp.cleanup();
  }
});
