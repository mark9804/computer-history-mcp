import schema from './wire.schema.json' with { type: 'json' };
import { LIMITS } from './generated.ts';
import type { CapturePolicy, ContentGate, Coverage, InputText, MenuAction, Observation, SelectionSnapshot, SurfaceSnapshot, TextRange, TextSnapshot, WireMessage } from './generated.ts';

type Schema = { $ref?: string; oneOf?: Schema[]; const?: unknown; enum?: unknown[]; type?: string; properties?: Record<string, Schema>; required?: string[]; additionalProperties?: boolean; items?: Schema; minItems?: number; maxItems?: number; minLength?: number; maxLength?: number; 'x-maxUtf16CodeUnits'?: number; minimum?: number; maximum?: number };
type CheckFn = (value: unknown, depth: number, trustedJson: boolean) => boolean;

interface CompiledProperty {
  key: string;
  required: boolean;
  depthDelta: number;
  check: CheckFn;
}

interface CompiledDiscriminator {
  property: string;
  branches: Map<string, { node: CompiledSchema; depthDelta: number; check: CheckFn }>;
}
interface CompiledSchema {
  refTarget?: CompiledSchema;
  oneOf?: CompiledSchema[];
  discriminator?: CompiledDiscriminator;
  hasConst: boolean;
  constValue: unknown;
  enumSet?: Set<unknown>;
  type?: string;
  properties?: Map<string, CompiledSchema>;
  required?: string[];
  items?: CompiledSchema;
  minItems: number;
  maxItems: number;
  minLength: number;
  maxLength: number;
  maxUtf16?: number;
  minimum: number;
  maximum: number;
  check?: CheckFn;
}
export class ProtocolError extends Error {
  readonly code: 'invalid-message' | 'unsupported-version' | 'frame-too-large';
  constructor(code: ProtocolError['code']) { super(code); this.name = 'ProtocolError'; this.code = code; }
}
function fail(): never { throw new ProtocolError('invalid-message'); }
const APP_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$/;
const AX_ROLE_PATTERN = /^AX[A-Za-z0-9]{1,62}$/;
const MENU_CONTROL_CHAR_PATTERN = /[\u0000-\u001f\u007f-\u009f]/;
const UTF8_DECODER = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const UTF8_ENCODER = new TextEncoder();

const rawDefinitions = schema.$defs as unknown as Record<string, Schema>;
const compiledDefs = new Map<string, CompiledSchema>();

function compileSchema(node: Schema): CompiledSchema {
  const compiled: CompiledSchema = {
    hasConst: 'const' in node,
    constValue: node.const,
    minItems: node.minItems ?? 0,
    maxItems: node.maxItems ?? LIMITS.maxCollectionItems,
    minLength: node.minLength ?? 0,
    maxLength: node.maxLength ?? LIMITS.maxTextCodeUnits,
    minimum: node.minimum ?? -Infinity,
    maximum: node.maximum ?? Infinity,
  };
  if (node.type !== undefined) compiled.type = node.type;
  if (node['x-maxUtf16CodeUnits'] !== undefined) compiled.maxUtf16 = node['x-maxUtf16CodeUnits'];
  if (node.enum) compiled.enumSet = new Set(node.enum);
  if (node.required) compiled.required = node.required;
  if (node.properties) {
    const props = new Map<string, CompiledSchema>();
    for (const [key, child] of Object.entries(node.properties)) {
      props.set(key, compileSchema(child));
    }
    compiled.properties = props;
  }
  if (node.items) compiled.items = compileSchema(node.items);
  if (node.$ref) {
    const refName = node.$ref.split('/').at(-1)!;
    compiled.refTarget = compileDef(refName);
  }
  if (node.oneOf) {
    compiled.oneOf = node.oneOf.map(compileSchema);
    const disc = buildDiscriminator(compiled.oneOf);
    if (disc) compiled.discriminator = disc;
  }
  return compiled;
}

