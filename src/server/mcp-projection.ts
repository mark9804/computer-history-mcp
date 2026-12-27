import type { ServiceStatus } from '../shared/api-types.ts';
import type {
  Observation,
  SurfaceNode,
  TextSnapshot,
} from '../shared/protocol/generated.ts';

export type McpRecordView = 'compact' | 'full';

export const MCP_DEFAULT_SEARCH_LIMIT = 20;
export const MCP_COMPACT_SEARCH_MAX_BYTES = 2 * 1024 * 1024;
export const MCP_FULL_SEARCH_MAX_BYTES = 48 * 1024;
// Reserve 8 KiB under the 64 KiB MCP envelope cap for JSON-RPC framing, safetyNote,
// cursor metadata, and outer escaping overhead so valid pages always mint a nextCursor.
export const MCP_PROJECTED_SEARCH_MAX_BYTES = 56 * 1024;

export const COMPACT_TEXT_MAX_UNITS = 360;
export const COMPACT_SURFACE_FOCUSED_MAX_UNITS = 200;
export const COMPACT_SURFACE_MATCH_NODE_MAX_UNITS = 160;
export const COMPACT_SURFACE_MAX_MATCHED_NODES = 5;
export const COMPACT_SURFACE_PREVIEW_MAX_UNITS = 360;

export function safeUnicodeSlice(input: string, maxCodeUnits: number): string {
  if (maxCodeUnits <= 0) return '';
  if (maxCodeUnits >= input.length) return input;
  let end = maxCodeUnits;
  const lastCode = input.charCodeAt(end - 1);
  // Avoid splitting a UTF-16 surrogate pair at the boundary.
  if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
    end -= 1;
  }
  return input.slice(0, end);
}

export function safeUnicodeWindow(
  input: string,
  start: number,
  maxCodeUnits: number,
): { slice: string; clippedStart: boolean; clippedEnd: boolean } {
  if (input.length === 0) {
    return { slice: '', clippedStart: false, clippedEnd: false };
  }
  const clampedStart = Math.max(0, Math.min(start, input.length));
  if (maxCodeUnits <= 0) {
    return { slice: '', clippedStart: clampedStart > 0, clippedEnd: clampedStart < input.length };
  }
  let s = clampedStart;
  if (s > 0 && s < input.length) {
    const cur = input.charCodeAt(s);
    const prev = input.charCodeAt(s - 1);
    // Advance past a split low surrogate rather than stepping backward so the window stays
    // strictly inside [clampedStart, clampedStart + maxCodeUnits] and never clips trailing matches.
    if (cur >= 0xdc00 && cur <= 0xdfff && prev >= 0xd800 && prev <= 0xdbff) {
      s += 1;
    }
  }
  let e = Math.min(input.length, clampedStart + maxCodeUnits);
  if (e > s && e < input.length) {
    const last = input.charCodeAt(e - 1);
    const next = input.charCodeAt(e);
    if (last >= 0xd800 && last <= 0xdbff && next >= 0xdc00 && next <= 0xdfff) {
      e -= 1;
    }
  }
  if (e < s) {
    e = s;
  }
  return {
    slice: input.slice(s, e),
    clippedStart: s > 0,
    clippedEnd: e < input.length,
  };
}

function findCaseInsensitiveIndex(text: string, queryText: string): number {
  if (queryText.length === 0) return -1;
  const lowerText = text.toLowerCase();
  const lowerQuery = queryText.toLowerCase();
  const lowerIdx = lowerText.indexOf(lowerQuery);
  if (lowerIdx < 0) return -1;
  if (lowerText.length === text.length) return lowerIdx;
  // Map case-folded offset back to original UTF-16 index when lowercasing changes length (e.g. U+0130).
  let loweredPos = 0;
  for (let i = 0; i < text.length; ) {
    const code = text.charCodeAt(i);
    const step =
      code >= 0xd800 &&
      code <= 0xdbff &&
      i + 1 < text.length &&
      text.charCodeAt(i + 1) >= 0xdc00 &&
      text.charCodeAt(i + 1) <= 0xdfff
        ? 2
        : 1;
    const nextPos = loweredPos + text.slice(i, i + step).toLowerCase().length;
    if (nextPos > lowerIdx) return i;
    loweredPos = nextPos;
    i += step;
  }
  return Math.max(0, text.length - 1);
}

