import { LIMITS } from '../shared/protocol/generated.ts';
import type { SurfaceBounds, SurfaceNode } from '../shared/protocol/generated.ts';

export type SurfaceBoundsTuple = readonly [number, number, number, number];

// Compact inherited node reference against beforeNodes[baseIndex]:
// - [baseIndex, obsOffset]:
//     inherits semantic fields and bounds (if any) from beforeNodes[baseIndex],
//     sets observedAtMs = captureStartMs + obsOffset, and when bounds exist
//     sets boundsObservedAtMs = captureStartMs + obsOffset.
// - [baseIndex, obsOffset, boundsObsOffset]:
//     same as above, requires beforeNodes[baseIndex].bounds to exist, and sets
//     boundsObservedAtMs = captureStartMs + boundsObsOffset.
// - [baseIndex, obsOffset, boundsObsOffset, [x, y, width, height]]:
//     inherits semantic fields from beforeNodes[baseIndex], updates bounds and
//     boundsObservedAtMs = captureStartMs + boundsObsOffset.
export type SurfaceNodeRefTuple =
  | readonly [number, number]
  | readonly [number, number, number]
  | readonly [number, number, number, SurfaceBoundsTuple];

export type SurfaceNodePatchEntry = SurfaceNodeRefTuple | SurfaceNode;

export interface SurfaceNodesPatch {
  readonly nodes: readonly SurfaceNodePatchEntry[];
}

export const DEFAULT_MAX_SURFACE_DELTA_CHAIN_DEPTH = 32;
// 512 bytes ensures <60% patch ratio saves >=205 bytes, exceeding v3 envelope overhead.
export const MIN_SURFACE_DELTA_BYTES = 512;

const MIN_COORD = -1_000_000;
const MAX_COORD = 1_000_000;
const MAX_DIM = 1_000_000;

function isSafeNonNegativeInt(value: unknown, max = Number.MAX_SAFE_INTEGER): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && value <= max;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function isValidCoord(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value) && value >= MIN_COORD && value <= MAX_COORD;
}

function isValidDim(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= MAX_DIM;
}

function sameSemanticFields(before: SurfaceNode, after: SurfaceNode): boolean {
  return (
    before.id === after.id &&
    before.parentId === after.parentId &&
    before.role === after.role &&
    before.text === after.text &&
    before.axRole === after.axRole &&
    before.focused === after.focused
  );
}

function sameBounds(before: SurfaceBounds, after: SurfaceBounds): boolean {
  return (
    before.x === after.x &&
    before.y === after.y &&
    before.width === after.width &&
    before.height === after.height
  );
}

// Computes an ordered, lossless node patch from beforeNodes to afterNodes.
// Unchanged nodes collapse to 2- or 3-element index tuples; bounds-only shifts
// collapse to 4-element tuples; added/semantically-changed nodes stay full objects.
export function computeSurfaceNodesPatch(
  beforeNodes: readonly SurfaceNode[],
  afterNodes: readonly SurfaceNode[],
  captureStartMs: number,
  captureEndMs: number,
): SurfaceNodesPatch {
  if (
    !isSafeNonNegativeInt(captureStartMs) ||
    !isSafeNonNegativeInt(captureEndMs) ||
    captureEndMs < captureStartMs
  ) {
    return { nodes: afterNodes.slice() };
  }

  const maxOffset = captureEndMs - captureStartMs;
  const baseIndexById = new Map<string, number>();
  for (let i = 0; i < beforeNodes.length; i++) {
    const id = beforeNodes[i]!.id;
    if (!baseIndexById.has(id)) {
      baseIndexById.set(id, i);
    }
  }

  const usedBaseIndices = new Uint8Array(beforeNodes.length);
  const entries: SurfaceNodePatchEntry[] = new Array(afterNodes.length);

  for (let i = 0; i < afterNodes.length; i++) {
    const after = afterNodes[i]!;
    const baseIndex = baseIndexById.get(after.id);
    if (baseIndex === undefined || usedBaseIndices[baseIndex] === 1) {
      entries[i] = after;
      continue;
    }

    const before = beforeNodes[baseIndex]!;
    const obsOffset = after.observedAtMs - captureStartMs;
    if (!sameSemanticFields(before, after) || !isSafeNonNegativeInt(obsOffset, maxOffset)) {
      entries[i] = after;
      continue;
    }

    if (after.bounds === undefined) {
      if (before.bounds === undefined && after.boundsObservedAtMs === undefined) {
        usedBaseIndices[baseIndex] = 1;
        entries[i] = [baseIndex, obsOffset];
      } else {
        // Bounds disappeared on this capture (or input carries dangling boundsObservedAtMs);
        // emit full node instead of adding another tuple form.
        entries[i] = after;
      }
      continue;
    }

    if (after.boundsObservedAtMs === undefined) {
      entries[i] = after;
      continue;
    }
    const boundsObsOffset = after.boundsObservedAtMs - captureStartMs;
    if (!isSafeNonNegativeInt(boundsObsOffset, maxOffset)) {
      entries[i] = after;
      continue;
    }

    usedBaseIndices[baseIndex] = 1;
    if (before.bounds !== undefined && sameBounds(before.bounds, after.bounds)) {
      entries[i] =
        boundsObsOffset === obsOffset
          ? [baseIndex, obsOffset]
          : [baseIndex, obsOffset, boundsObsOffset];
    } else {
      entries[i] = [
        baseIndex,
        obsOffset,
        boundsObsOffset,
        [after.bounds.x, after.bounds.y, after.bounds.width, after.bounds.height],
      ];
    }
  }

  return { nodes: entries };
}