function compileDef(name: string): CompiledSchema {
  const existing = compiledDefs.get(name);
  if (existing) return existing;
  const raw = rawDefinitions[name];
  if (!raw) fail();
  // Insert placeholder before recursing so self-referential $defs remain safe.
  const placeholder: CompiledSchema = {
    hasConst: false,
    constValue: undefined,
    minItems: 0,
    maxItems: LIMITS.maxCollectionItems,
    minLength: 0,
    maxLength: LIMITS.maxTextCodeUnits,
    minimum: -Infinity,
    maximum: Infinity,
  };
  compiledDefs.set(name, placeholder);
  const built = compileSchema(raw);
  Object.assign(placeholder, built);
  return placeholder;
}

function unwrapRef(node: CompiledSchema): { target: CompiledSchema; hops: number } {
  let current = node;
  let hops = 0;
  while (current.refTarget && hops <= LIMITS.maxDepth) {
    current = current.refTarget;
    hops++;
  }
  return { target: current, hops };
}

function buildDiscriminator(branches: CompiledSchema[]): CompiledDiscriminator | undefined {
  if (branches.length < 2) return undefined;
  const unwrapped = branches.map(unwrapRef);
  if (unwrapped.some((entry) => entry.target.type !== 'object' || !entry.target.properties || !entry.target.required)) {
    return undefined;
  }
  // Find a required property with a distinct string `const` in every branch.
  const firstRequired = unwrapped[0]!.target.required!;
  for (const prop of firstRequired) {
    const map = new Map<string, { node: CompiledSchema; depthDelta: number; check: CheckFn }>();
    let valid = true;
    for (const entry of unwrapped) {
      const target = entry.target;
      if (!target.required!.includes(prop)) { valid = false; break; }
      const propSchema = target.properties!.get(prop);
      if (!propSchema || !propSchema.hasConst || typeof propSchema.constValue !== 'string') { valid = false; break; }
      if (map.has(propSchema.constValue)) { valid = false; break; }
      map.set(propSchema.constValue, { node: target, depthDelta: 1 + entry.hops, check: () => false });
    }
    if (valid && map.size === unwrapped.length) {
      return { property: prop, branches: map };
    }
  }
  return undefined;
}

const compiledRoot = compileSchema(schema as unknown as Schema);

function isCodePointLengthInRange(value: string, minLength: number, maxLength: number): boolean {
  const u16 = value.length;
  if (u16 < minLength || u16 > maxLength * 2) return false;
  // For well-formed UTF-16: ceil(u16 / 2) <= codePoints <= u16.
  if (u16 <= maxLength && (minLength <= 1 || u16 >= minLength * 2)) return true;
  let surrogates = 0;
  for (let i = 0; i < u16; i++) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) surrogates++;
  }
  const codePoints = u16 - surrogates;
  return codePoints >= minLength && codePoints <= maxLength;
}

function finalizeChecker(node: CompiledSchema): CheckFn {
  if (node.check) return node.check;
  // Bind indirect trampoline first so cyclic $defs remain safe.
  let resolved: CheckFn = () => false;
  const trampoline: CheckFn = (value, depth, trustedJson) => resolved(value, depth, trustedJson);
  node.check = trampoline;

  const built = buildChecker(node);
  resolved = built;
  node.check = built;
  return built;
}