function findMatchIndex(text: string, queryText: string): number {
  if (queryText.length === 0) return -1;
  const exact = text.indexOf(queryText);
  if (exact >= 0) return exact;
  return findCaseInsensitiveIndex(text, queryText);
}

function buildCompactTextFields(
  text: string,
  queryText: string | undefined,
  maxUnits = COMPACT_TEXT_MAX_UNITS,
): Record<string, unknown> {
  if (text.length <= maxUnits) {
    return { text };
  }
  if (queryText && queryText.length > 0) {
    const matchIdx = findMatchIndex(text, queryText);
    if (matchIdx >= 0) {
      const queryLen = Math.min(queryText.length, maxUnits);
      const leadingContext = Math.floor((maxUnits - queryLen) / 2);
      const start = Math.max(0, Math.min(matchIdx - leadingContext, text.length - maxUnits));
      const win = safeUnicodeWindow(text, start, maxUnits);
      const excerpt = `${win.clippedStart ? '…' : ''}${win.slice}${win.clippedEnd ? '…' : ''}`;
      return { matchedExcerpt: excerpt, textTruncated: true };
    }
  }
  return {
    text: safeUnicodeSlice(text, maxUnits),
    textTruncated: true,
  };
}

function buildCompactHeader(obs: Observation, includeProcessId: boolean): Record<string, unknown> {
  const header: Record<string, unknown> = {
    eventId: obs.eventId,
    eventTimeMs: obs.eventTimeMs,
  };
  if (obs.target.kind === 'resolved') {
    header.applicationId = obs.target.identity.applicationId;
    header.windowId = obs.target.identity.windowId;
    if (includeProcessId) {
      header.processId = obs.target.identity.processId;
    }
  } else if (obs.target.kind === 'application') {
    header.applicationId = obs.target.identity.applicationId;
    if (includeProcessId) {
      header.processId = obs.target.identity.processId;
    }
  } else {
    header.targetReason = obs.target.reason;
  }
  if (obs.relation && obs.relation.evidenceIds.length > 0) {
    header.relatedEvidenceIds = obs.relation.evidenceIds;
  }
  return header;
}

function buildSurfaceFocusedText(nodes: readonly SurfaceNode[]): string | undefined {
  for (const node of nodes) {
    if (node.focused !== true || typeof node.text !== 'string') continue;
    const trimmed = node.text.trim();
    if (trimmed.length === 0) continue;
    if (trimmed.length <= COMPACT_SURFACE_FOCUSED_MAX_UNITS) {
      return trimmed;
    }
    return `${safeUnicodeSlice(trimmed, COMPACT_SURFACE_FOCUSED_MAX_UNITS)}…`;
  }
  return undefined;
}

function formatMatchedSurfaceNode(
  node: SurfaceNode,
  matchIdx: number,
  queryText: string,
): Record<string, unknown> {
  const rawText = node.text ?? '';
  let nodeText: string;
  let textTruncated = false;
  if (rawText.length <= COMPACT_SURFACE_MATCH_NODE_MAX_UNITS) {
    nodeText = rawText;
  } else {
    const queryLen = Math.min(queryText.length, COMPACT_SURFACE_MATCH_NODE_MAX_UNITS);
    const leadingContext = Math.floor((COMPACT_SURFACE_MATCH_NODE_MAX_UNITS - queryLen) / 2);
    const start = Math.max(
      0,
      Math.min(matchIdx - leadingContext, rawText.length - COMPACT_SURFACE_MATCH_NODE_MAX_UNITS),
    );
    const win = safeUnicodeWindow(rawText, start, COMPACT_SURFACE_MATCH_NODE_MAX_UNITS);
    nodeText = `${win.clippedStart ? '…' : ''}${win.slice}${win.clippedEnd ? '…' : ''}`;
    textTruncated = true;
  }
  return {
    id: node.id,
    role: node.axRole ?? node.role,
    text: nodeText,
    ...(textTruncated ? { textTruncated: true } : {}),
    ...(node.focused === true ? { focused: true } : {}),
  };
}