// Reconstructs a full SurfaceNode[] from beforeNodes and a stored patch with strict
// shape, bounds, index-uniqueness, and timestamp-range checks.
// Inline SurfaceNode objects are passed through without deep-cloning; callers must
// validate the materialized SurfaceSnapshot via validateMessage() before trusting it.
export function applySurfaceNodesPatch(
  beforeNodes: readonly SurfaceNode[],
  patch: unknown,
  captureStartMs: number,
  captureEndMs: number,
): SurfaceNode[] | null {
  if (
    !Array.isArray(beforeNodes) ||
    !isSafeNonNegativeInt(captureStartMs) ||
    !isSafeNonNegativeInt(captureEndMs) ||
    captureEndMs < captureStartMs ||
    !isPlainObject(patch)
  ) {
    return null;
  }

  const patchKeys = Object.keys(patch);
  if (patchKeys.length !== 1 || patchKeys[0] !== 'nodes') {
    return null;
  }

  const rawEntries = patch.nodes;
  if (
    !Array.isArray(rawEntries) ||
    Object.getPrototypeOf(rawEntries) !== Array.prototype ||
    rawEntries.length > LIMITS.maxCollectionItems
  ) {
    return null;
  }

  const maxOffset = captureEndMs - captureStartMs;
  const usedBaseIndices = new Uint8Array(beforeNodes.length);
  const materialized: SurfaceNode[] = new Array(rawEntries.length);

  for (let i = 0; i < rawEntries.length; i++) {
    const entry: unknown = rawEntries[i];
    if (Array.isArray(entry)) {
      if (Object.getPrototypeOf(entry) !== Array.prototype || entry.length < 2 || entry.length > 4) {
        return null;
      }
      const baseIndex: unknown = entry[0];
      const obsOffset: unknown = entry[1];
      if (
        !isSafeNonNegativeInt(baseIndex, beforeNodes.length - 1) ||
        !isSafeNonNegativeInt(obsOffset, maxOffset) ||
        usedBaseIndices[baseIndex] === 1
      ) {
        return null;
      }
      usedBaseIndices[baseIndex] = 1;
      const base = beforeNodes[baseIndex]!;

      let bounds: SurfaceBounds | undefined;
      let boundsObservedAtMs: number | undefined;

      if (entry.length === 2) {
        if (base.bounds !== undefined) {
          bounds = {
            x: base.bounds.x,
            y: base.bounds.y,
            width: base.bounds.width,
            height: base.bounds.height,
          };
          boundsObservedAtMs = captureStartMs + obsOffset;
        }
      } else if (entry.length === 3) {
        const boundsObsOffset: unknown = entry[2];
        if (base.bounds === undefined || !isSafeNonNegativeInt(boundsObsOffset, maxOffset)) {
          return null;
        }
        bounds = {
          x: base.bounds.x,
          y: base.bounds.y,
          width: base.bounds.width,
          height: base.bounds.height,
        };
        boundsObservedAtMs = captureStartMs + boundsObsOffset;
      } else {
        const boundsObsOffset: unknown = entry[2];
        const rawBounds: unknown = entry[3];
        if (
          !isSafeNonNegativeInt(boundsObsOffset, maxOffset) ||
          !Array.isArray(rawBounds) ||
          Object.getPrototypeOf(rawBounds) !== Array.prototype ||
          rawBounds.length !== 4 ||
          !isValidCoord(rawBounds[0]) ||
          !isValidCoord(rawBounds[1]) ||
          !isValidDim(rawBounds[2]) ||
          !isValidDim(rawBounds[3])
        ) {
          return null;
        }
        bounds = {
          x: rawBounds[0],
          y: rawBounds[1],
          width: rawBounds[2],
          height: rawBounds[3],
        };
        boundsObservedAtMs = captureStartMs + boundsObsOffset;
      }

      const node: SurfaceNode = {
        id: base.id,
        role: base.role,
        observedAtMs: captureStartMs + obsOffset,
      };
      if (base.parentId !== undefined) node.parentId = base.parentId;
      if (base.text !== undefined) node.text = base.text;
      if (bounds !== undefined && boundsObservedAtMs !== undefined) {
        node.bounds = bounds;
        node.boundsObservedAtMs = boundsObservedAtMs;
      }
      if (base.axRole !== undefined) node.axRole = base.axRole;
      if (base.focused !== undefined) node.focused = base.focused;

      materialized[i] = node;
    } else if (isPlainObject(entry)) {
      if (typeof entry.id !== 'string' || entry.id.length === 0) {
        return null;
      }
      // Full SurfaceNode validation runs in validateObservationInput immediately after materialization.
      materialized[i] = entry as unknown as SurfaceNode;
    } else {
      return null;
    }
  }

  return materialized;
}

// Decides whether storing a surface node delta frame is worthwhile over a full v1 keyframe.
export function shouldStoreSurfacePatch(
  fullNodes: readonly SurfaceNode[],
  patch: SurfaceNodesPatch,
  chainDepth: number,
  maxChainDepth = DEFAULT_MAX_SURFACE_DELTA_CHAIN_DEPTH,
): boolean {
  if (
    !Number.isSafeInteger(chainDepth) ||
    chainDepth < 0 ||
    !Number.isSafeInteger(maxChainDepth) ||
    maxChainDepth <= 0 ||
    chainDepth >= maxChainDepth
  ) {
    return false;
  }
  const fullBytes = Buffer.byteLength(JSON.stringify(fullNodes), 'utf8');
  if (fullBytes < MIN_SURFACE_DELTA_BYTES) {
    return false;
  }
  const patchBytes = Buffer.byteLength(JSON.stringify(patch), 'utf8');
  // Strict < 60% ratio using exact integer arithmetic (patchBytes / fullBytes < 3 / 5).
  return patchBytes * 5 < fullBytes * 3;
}