function buildChecker(node: CompiledSchema): CheckFn {
  const maxDepth = LIMITS.maxDepth;
  if (node.refTarget) {
    const { target, hops } = unwrapRef(node);
    const targetCheck = finalizeChecker(target);
    return (value, depth, trustedJson) =>
      depth + hops <= maxDepth && targetCheck(value, depth + hops, trustedJson);
  }
  if (node.discriminator) {
    const { property, branches } = node.discriminator;
    for (const branch of branches.values()) {
      branch.check = finalizeChecker(branch.node);
    }
    return (value, depth, trustedJson) => {
      if (depth > maxDepth || value === null || typeof value !== 'object' || Array.isArray(value)) return false;
      const proto = Object.getPrototypeOf(value);
      if (proto !== Object.prototype && proto !== null) return false;
      const record = value as Record<string, unknown>;
      let discValue: unknown;
      if (trustedJson) {
        if (!Object.hasOwn(record, property)) return false;
        discValue = record[property];
      } else {
        const desc = Object.getOwnPropertyDescriptor(value, property);
        if (!desc || !('value' in desc) || !desc.enumerable) return false;
        discValue = desc.value;
      }
      if (typeof discValue !== 'string') return false;
      const branch = branches.get(discValue);
      if (!branch) return false;
      return branch.check(value, depth + branch.depthDelta, trustedJson);
    };
  }
  if (node.oneOf) {
    const branchChecks = node.oneOf.map(finalizeChecker);
    return (value, depth, trustedJson) => {
      if (depth > maxDepth) return false;
      let matches = 0;
      for (let i = 0; i < branchChecks.length; i++) {
        if (branchChecks[i]!(value, depth + 1, trustedJson)) {
          matches++;
          if (matches > 1) return false;
        }
      }
      return matches === 1;
    };
  }
  if (node.hasConst) {
    const expected = node.constValue;
    return (value, depth) => depth <= maxDepth && value === expected;
  }
  if (node.enumSet) {
    const enumSet = node.enumSet;
    return (value, depth) => depth <= maxDepth && enumSet.has(value);
  }
  switch (node.type) {
    case 'object': {
      const properties = node.properties;
      const required = node.required;
      const requiredSet = new Set(required ?? []);
      const propList: CompiledProperty[] = [];
      const strictProps = new Map<string, { check: CheckFn; depthDelta: number }>();
      if (properties) {
        for (const [key, child] of properties) {
          const { target, hops } = unwrapRef(child);
          const check = finalizeChecker(target);
          const depthDelta = 1 + hops;
          propList.push({ key, required: requiredSet.has(key), depthDelta, check });
          strictProps.set(key, { check, depthDelta });
        }
      }
      return (value, depth, trustedJson) => {
        if (depth > maxDepth || value === null || typeof value !== 'object' || Array.isArray(value)) return false;
        const proto = Object.getPrototypeOf(value);
        if (proto !== Object.prototype && proto !== null) return false;
        const record = value as Record<string, unknown>;
        if (trustedJson) {
          let matched = 0;
          for (let i = 0; i < propList.length; i++) {
            const prop = propList[i]!;
            if (Object.hasOwn(record, prop.key)) {
              matched++;
              if (!prop.check(record[prop.key], depth + prop.depthDelta, true)) return false;
            } else if (prop.required) {
              return false;
            }
          }
          // Every own enumerable key must be in propList (rejects extra keys including literal "__proto__").
          return Object.keys(record).length === matched;
        }
        if (required) {
          for (let i = 0; i < required.length; i++) {
            if (!Object.hasOwn(record, required[i]!)) return false;
          }
        }
        for (const key of Reflect.ownKeys(record)) {
          if (typeof key !== 'string') return false;
          const prop = strictProps.get(key);
          if (!prop) return false;
          const descriptor = Object.getOwnPropertyDescriptor(record, key);
          if (!descriptor || !('value' in descriptor) || !descriptor.enumerable) return false;
          if (!prop.check(descriptor.value, depth + prop.depthDelta, false)) return false;
        }
        return true;
      };
    }
    case 'array': {
      const { target, hops } = unwrapRef(node.items!);
      const itemCheck = finalizeChecker(target);
      const itemDepthDelta = 1 + hops;
      const { minItems, maxItems } = node;
      return (value, depth, trustedJson) => {
        if (depth > maxDepth || !Array.isArray(value) || value.length < minItems || value.length > maxItems) return false;
        if (Object.getPrototypeOf(value) !== Array.prototype) return false;
        if (trustedJson) {
          for (let i = 0; i < value.length; i++) {
            if (!itemCheck(value[i], depth + itemDepthDelta, true)) return false;
          }
          return true;
        }
        if (Reflect.ownKeys(value).length !== value.length + 1) return false;
        for (let i = 0; i < value.length; i++) {
          const descriptor = Object.getOwnPropertyDescriptor(value, String(i));
          if (!descriptor || !('value' in descriptor)) return false;
          if (!itemCheck(descriptor.value, depth + itemDepthDelta, false)) return false;
        }
        return true;
      };
    }
    case 'string': {
      const { minLength, maxLength, maxUtf16 } = node;
      if (maxUtf16 !== undefined) {
        return (value, depth) =>
          depth <= maxDepth &&
          typeof value === 'string' &&
          value.length <= maxUtf16 &&
          value.isWellFormed() &&
          isCodePointLengthInRange(value, minLength, maxLength);
      }
      return (value, depth) =>
        depth <= maxDepth &&
        typeof value === 'string' &&
        value.isWellFormed() &&
        isCodePointLengthInRange(value, minLength, maxLength);
    }
    case 'integer': {
      const { minimum, maximum } = node;
      return (value, depth) =>
        depth <= maxDepth &&
        typeof value === 'number' &&
        Number.isSafeInteger(value) &&
        value >= minimum &&
        value <= maximum;
    }
    case 'number': {
      const { minimum, maximum } = node;
      return (value, depth) =>
        depth <= maxDepth &&
        typeof value === 'number' &&
        Number.isFinite(value) &&
        value >= minimum &&
        value <= maximum;
    }
    case 'boolean':
      return (value, depth) => depth <= maxDepth && typeof value === 'boolean';
  }
  return (_value, depth) => depth <= maxDepth;
}