function buildSurfaceMatchedNodes(
  nodes: readonly SurfaceNode[],
  queryText: string | undefined,
): { matchedNodes?: Array<Record<string, unknown>>; matchedNodeCount?: number } {
  if (!queryText || queryText.length === 0) return {};
  const exactMatched: Array<Record<string, unknown>> = [];
  let exactTotal = 0;
  const foldMatched: Array<Record<string, unknown>> = [];
  let foldTotal = 0;

  for (const node of nodes) {
    if (typeof node.text !== 'string' || node.text.length === 0) continue;
    const exactIdx = node.text.indexOf(queryText);
    if (exactIdx >= 0) {
      exactTotal += 1;
      if (exactMatched.length < COMPACT_SURFACE_MAX_MATCHED_NODES) {
        exactMatched.push(formatMatchedSurfaceNode(node, exactIdx, queryText));
      }
      continue;
    }
    // Only gather case-insensitive fallbacks if no exact match has filled the cap yet.
    if (exactTotal === 0) {
      const foldIdx = findCaseInsensitiveIndex(node.text, queryText);
      if (foldIdx >= 0) {
        foldTotal += 1;
        if (foldMatched.length < COMPACT_SURFACE_MAX_MATCHED_NODES) {
          foldMatched.push(formatMatchedSurfaceNode(node, foldIdx, queryText));
        }
      }
    }
  }

  // Prefer exact case-sensitive matches (matching SegmentStore semantics) so case-folded
  // nodes can never crowd out the exact hit that caused the snapshot to be returned.
  const chosen = exactTotal > 0 ? exactMatched : foldMatched;
  const totalMatched = exactTotal > 0 ? exactTotal : foldTotal;

  if (chosen.length === 0) return {};
  return {
    matchedNodes: chosen,
    ...(totalMatched > chosen.length ? { matchedNodeCount: totalMatched } : {}),
  };
}

function buildSurfaceTextPreview(
  nodes: readonly SurfaceNode[],
  maxUnits = COMPACT_SURFACE_PREVIEW_MAX_UNITS,
): { textPreview?: string; textPreviewTruncated?: boolean } {
  const seen = new Set<string>();
  const parts: string[] = [];
  let usedUnits = 0;
  let truncated = false;

  for (const node of nodes) {
    if (typeof node.text !== 'string') continue;
    const trimmed = node.text.trim();
    if (trimmed.length === 0 || seen.has(trimmed)) continue;
    seen.add(trimmed);

    const sepLen = parts.length > 0 ? 3 : 0; // ' | '
    const remaining = maxUnits - usedUnits - sepLen;
    if (remaining <= 0) {
      truncated = true;
      break;
    }
    if (trimmed.length <= remaining) {
      parts.push(trimmed);
      usedUnits += sepLen + trimmed.length;
    } else {
      const sliced = safeUnicodeSlice(trimmed, remaining);
      if (sliced.length > 0) {
        parts.push(sliced);
        usedUnits += sepLen + sliced.length;
      }
      truncated = true;
      break;
    }
  }

  if (parts.length === 0) return {};
  return {
    textPreview: parts.join(' | '),
    ...(truncated ? { textPreviewTruncated: true } : {}),
  };
}

export function projectCompactStatus(
  status: ServiceStatus,
  permissions: Record<string, unknown> | undefined,
  safetyNote: string,
  verbose: boolean,
): Record<string, unknown> {
  if (verbose) {
    return {
      safetyNote,
      state: status.state,
      reason: status.reason,
      platform: status.platform,
      ...(permissions !== undefined ? { permissions } : {}),
      activeScope: status.activeScope,
      mandatoryExcludedApplicationIds: status.mandatoryExcludedApplicationIds,
      storage: status.storage,
      ...(status.storageInitProgress != null ? { storageInitProgress: status.storageInitProgress } : {}),
      collector: status.collector,
      adapters: status.adapters,
    };
  }

  const activeScope = status.activeScope
    ? {
        applicationScope: status.activeScope.applicationScope,
        ...(status.activeScope.allowedApplicationIds.length > 0
          ? { allowedApplicationIds: status.activeScope.allowedApplicationIds }
          : {}),
        ...(status.activeScope.excludedApplicationIds.length > 0
          ? { excludedApplicationIds: status.activeScope.excludedApplicationIds }
          : {}),
        allowBrowserContent: status.activeScope.allowBrowserContent,
        fieldSecurity: status.activeScope.fieldSecurity,
        captureScope: status.activeScope.captureScope,
        inputText: status.activeScope.inputText,
        selectionCapture: status.activeScope.selectionCapture,
        inputActivity: status.activeScope.inputActivity,
        menuActions: status.activeScope.menuActions,
        textRange: status.activeScope.textRange,
        ...(status.activeScope.visualFallbackApplicationIds.length > 0
          ? {
              visualFallbackApplicationIds: status.activeScope.visualFallbackApplicationIds,
              visualOcrLanguages: status.activeScope.visualOcrLanguages,
            }
          : {}),
      }
    : null;

  const storage = status.storage
    ? {
        state: status.storage.state,
        records: status.storage.records,
        bytes: status.storage.bytes,
        retainedTimeRange: status.storage.retainedTimeRange,
        counts: status.storage.counts,
        ...(status.storage.lastRecovery ? { lastRecovery: status.storage.lastRecovery } : {}),
      }
    : null;

  const collector = status.collector
    ? {
        state: status.collector.state,
        reason: status.collector.reason,
        accepted: status.collector.accepted,
        ...(status.collector.dropped > 0 ? { dropped: status.collector.dropped } : {}),
        ...(status.collector.lastGapReason !== null ? { lastGapReason: status.collector.lastGapReason } : {}),
        ...(status.collector.lastExceptionReason !== null
          ? { lastExceptionReason: status.collector.lastExceptionReason }
          : {}),
        ...(status.collector.opaqueApplicationIds && status.collector.opaqueApplicationIds.length > 0
          ? { opaqueApplicationIds: status.collector.opaqueApplicationIds }
          : {}),
      }
    : null;

  return {
    safetyNote,
    state: status.state,
    reason: status.reason,
    platform: status.platform,
    ...(permissions !== undefined ? { permissions } : {}),
    activeScope,
    storage,
    ...(status.storageInitProgress != null ? { storageInitProgress: status.storageInitProgress } : {}),
    collector,
  };
}

export interface CompactSearchProjectionOptions {
  queryText?: string;
  preserveDeltaText?: boolean;
}

function projectCompactTextSnapshotFields(
  snap: TextSnapshot,
  options: CompactSearchProjectionOptions,
): Record<string, unknown> {
  let textFields: Record<string, unknown> = {};
  if (typeof snap.text === 'string') {
    textFields = options.preserveDeltaText
      ? { text: snap.text }
      : buildCompactTextFields(snap.text, options.queryText, COMPACT_TEXT_MAX_UNITS);
  }
  const totalLength =
    snap.totalLength !== undefined ? snap.totalLength : typeof snap.text === 'string' ? snap.text.length : undefined;

  return {
    snapshotId: snap.snapshotId,
    source: snap.source,
    valueState: snap.valueState,
    ...(snap.rangeBasis !== undefined ? { rangeBasis: snap.rangeBasis } : {}),
    ...textFields,
    ...(totalLength !== undefined ? { totalLength } : {}),
    ...(snap.coverage.truncated ? { captureTruncated: true } : {}),
  };
}