const checkRoot = finalizeChecker(compiledRoot);

export interface ValidateMessageOptions {
  /**
   * Caller guarantees `value` was freshly produced by `JSON.parse` (plain data
   * properties, dense arrays, no getters/symbols/non-enumerable keys). Skips
   * per-property descriptor allocations while retaining all schema, prototype,
   * well-formed UTF-16, depth, and semantic invariants.
   */
  trustedJson?: boolean;
}
function validateCoverage(coverage: Coverage): void {
  if (coverage.status === 'complete' && (coverage.truncated || coverage.missingReasons.length > 0)) fail();
  if (coverage.status !== 'complete' && coverage.missingReasons.length === 0) fail();
}
function validateGate(gate: ContentGate | undefined, revision: number): void {
  // This declaration is not authorization: Host must independently check its policy.
  if (!gate || gate.policyRevision !== revision || !['safe', 'not-declared-sensitive'].includes(gate.secure) ||
      (gate.privateState !== 'normal' && gate.privateState !== 'user-authorized')) fail();
}
function validatePolicy(policy: CapturePolicy): void {
  if (policy.maxWaitMs < policy.debounceMs) fail();
  for (const ids of [policy.allowedApplicationIds, policy.excludedApplicationIds ?? [], policy.visualFallbackApplicationIds ?? []]) {
    if (ids.some(id => !APP_ID_PATTERN.test(id)) || new Set(ids.map(id => id.toLowerCase())).size !== ids.length) fail();
  }
  if (policy.visualOcrLanguages !== undefined && new Set(policy.visualOcrLanguages).size !== policy.visualOcrLanguages.length) fail();
  // Empty legacy lists remain representable. Exclusions win over overlapping allow entries in Host policy.
}
function validateRange(range: TextRange): void {
  if (range.length > Number.MAX_SAFE_INTEGER - range.start) fail();
}
function validateSurface(snapshot: SurfaceSnapshot): void {
  if (snapshot.captureEndMs < snapshot.captureStartMs) fail();
  if (snapshot.source === 'vision.ocr' && snapshot.scope !== 'window') fail();
  validateCoverage(snapshot.coverage);
  const nodes = new Map<string, SurfaceSnapshot['nodes'][number]>();
  let focusedCount = 0;
  let hasParentRefs = false;
  for (const node of snapshot.nodes) {
    if (nodes.has(node.id)) fail();
    nodes.set(node.id, node);
    if (node.focused === true) {
      focusedCount++;
      if (focusedCount > 1) fail();
    }
    if (node.parentId !== undefined) hasParentRefs = true;
  }
  let textUnits = 0;
  if (snapshot.geometry && (snapshot.geometry.observedAtMs < snapshot.captureStartMs || snapshot.geometry.observedAtMs > snapshot.captureEndMs)) fail();
  // 1 = visiting in current walk, 2 = verified acyclic within this snapshot.
  const ancestryState = hasParentRefs ? new Map<string, 1 | 2>() : undefined;
  const walkPath: string[] = [];
  for (const node of snapshot.nodes) {
    if ((node.bounds === undefined) !== (node.boundsObservedAtMs === undefined)) fail();
    if (node.bounds !== undefined && snapshot.geometry === undefined) fail();
    if (node.boundsObservedAtMs !== undefined && (node.boundsObservedAtMs < snapshot.captureStartMs || node.boundsObservedAtMs > snapshot.captureEndMs)) fail();
    if (node.axRole !== undefined && !AX_ROLE_PATTERN.test(node.axRole)) fail();
    textUnits += node.text?.length ?? 0;
    if (textUnits > LIMITS.maxTextCodeUnits || node.observedAtMs < snapshot.captureStartMs || node.observedAtMs > snapshot.captureEndMs) fail();
    if (ancestryState && node.parentId !== undefined && ancestryState.get(node.id) !== 2) {
      // Iterative O(N) memoized ancestry walk: no cycles, no implicit parents from older snapshots.
      walkPath.length = 0;
      let curId: string | undefined = node.id;
      while (curId !== undefined) {
        const state = ancestryState.get(curId);
        if (state === 2) break;
        if (state === 1) fail();
        const curNode = nodes.get(curId);
        if (!curNode) fail();
        ancestryState.set(curId, 1);
        walkPath.push(curId);
        curId = curNode.parentId;
      }
      for (const id of walkPath) ancestryState.set(id, 2);
    }
  }
  if (snapshot.mode === 'full') {
    if (snapshot.changes !== undefined || snapshot.baseRevision !== undefined) fail();
  } else {
    const changes = snapshot.changes;
    if (!changes || snapshot.baseRevision === undefined || snapshot.baseRevision >= snapshot.revision) fail();
    const ids = [...changes.added, ...changes.updated, ...changes.removed];
    if (new Set(ids).size !== ids.length || changes.added.some(id => !nodes.has(id)) || changes.updated.some(id => !nodes.has(id)) || changes.removed.some(id => nodes.has(id))) fail();
    if (snapshot.coverage.status !== 'complete' && changes.removed.length !== 0) fail();
  }
}
function validateSelection(snapshot: SelectionSnapshot): void {
  if (snapshot.captureEndMs < snapshot.captureStartMs || snapshot.range.length !== snapshot.text.length) fail();
  validateRange(snapshot.range);
  if (snapshot.coverage.status !== 'partial' || !snapshot.coverage.missingReasons.includes('selection-only')) fail();
}
function validateInputText(payload: InputText, message: Observation): void {
  if (payload.intervalEndMs < payload.intervalStartMs || payload.intervalEndMs - payload.intervalStartMs > 5000 || message.eventTimeMs !== payload.intervalEndMs) fail();
  if (new Set(payload.modifiers).size !== payload.modifiers.length) fail();
  const command = payload.modifiers.includes('command') || payload.modifiers.includes('control');
  if (payload.eventKind === 'text') {
    if (payload.text.length === 0 || command) fail();
  } else if (payload.text !== '' || (payload.eventKind === 'shortcut' && !command)) fail();
  if (payload.coverage.status !== 'partial' || !payload.coverage.missingReasons.includes('input-events-partial') || !payload.coverage.missingReasons.includes('effect-unverified')) fail();
}
function validateMenuAction(payload: MenuAction, message: Observation): void {
  if (message.target.kind !== 'application' || message.actor !== 'unknown' || message.relatedActionIds.length !== 0) fail();
  if (message.eventTimeMs !== payload.observedAtMs) fail();
  if (payload.path.length < 2 || payload.path.length > 8) fail();
  let totalUnits = 0;
  for (const segment of payload.path) {
    // Reject blank segments and C0/C1 control characters; total UTF-16 budget is 512.
    if (segment.length < 1 || segment.length > 128 || segment.trim().length === 0 || MENU_CONTROL_CHAR_PATTERN.test(segment)) fail();
    totalUnits += segment.length;
    if (totalUnits > 512) fail();
  }
  validateGate(payload.gate, message.stamp.policyRevision);
  const { coverage } = payload;
  if (coverage.status !== 'partial' || !coverage.missingReasons.includes('menu-bar-only') || !coverage.missingReasons.includes('effect-unverified') ||
      coverage.missingReasons.includes('menu-title-truncated') !== coverage.truncated) fail();
}
function validateText(snapshot: TextSnapshot): void {
  const { coverage, range, selection } = snapshot;
  if (snapshot.captureEndMs < snapshot.captureStartMs) fail();
  validateCoverage(coverage);
  if (range) validateRange(range);
  if (selection) validateRange(selection);
  if (snapshot.valueState === 'read') {
    if (snapshot.text === undefined || range === undefined || range.length !== snapshot.text.length) fail();
    if (snapshot.totalLength !== undefined && range.start + range.length > snapshot.totalLength) fail();
    if (snapshot.scope === 'field' && coverage.status === 'complete' && (range.start !== 0 || snapshot.totalLength !== range.length)) fail();
  } else if (snapshot.text !== undefined || range !== undefined || selection !== undefined || coverage.status === 'complete') fail();
  if (selection && snapshot.totalLength !== undefined && selection.start + selection.length > snapshot.totalLength) fail();
  // Omitted basis keeps wire-v1's legacy accessible-range semantics unchanged.
  if (snapshot.rangeBasis === 'prefix' && range && range.start !== 0) fail();
  if (snapshot.rangeBasis === 'visible') {
    const totalLength = snapshot.totalLength;
    if ((snapshot.source !== 'fixture' && snapshot.source !== 'ax.range' && snapshot.source !== 'ax.marker' && snapshot.source !== 'uia.text') || snapshot.scope !== 'accessible-range' || snapshot.valueState !== 'read' ||
        range === undefined || totalLength === undefined || coverage.status !== 'partial' || !coverage.missingReasons.includes('visible-range-only')) fail();
    // Subtraction avoids accepting an imprecise sum near MAX_SAFE_INTEGER.
    if (range.start > totalLength || range.length > totalLength - range.start || (totalLength > 0 && range.length === 0)) fail();
    const end = range.start + range.length;
    if (!Number.isSafeInteger(end)) fail();
    if (selection && (selection.start < range.start || selection.start > end || selection.length > end - selection.start)) fail();
  }
}
export function validateMessage(value: unknown, options?: ValidateMessageOptions): WireMessage {
  const trustedJson = options?.trustedJson === true;
  if (value && typeof value === 'object') {
    if (trustedJson) {
      if (Object.hasOwn(value, 'protocolVersion') && (value as Record<string, unknown>).protocolVersion !== 1) {
        throw new ProtocolError('unsupported-version');
      }
    } else {
      const version = Object.getOwnPropertyDescriptor(value, 'protocolVersion');
      if (version && !('value' in version)) fail();
      if (version && version.value !== 1) throw new ProtocolError('unsupported-version');
    }
  }
  if (!checkRoot(value, 0, trustedJson)) fail();
  const message = value as WireMessage;
  if (message.type === 'configure') validatePolicy(message.policy);
  if (message.type === 'observation') {
    const payload = message.payload;
    if (payload.kind === 'gap' && payload.providerApplicationId !== undefined
      && !APP_ID_PATTERN.test(payload.providerApplicationId)) fail();
    const contentKind = payload.kind === 'text.snapshot' || payload.kind === 'text.changed' || payload.kind === 'surface.snapshot' || payload.kind === 'selection.snapshot' || payload.kind === 'input.text';
    if (message.relation && (!contentKind || new Set(message.relation.evidenceIds).size !== message.relation.evidenceIds.length || message.relation.evidenceIds.includes(message.eventId))) fail();
    // History existence/order/target checks for relation IDs belong to trusted Host admission.
    if (payload.kind === 'surface.snapshot' || payload.kind === 'selection.snapshot' || payload.kind === 'input.text') {
      if (message.target.kind !== 'resolved' || message.actor !== 'unknown' || message.relatedActionIds.length !== 0) fail();
      validateGate(payload.gate, message.stamp.policyRevision);
      if (payload.kind === 'surface.snapshot') validateSurface(payload);
      else if (payload.kind === 'selection.snapshot') validateSelection(payload);
      else validateInputText(payload, message);
    }
    // Application-only identities never stand in for a resolved text/window target.
    if (message.target.kind === 'application' && payload.kind !== 'input.activity' && payload.kind !== 'menu.action') fail();
    if (payload.kind === 'input.activity') {
      if (message.target.kind !== 'application' || message.actor !== 'unknown' || message.relatedActionIds.length !== 0) fail();
      // Fixture sources carry exactly the same gate and coarse time/count limits.
      if (payload.gate.policyRevision !== message.stamp.policyRevision) fail();
      if (payload.intervalStartMs % 1000 !== 0 || payload.intervalEndMs !== payload.intervalStartMs + 1000 || message.eventTimeMs !== payload.intervalEndMs) fail();
      const { pointerReleases, dragSamples, scrollSamples, shortcutPresses } = payload.counts;
      const count = pointerReleases + dragSamples + scrollSamples + shortcutPresses;
      if (count < 1 || count > 256) fail();
      if (payload.coverage.status !== 'partial' || payload.coverage.missingReasons.length === 0) fail();
    }
    if (payload.kind === 'menu.action') validateMenuAction(payload, message);
    if (payload.kind === 'text.snapshot' || payload.kind === 'text.changed') {
      if (message.target.kind !== 'resolved') fail();
      const snapshot = payload.kind === 'text.changed' ? payload.after : payload;
      validateText(snapshot);
      if (snapshot.source !== 'fixture' || snapshot.gate !== undefined) validateGate(snapshot.gate, message.stamp.policyRevision);
      if (payload.kind === 'text.changed' && payload.baseSnapshotId === snapshot.snapshotId) fail();
    }
    if (message.actor === 'agent' && message.relatedActionIds.length === 0) fail();
  }
  if (message.type === 'action.receipt') {
    if (message.endedMs < message.startedMs) fail();
    if (message.effect === 'confirmed' && (message.evidenceIds.length === 0 || message.dispatch === 'not-dispatched' || message.dispatch === 'unknown')) fail();
    if (message.effect === 'refused' && message.dispatch !== 'not-dispatched') fail();
    if (message.dispatch === 'unknown' && message.effect !== 'uncertain') fail();
  }
  return message;
}
function validateDecodedShape(value: unknown, depth = 0): void {
  if (depth > LIMITS.maxDepth) fail();
  if (typeof value === 'number' && !Number.isFinite(value)) fail();
  if (typeof value === 'string' && !value.isWellFormed()) fail();
  if (Array.isArray(value)) { for (const child of value) validateDecodedShape(child, depth + 1); }
  else if (value && typeof value === 'object') {
    for (const [key, child] of Object.entries(value)) { if (!key.isWellFormed()) fail(); validateDecodedShape(child, depth + 1); }
  }
}
export function decodeFrame(bytes: Uint8Array): WireMessage {
  if (bytes.byteLength > LIMITS.maxFrameBytes) throw new ProtocolError('frame-too-large');
  let value: unknown;
  try { value = JSON.parse(UTF8_DECODER.decode(bytes)); }
  catch { throw new ProtocolError('invalid-message'); }
  validateDecodedShape(value);
  return validateMessage(value, { trustedJson: true });
}
export function encodeFrame(value: WireMessage): Uint8Array {
  validateMessage(value);
  const bytes = UTF8_ENCODER.encode(JSON.stringify(value) + '\n');
  if (bytes.byteLength > LIMITS.maxFrameBytes) throw new ProtocolError('frame-too-large');
  return bytes;
}
// Hard-budget NDJSON framing; a partial unterminated frame cannot grow unbounded.
export class FrameDecoder {
  private readonly buffer = new Uint8Array(LIMITS.maxFrameBytes);
  private length = 0;
  push(chunk: Uint8Array): WireMessage[] {
    const messages: WireMessage[] = [];
    for (const byte of chunk) {
      if (this.length + 1 > LIMITS.maxFrameBytes) { this.length = 0; throw new ProtocolError('frame-too-large'); }
      if (byte === 10) { const complete = this.buffer.slice(0, this.length); this.length = 0; messages.push(decodeFrame(complete)); }
      else this.buffer[this.length++] = byte;
    }
    return messages;
  }
  finish(): void { if (this.length) { this.length = 0; fail(); } }
}