export function projectCompactSearchRecord(
  obs: Observation,
  options: CompactSearchProjectionOptions = {},
): Record<string, unknown> {
  const header = buildCompactHeader(obs, false);
  const p = obs.payload;

  let payload: Record<string, unknown>;
  switch (p.kind) {
    case 'surface.snapshot': {
      const focusedText = buildSurfaceFocusedText(p.nodes);
      const { matchedNodes, matchedNodeCount } = buildSurfaceMatchedNodes(p.nodes, options.queryText);
      const { textPreview, textPreviewTruncated } = buildSurfaceTextPreview(p.nodes);
      payload = {
        kind: 'surface.snapshot',
        snapshotId: p.snapshotId,
        source: p.source,
        scope: p.scope,
        nodeCount: p.nodes.length,
        ...(p.geometry?.windowSize ? { windowSize: p.geometry.windowSize } : {}),
        ...(p.coverage.truncated ? { captureTruncated: true } : {}),
        ...(focusedText !== undefined ? { focusedText } : {}),
        ...(matchedNodes !== undefined ? { matchedNodes } : {}),
        ...(matchedNodeCount !== undefined ? { matchedNodeCount } : {}),
        ...(textPreview !== undefined ? { textPreview } : {}),
        ...(textPreviewTruncated ? { textPreviewTruncated: true } : {}),
      };
      break;
    }

    case 'text.snapshot': {
      payload = {
        kind: 'text.snapshot',
        ...projectCompactTextSnapshotFields(p, options),
      };
      break;
    }

    case 'text.changed': {
      payload = {
        kind: 'text.changed',
        baseSnapshotId: p.baseSnapshotId,
        ...projectCompactTextSnapshotFields(p.after, options),
      };
      break;
    }

    case 'selection.snapshot': {
      payload = {
        kind: 'selection.snapshot',
        snapshotId: p.snapshotId,
        source: p.source,
        ...buildCompactTextFields(p.text, options.queryText, COMPACT_TEXT_MAX_UNITS),
        totalLength: p.text.length,
        ...(p.coverage.truncated ? { captureTruncated: true } : {}),
      };
      break;
    }

    case 'input.text': {
      payload = {
        kind: 'input.text',
        source: p.source,
        eventKind: p.eventKind,
        ...buildCompactTextFields(p.text, options.queryText, COMPACT_TEXT_MAX_UNITS),
        totalLength: p.text.length,
        ...(p.modifiers.length > 0 ? { modifiers: p.modifiers } : {}),
        eventCount: p.eventCount,
        ...(p.coverage.truncated ? { captureTruncated: true } : {}),
      };
      break;
    }

    case 'menu.action': {
      payload = {
        kind: 'menu.action',
        source: p.source,
        path: p.path,
        ...(p.coverage.truncated ? { captureTruncated: true } : {}),
      };
      break;
    }

    case 'input.activity': {
      payload = {
        kind: 'input.activity',
        source: p.source,
        intervalStartMs: p.intervalStartMs,
        intervalEndMs: p.intervalEndMs,
        counts: p.counts,
        ...(p.coverage.truncated ? { captureTruncated: true } : {}),
      };
      break;
    }

    case 'context.changed': {
      payload = {
        kind: 'context.changed',
        reason: p.reason,
      };
      break;
    }

    case 'gap': {
      payload = {
        kind: 'gap',
        reason: p.reason,
        count: p.count,
        ...(p.diagnostic ? { diagnostic: p.diagnostic } : {}),
        ...(p.providerApplicationId ? { providerApplicationId: p.providerApplicationId } : {}),
      };
      break;
    }

    default: {
      const _exhaustive: never = p;
      return _exhaustive;
    }
  }

  return { ...header, payload };
}

function denoiseTextSnapshot(snap: TextSnapshot): Record<string, unknown> {
  return {
    kind: 'text.snapshot',
    snapshotId: snap.snapshotId,
    editSessionId: snap.editSessionId,
    nodeId: snap.nodeId,
    source: snap.source,
    scope: snap.scope,
    valueState: snap.valueState,
    ...(snap.rangeBasis !== undefined ? { rangeBasis: snap.rangeBasis } : {}),
    ...(snap.text !== undefined ? { text: snap.text } : {}),
    ...(snap.range !== undefined ? { range: snap.range } : {}),
    ...(snap.selection !== undefined ? { selection: snap.selection } : {}),
    ...(snap.totalLength !== undefined ? { totalLength: snap.totalLength } : {}),
    composition: snap.composition,
    captureStartMs: snap.captureStartMs,
    captureEndMs: snap.captureEndMs,
    coverage: snap.coverage,
  };
}

function denoiseSurfaceNode(node: SurfaceNode): Record<string, unknown> {
  return {
    id: node.id,
    ...(node.parentId !== undefined ? { parentId: node.parentId } : {}),
    role: node.axRole ?? node.role,
    ...(node.axRole !== undefined ? { roleCategory: node.role } : {}),
    ...(node.text !== undefined ? { text: node.text } : {}),
    ...(node.bounds !== undefined ? { bounds: node.bounds } : {}),
    ...(node.focused !== undefined ? { focused: node.focused } : {}),
  };
}

export function projectDenoisedReadRecord(obs: Observation): Record<string, unknown> {
  const header = buildCompactHeader(obs, true);
  const p = obs.payload;

  let payload: Record<string, unknown>;
  switch (p.kind) {
    case 'text.snapshot': {
      payload = denoiseTextSnapshot(p);
      break;
    }

    case 'text.changed': {
      payload = {
        kind: 'text.changed',
        baseSnapshotId: p.baseSnapshotId,
        after: denoiseTextSnapshot(p.after),
      };
      break;
    }

    case 'surface.snapshot': {
      payload = {
        kind: 'surface.snapshot',
        snapshotId: p.snapshotId,
        surfaceId: p.surfaceId,
        revision: p.revision,
        source: p.source,
        scope: p.scope,
        mode: p.mode,
        ...(p.baseRevision !== undefined ? { baseRevision: p.baseRevision } : {}),
        ...(p.changes !== undefined ? { changes: p.changes } : {}),
        ...(p.geometry !== undefined
          ? {
              coordinateSpace: p.geometry.coordinateSpace,
              windowSize: p.geometry.windowSize,
            }
          : {}),
        nodes: p.nodes.map(denoiseSurfaceNode),
        captureStartMs: p.captureStartMs,
        captureEndMs: p.captureEndMs,
        coverage: p.coverage,
        consistency: p.consistency,
      };
      break;
    }

    case 'selection.snapshot': {
      payload = {
        kind: 'selection.snapshot',
        snapshotId: p.snapshotId,
        surfaceId: p.surfaceId,
        source: p.source,
        scope: p.scope,
        text: p.text,
        range: p.range,
        captureStartMs: p.captureStartMs,
        captureEndMs: p.captureEndMs,
        coverage: p.coverage,
      };
      break;
    }

    case 'input.text': {
      payload = {
        kind: 'input.text',
        source: p.source,
        scope: p.scope,
        eventKind: p.eventKind,
        text: p.text,
        modifiers: p.modifiers,
        intervalStartMs: p.intervalStartMs,
        intervalEndMs: p.intervalEndMs,
        eventCount: p.eventCount,
        surfaceId: p.surfaceId,
        coverage: p.coverage,
        effect: p.effect,
      };
      break;
    }

    case 'menu.action': {
      payload = {
        kind: 'menu.action',
        source: p.source,
        scope: p.scope,
        path: p.path,
        observedAtMs: p.observedAtMs,
        coverage: p.coverage,
        effect: p.effect,
      };
      break;
    }

    case 'input.activity': {
      payload = {
        kind: 'input.activity',
        source: p.source,
        scope: p.scope,
        intervalStartMs: p.intervalStartMs,
        intervalEndMs: p.intervalEndMs,
        counts: p.counts,
        coverage: p.coverage,
      };
      break;
    }

    case 'context.changed': {
      payload = {
        kind: 'context.changed',
        reason: p.reason,
      };
      break;
    }

    case 'gap': {
      payload = {
        kind: 'gap',
        reason: p.reason,
        count: p.count,
        ...(p.diagnostic ? { diagnostic: p.diagnostic } : {}),
        ...(p.providerApplicationId ? { providerApplicationId: p.providerApplicationId } : {}),
      };
      break;
    }

    default: {
      const _exhaustive: never = p;
      return _exhaustive;
    }
  }

  return { ...header, payload };
}

export function computeJsonByteLengthWithSelfBytes(payload: Record<string, unknown>): number {
  let computed = 0;
  for (let pass = 0; pass < 4; pass += 1) {
    payload.bytes = computed;
    const next = Buffer.byteLength(JSON.stringify(payload), 'utf8');
    if (next === computed) break;
    computed = next;
  }
  return computed;
}
