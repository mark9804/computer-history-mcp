import { randomBytes } from 'node:crypto';
import { constants } from 'node:fs';
import { lstat, open, rename, rm, unlink } from 'node:fs/promises';
import type { FileHandle } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import {
  AUDIT_CATEGORIES,
  AUDIT_LOG_LEVELS,
  AUDIT_OUTCOMES,
} from '../shared/api-types.ts';
import type {
  AuditActor,
  AuditCategory,
  AuditConfig,
  AuditDetailValue,
  AuditEvent,
  AuditLogLevel,
  AuditOutcome,
  AuditQuery,
  AuditQueryResult,
  AuditReadResult,
  AuditStoreStatus,
  McpAuditDetail,
} from '../shared/api-types.ts';
import { assertSafeFileStat, isPosixPlatform, prepareDataDirectory } from '../storage/platform-paths.ts';

const AUDIT_DIR_NAME = 'audit';
const CONFIG_FILENAME = 'config.json';
const SLOT_PREFIX = 'audit-';
const SLOT_SUFFIX = '.jsonl';

export const DEFAULT_AUDIT_MAX_FILES = 8;
export const DEFAULT_AUDIT_MAX_FILE_BYTES = 1_048_576;
export const MAX_AUDIT_REFERENCED_IDS = 100;
export const DEFAULT_AUDIT_QUERY_LIMIT = 50;
export const MAX_AUDIT_QUERY_LIMIT = 200;

const MIN_MAX_FILES = 2;
const MAX_MAX_FILES = 32;
const MIN_MAX_FILE_BYTES = 2048;
const MAX_MAX_FILE_BYTES = 16 * 1024 * 1024;
const MAX_LINE_BYTES = 16_384;
const MAX_QUEUE = 512;
const MAX_QUEUE_BYTES = 2 * 1024 * 1024;
const MAX_ARGS_BYTES = 4096;
const MAX_ARG_DEPTH = 4;
const MAX_OBJECT_KEYS = 24;
const MAX_ARRAY_ITEMS = 32;
const MAX_STRING_UNITS = 512;
const MAX_REF_ID_UNITS = 128;

const SENSITIVE_KEY_RE =
  /^(token|admin_?token|authorization|bearer|secret|client_?secret|password|api_?key|access_?token|refresh_?token)$/i;
const EMBEDDED_CLIENT_TOKEN_RE = /\bchmcp_[0-9a-f]{32,}\b/gi;
const CURSOR_RE = /^[1-9][0-9]{0,15}$/;
const EVENT_ID_RE = /^aud_[0-9]{1,16}_[1-9][0-9]{0,15}$/;
const VALID_LEVELS = new Set<string>(AUDIT_LOG_LEVELS);
const VALID_CATEGORIES = new Set<string>(AUDIT_CATEGORIES);
const VALID_OUTCOMES = new Set<string>(AUDIT_OUTCOMES);

export const AUDIT_LEVEL_RANK: Readonly<Record<AuditLogLevel, number>> = Object.freeze({
  verbose: 0,
  info: 1,
  warning: 2,
  error: 3,
});

interface AuditConfigDiskPayload {
  version: 1;
  logLevel: AuditLogLevel;
}

export class AuditValidationError extends Error {
  readonly code: string;

  constructor(code: string, message?: string) {
    super(message ?? code);
    this.name = 'AuditValidationError';
    this.code = code;
  }
}

export interface AuditStoreOptions {
  dataDir: string;
  maxFiles?: number;
  maxFileBytes?: number;
  defaultLogLevel?: AuditLogLevel;
  now?: () => number;
  platform?: NodeJS.Platform;
}

export interface AuditRecordInput {
  timeMs?: number;
  level: AuditLogLevel;
  category: AuditCategory;
  action: string;
  outcome: AuditOutcome;
  actor: AuditActor;
  mcp?: McpAuditDetail;
  detail?: Record<string, AuditDetailValue>;
}

export interface AuditRecordOptions {
  bypassLevelFilter?: boolean;
}

let tempCounter = 0;

function safeUnicodeSlice(input: string, maxCodeUnits: number): string {
  const normalized = input.isWellFormed() ? input : input.toWellFormed();
  const scrubbed = normalized.replace(EMBEDDED_CLIENT_TOKEN_RE, '[REDACTED_TOKEN]');
  if (maxCodeUnits <= 0) return '';
  if (maxCodeUnits >= scrubbed.length) return scrubbed;
  let end = maxCodeUnits;
  const lastCode = scrubbed.charCodeAt(end - 1);
  if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
    end -= 1;
  }
  return scrubbed.slice(0, end);
}

function sanitizeJsonValue(value: unknown, depth: number): unknown {
  if (value === null || typeof value === 'boolean') {
    return value;
  }
  if (typeof value === 'number') {
    return Number.isFinite(value) ? value : null;
  }
  if (typeof value === 'string') {
    return safeUnicodeSlice(value, MAX_STRING_UNITS);
  }
  if (depth >= MAX_ARG_DEPTH) {
    return '[MAX_DEPTH]';
  }
  if (Array.isArray(value)) {
    return value.slice(0, MAX_ARRAY_ITEMS).map((item) => sanitizeJsonValue(item, depth + 1));
  }
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    const keys = Object.keys(value as Record<string, unknown>).slice(0, MAX_OBJECT_KEYS);
    for (const key of keys) {
      const cleanKey = safeUnicodeSlice(key, 64);
      if (cleanKey.length === 0) continue;
      if (SENSITIVE_KEY_RE.test(cleanKey)) {
        out[cleanKey] = '[REDACTED]';
      } else {
        const rawVal = (value as Record<string, unknown>)[key];
        if (rawVal !== undefined) {
          out[cleanKey] = sanitizeJsonValue(rawVal, depth + 1);
        }
      }
    }
    return out;
  }
  return safeUnicodeSlice(String(value), MAX_STRING_UNITS);
}

export function sanitizeAuditArguments(raw: Record<string, unknown>): Record<string, unknown> {
  const sanitized = sanitizeJsonValue(raw, 0) as Record<string, unknown>;
  if (Buffer.byteLength(JSON.stringify(sanitized), 'utf8') <= MAX_ARGS_BYTES) {
    return sanitized;
  }
  const bounded: Record<string, unknown> = {};
  for (const [key, val] of Object.entries(sanitized)) {
    bounded[key] = val;
    if (Buffer.byteLength(JSON.stringify(bounded), 'utf8') > MAX_ARGS_BYTES - 32) {
      delete bounded[key];
      bounded._truncated = true;
      break;
    }
  }
  return bounded;
}

function sanitizeDetailRecord(
  raw: Record<string, AuditDetailValue> | undefined,
): Record<string, AuditDetailValue> | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return undefined;
  }
  const clean: Record<string, AuditDetailValue> = {};
  const keys = Object.keys(raw).slice(0, MAX_OBJECT_KEYS);
  for (const key of keys) {
    const cleanKey = safeUnicodeSlice(key, 64);
    if (cleanKey.length === 0) continue;
    if (SENSITIVE_KEY_RE.test(cleanKey)) {
      clean[cleanKey] = '[REDACTED]';
      continue;
    }
    const val = raw[key];
    if (val === null || typeof val === 'boolean') {
      clean[cleanKey] = val;
    } else if (typeof val === 'number' && Number.isFinite(val)) {
      clean[cleanKey] = val;
    } else if (typeof val === 'string') {
      clean[cleanKey] = safeUnicodeSlice(val, MAX_STRING_UNITS);
    } else if (Array.isArray(val)) {
      clean[cleanKey] = val
        .filter((item): item is string => typeof item === 'string')
        .slice(0, MAX_ARRAY_ITEMS)
        .map((item) => safeUnicodeSlice(item, 256));
    }
  }
  return Object.keys(clean).length > 0 ? clean : undefined;
}

function sanitizeActor(actor: AuditActor): AuditActor {
  switch (actor.kind) {
    case 'admin':
      return { kind: 'admin' };
    case 'system':
      return { kind: 'system' };
    case 'lease':
      return {
        kind: 'lease',
        leaseId: safeUnicodeSlice(actor.leaseId, 128),
        label: safeUnicodeSlice(actor.label, 128),
        scopes: [...actor.scopes],
        leaseStatus: actor.leaseStatus,
      };
    case 'unauthenticated':
      return {
        kind: 'unauthenticated',
        authPresent: Boolean(actor.authPresent),
        ...(typeof actor.tokenFingerprint === 'string' && /^[0-9a-f]{8,16}$/i.test(actor.tokenFingerprint)
          ? { tokenFingerprint: actor.tokenFingerprint.toLowerCase() }
          : {}),
      };
  }
}

function sanitizeMcpDetail(raw: McpAuditDetail | undefined): McpAuditDetail | undefined {
  if (!raw) return undefined;
  const out: McpAuditDetail = {
    rpcMethod: safeUnicodeSlice(raw.rpcMethod, 128),
    durationMs: Number.isFinite(raw.durationMs) && raw.durationMs >= 0 ? Math.round(raw.durationMs) : 0,
    responseBytes: Number.isFinite(raw.responseBytes) && raw.responseBytes >= 0 ? Math.trunc(raw.responseBytes) : 0,
  };
  if (typeof raw.toolName === 'string' && raw.toolName.length > 0) {
    out.toolName = safeUnicodeSlice(raw.toolName, 128);
  }
  if (typeof raw.resourceUri === 'string' && raw.resourceUri.length > 0) {
    out.resourceUri = safeUnicodeSlice(raw.resourceUri, 256);
  }
  if (raw.clientInfo && typeof raw.clientInfo.name === 'string' && raw.clientInfo.name.length > 0) {
    out.clientInfo = {
      name: safeUnicodeSlice(raw.clientInfo.name, 128),
      ...(typeof raw.clientInfo.version === 'string' && raw.clientInfo.version.length > 0
        ? { version: safeUnicodeSlice(raw.clientInfo.version, 64) }
        : {}),
    };
  }
  if (typeof raw.protocolVersion === 'string' && raw.protocolVersion.length > 0) {
    out.protocolVersion = safeUnicodeSlice(raw.protocolVersion, 64);
  }
  if (raw.arguments && typeof raw.arguments === 'object' && !Array.isArray(raw.arguments)) {
    const cleanArgs = sanitizeAuditArguments(raw.arguments);
    if (Object.keys(cleanArgs).length > 0) {
      out.arguments = cleanArgs;
    }
  }
  if (raw.truncated === true) {
    out.truncated = true;
  }
  if (typeof raw.errorCode === 'number' && Number.isFinite(raw.errorCode)) {
    out.errorCode = Math.trunc(raw.errorCode);
  } else if (typeof raw.errorCode === 'string' && raw.errorCode.length > 0) {
    out.errorCode = safeUnicodeSlice(raw.errorCode, 128);
  }
  if (typeof raw.errorMessage === 'string' && raw.errorMessage.length > 0) {
    out.errorMessage = safeUnicodeSlice(raw.errorMessage, MAX_STRING_UNITS);
  }
  const cleanSummary = sanitizeDetailRecord(raw.resultSummary);
  if (cleanSummary) {
    out.resultSummary = cleanSummary;
  }
  if (Array.isArray(raw.referencedIds)) {
    const deduped: string[] = [];
    const seen = new Set<string>();
    let totalUnique = 0;
    for (const id of raw.referencedIds) {
      if (typeof id !== 'string' || id.length === 0) continue;
      const cleanId = safeUnicodeSlice(id, MAX_REF_ID_UNITS);
      if (seen.has(cleanId)) continue;
      seen.add(cleanId);
      totalUnique += 1;
      if (deduped.length < MAX_AUDIT_REFERENCED_IDS) {
        deduped.push(cleanId);
      }
    }
    if (deduped.length > 0) {
      out.referencedIds = deduped;
      const explicitTotal =
        typeof raw.referencedIdsTotal === 'number' && Number.isSafeInteger(raw.referencedIdsTotal)
          ? raw.referencedIdsTotal
          : totalUnique;
      out.referencedIdsTotal = Math.max(deduped.length, explicitTotal);
    }
  }
  return out;
}

function isValidAuditEvent(raw: unknown): raw is AuditEvent {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return false;
  const rec = raw as Record<string, unknown>;
  if (typeof rec.id !== 'string' || !EVENT_ID_RE.test(rec.id)) return false;
  if (typeof rec.seq !== 'number' || !Number.isSafeInteger(rec.seq) || rec.seq < 1) return false;
  if (typeof rec.timeMs !== 'number' || !Number.isFinite(rec.timeMs)) return false;
  if (typeof rec.level !== 'string' || !VALID_LEVELS.has(rec.level)) return false;
  if (typeof rec.category !== 'string' || !VALID_CATEGORIES.has(rec.category)) return false;
  if (typeof rec.action !== 'string' || rec.action.length === 0 || rec.action.length > 128) return false;
  if (typeof rec.outcome !== 'string' || !VALID_OUTCOMES.has(rec.outcome)) return false;
  if (rec.actor === null || typeof rec.actor !== 'object' || Array.isArray(rec.actor)) return false;
  const actor = rec.actor as Record<string, unknown>;
  const actorKind = actor.kind;
  if (actorKind === 'lease') {
    if (
      typeof actor.leaseId !== 'string' ||
      typeof actor.label !== 'string' ||
      !Array.isArray(actor.scopes) ||
      (actor.leaseStatus !== 'active' && actor.leaseStatus !== 'expired' && actor.leaseStatus !== 'revoked')
    ) {
      return false;
    }
  } else if (actorKind === 'unauthenticated') {
    if (typeof actor.authPresent !== 'boolean') return false;
    if (actor.tokenFingerprint !== undefined && typeof actor.tokenFingerprint !== 'string') return false;
  } else if (actorKind !== 'admin' && actorKind !== 'system') {
    return false;
  }
  if (rec.mcp !== undefined) {
    if (rec.mcp === null || typeof rec.mcp !== 'object' || Array.isArray(rec.mcp)) return false;
    const mcp = rec.mcp as Record<string, unknown>;
    if (typeof mcp.rpcMethod !== 'string' || mcp.rpcMethod.length === 0) return false;
    if (typeof mcp.durationMs !== 'number' || !Number.isFinite(mcp.durationMs)) return false;
    if (typeof mcp.responseBytes !== 'number' || !Number.isFinite(mcp.responseBytes)) return false;
    if (mcp.toolName !== undefined && typeof mcp.toolName !== 'string') return false;
    if (mcp.resourceUri !== undefined && typeof mcp.resourceUri !== 'string') return false;
    if (mcp.errorMessage !== undefined && typeof mcp.errorMessage !== 'string') return false;
    if (mcp.referencedIds !== undefined) {
      if (!Array.isArray(mcp.referencedIds) || mcp.referencedIds.some((id) => typeof id !== 'string')) {
        return false;
      }
    }
    if (mcp.clientInfo !== undefined) {
      if (
        mcp.clientInfo === null ||
        typeof mcp.clientInfo !== 'object' ||
        Array.isArray(mcp.clientInfo) ||
        typeof (mcp.clientInfo as Record<string, unknown>).name !== 'string'
      ) {
        return false;
      }
    }
  }
  return true;
}

function normalizeLogLevel(raw: unknown): AuditLogLevel {
  if (typeof raw !== 'string' || !VALID_LEVELS.has(raw)) {
    throw new AuditValidationError(
      'invalid-audit-log-level',
      `Invalid audit log level: expected one of ${AUDIT_LOG_LEVELS.join(', ')}.`,
    );
  }
  return raw as AuditLogLevel;
}

function matchesSearchText(event: AuditEvent, needleLower: string): boolean {
  if (event.action.toLowerCase().includes(needleLower)) return true;
  if (event.id.toLowerCase().includes(needleLower)) return true;
  if (event.actor.kind === 'lease') {
    if (
      event.actor.label.toLowerCase().includes(needleLower) ||
      event.actor.leaseId.toLowerCase().includes(needleLower)
    ) {
      return true;
    }
  } else if (event.actor.kind === 'unauthenticated' && event.actor.tokenFingerprint) {
    if (event.actor.tokenFingerprint.toLowerCase().includes(needleLower)) return true;
  }
  if (event.mcp) {
    if (event.mcp.rpcMethod.toLowerCase().includes(needleLower)) return true;
    if (event.mcp.toolName && event.mcp.toolName.toLowerCase().includes(needleLower)) return true;
    if (event.mcp.resourceUri && event.mcp.resourceUri.toLowerCase().includes(needleLower)) return true;
    if (event.mcp.errorMessage && event.mcp.errorMessage.toLowerCase().includes(needleLower)) return true;
    if (event.mcp.clientInfo?.name.toLowerCase().includes(needleLower)) return true;
    if (event.mcp.referencedIds?.some((id) => id.toLowerCase().includes(needleLower))) return true;
    if (event.mcp.arguments && JSON.stringify(event.mcp.arguments).toLowerCase().includes(needleLower)) return true;
    if (event.mcp.resultSummary && JSON.stringify(event.mcp.resultSummary).toLowerCase().includes(needleLower)) {
      return true;
    }
  }
  if (event.detail && JSON.stringify(event.detail).toLowerCase().includes(needleLower)) {
    return true;
  }
  return false;
}

interface ParsedSlot {
  slot: number;
  events: AuditEvent[];
  minSeq: number;
  maxSeq: number;
  bytes: number;
}

// Bounded rotating JSONL audit store with zero idle event retention in RAM.
export class AuditStore {
  readonly dataDir: string;
  readonly auditDir: string;
  readonly maxFiles: number;
  readonly maxFileBytes: number;

  private readonly configPath: string;
  private readonly now: () => number;
  private readonly platform: NodeJS.Platform;

  private logLevel: AuditLogLevel;
  private initialized = false;
  private closed = false;
  private handleTerminated = false;
  private closePromise: Promise<void> | null = null;
  private activeSlot = 0;
  private currentBytes = 0;
  private nextSeq = 1;
  private handle: FileHandle | undefined;
  private pendingCount = 0;
  private pendingBytes = 0;
  private workChain: Promise<void> = Promise.resolve();

  constructor(options: AuditStoreOptions) {
    const maxFiles = options.maxFiles ?? DEFAULT_AUDIT_MAX_FILES;
    const maxFileBytes = options.maxFileBytes ?? DEFAULT_AUDIT_MAX_FILE_BYTES;
    const defaultLogLevel = options.defaultLogLevel ?? 'verbose';
    if (
      !Number.isSafeInteger(maxFiles) ||
      maxFiles < MIN_MAX_FILES ||
      maxFiles > MAX_MAX_FILES ||
      !Number.isSafeInteger(maxFileBytes) ||
      maxFileBytes < MIN_MAX_FILE_BYTES ||
      maxFileBytes > MAX_MAX_FILE_BYTES
    ) {
      throw new AuditValidationError('invalid-audit-store-options', 'Invalid AuditStore ring dimensions.');
    }
    this.logLevel = normalizeLogLevel(defaultLogLevel);
    this.dataDir = resolve(options.dataDir);
    this.auditDir = join(this.dataDir, AUDIT_DIR_NAME);
    this.configPath = join(this.auditDir, CONFIG_FILENAME);
    this.maxFiles = maxFiles;
    this.maxFileBytes = maxFileBytes;
    this.now = options.now ?? (() => Date.now());
    this.platform = options.platform ?? process.platform;
  }

  static async open(options: AuditStoreOptions): Promise<AuditStore> {
    const store = new AuditStore(options);
    await store.init();
    return store;
  }

  async init(): Promise<void> {
    if (this.initialized) return;
    await prepareDataDirectory(this.auditDir, { platform: this.platform });
    await this.loadOrCreateConfig();

    let bestSlot = 0;
    let maxSeq = 0;
    let foundAny = false;
    for (let slot = 0; slot < this.maxFiles; slot += 1) {
      const parsed = await this.inspectAndHealSlot(slot);
      if (!parsed) continue;
      if (parsed.maxSeq > maxSeq || (!foundAny && parsed.bytes >= 0)) {
        if (parsed.maxSeq > maxSeq) {
          maxSeq = parsed.maxSeq;
          bestSlot = slot;
        }
        foundAny = true;
      }
    }

    this.activeSlot = bestSlot;
    this.nextSeq = maxSeq + 1;
    await this.openActiveSlotForAppend();
    this.initialized = true;
  }

  getConfig(): AuditConfig {
    this.assertInitialized();
    return { logLevel: this.logLevel };
  }

  async setLogLevel(rawLevel: unknown): Promise<AuditConfig> {
    this.assertOpen();
    const nextLevel = normalizeLogLevel(rawLevel);
    await this.enqueueWork(async () => {
      if (this.closed) {
        throw new Error('audit-store-closed');
      }
      await this.writeConfigAtomic(nextLevel);
      this.logLevel = nextLevel;
    });
    return { logLevel: this.logLevel };
  }

  record(input: AuditRecordInput, options?: AuditRecordOptions): AuditEvent | null {
    if (!this.initialized || this.closed) {
      return null;
    }
    if (
      !VALID_LEVELS.has(input.level) ||
      !VALID_CATEGORIES.has(input.category) ||
      !VALID_OUTCOMES.has(input.outcome) ||
      typeof input.action !== 'string' ||
      input.action.trim().length === 0
    ) {
      return null;
    }
    if (
      options?.bypassLevelFilter !== true &&
      AUDIT_LEVEL_RANK[input.level] < AUDIT_LEVEL_RANK[this.logLevel]
    ) {
      return null;
    }

    const seq = this.nextSeq;
    this.nextSeq += 1;
    const rawTime = input.timeMs !== undefined && Number.isFinite(input.timeMs) ? input.timeMs : this.now();
    const timeMs = Math.max(0, Math.trunc(rawTime));
    const cleanMcp = sanitizeMcpDetail(input.mcp);
    const cleanDetail = sanitizeDetailRecord(input.detail);

    const event: AuditEvent = {
      id: `aud_${timeMs}_${seq}`,
      seq,
      timeMs,
      level: input.level,
      category: input.category,
      action: safeUnicodeSlice(input.action.trim(), 128),
      outcome: input.outcome,
      actor: sanitizeActor(input.actor),
      ...(cleanMcp ? { mcp: cleanMcp } : {}),
      ...(cleanDetail ? { detail: cleanDetail } : {}),
    };

    const maxAllowedLineBytes = Math.min(MAX_LINE_BYTES, this.maxFileBytes);
    let persistedEvent: AuditEvent = event;
    let lineBuf = Buffer.from(`${JSON.stringify(persistedEvent)}\n`, 'utf8');

    if (lineBuf.byteLength > maxAllowedLineBytes) {
      // Tier 1 compaction: drop detail/arguments and cap referencedIds while preserving summary metadata.
      const compactTier1: AuditEvent = {
        id: event.id,
        seq: event.seq,
        timeMs: event.timeMs,
        level: event.level,
        category: event.category,
        action: event.action,
        outcome: event.outcome,
        actor: event.actor,
        ...(event.mcp
          ? {
              mcp: {
                rpcMethod: event.mcp.rpcMethod,
                ...(event.mcp.toolName ? { toolName: event.mcp.toolName } : {}),
                ...(event.mcp.resourceUri ? { resourceUri: event.mcp.resourceUri } : {}),
                durationMs: event.mcp.durationMs,
                responseBytes: event.mcp.responseBytes,
                ...(event.mcp.truncated ? { truncated: true } : {}),
                ...(event.mcp.errorCode !== undefined ? { errorCode: event.mcp.errorCode } : {}),
                ...(event.mcp.errorMessage ? { errorMessage: safeUnicodeSlice(event.mcp.errorMessage, 256) } : {}),
                ...(event.mcp.resultSummary ? { resultSummary: event.mcp.resultSummary } : {}),
                ...(event.mcp.referencedIds
                  ? {
                      referencedIds: event.mcp.referencedIds.slice(0, 20),
                      referencedIdsTotal: event.mcp.referencedIdsTotal ?? event.mcp.referencedIds.length,
                    }
                  : {}),
              },
            }
          : {}),
      };
      persistedEvent = compactTier1;
      lineBuf = Buffer.from(`${JSON.stringify(persistedEvent)}\n`, 'utf8');
    }

    if (lineBuf.byteLength > maxAllowedLineBytes) {
      // Tier 2 compaction: preserve core who/when/action/outcome/toolName skeleton even under tight maxFileBytes.
      const compactTier2: AuditEvent = {
        id: event.id,
        seq: event.seq,
        timeMs: event.timeMs,
        level: event.level,
        category: event.category,
        action: event.action,
        outcome: event.outcome,
        actor: event.actor,
        ...(event.mcp
          ? {
              mcp: {
                rpcMethod: event.mcp.rpcMethod,
                ...(event.mcp.toolName ? { toolName: event.mcp.toolName } : {}),
                durationMs: event.mcp.durationMs,
                responseBytes: event.mcp.responseBytes,
                ...(event.mcp.truncated ? { truncated: true } : {}),
                ...(event.mcp.errorCode !== undefined ? { errorCode: event.mcp.errorCode } : {}),
                ...(event.mcp.errorMessage ? { errorMessage: safeUnicodeSlice(event.mcp.errorMessage, 128) } : {}),
              },
            }
          : {}),
      };
      persistedEvent = compactTier2;
      lineBuf = Buffer.from(`${JSON.stringify(persistedEvent)}\n`, 'utf8');
      if (lineBuf.byteLength > maxAllowedLineBytes) {
        return null;
      }
    }

    if (this.pendingCount >= MAX_QUEUE || this.pendingBytes + lineBuf.byteLength > MAX_QUEUE_BYTES) {
      return null;
    }

    this.pendingCount += 1;
    this.pendingBytes += lineBuf.byteLength;
    void this.enqueueWork(async () => {
      try {
        if (this.handleTerminated) return;
        await this.writeLineBuffer(lineBuf);
      } finally {
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        this.pendingBytes = Math.max(0, this.pendingBytes - lineBuf.byteLength);
      }
    }).catch(() => {});

    return persistedEvent;
  }

  async status(): Promise<AuditStoreStatus> {
    this.assertOpen();
    return this.enqueueWork(async () => {
      if (this.closed) {
        throw new Error('audit-store-closed');
      }
      let bytes = 0;
      let slots = 0;
      for (let slot = 0; slot < this.maxFiles; slot += 1) {
        const slotPath = this.slotPath(slot);
        try {
          const st = await lstat(slotPath);
          assertSafeFileStat(st, this.platform);
          bytes += st.size;
          if (st.size > 0) slots += 1;
        } catch (err) {
          if ((err as NodeJS.ErrnoException).code === 'ENOENT') continue;
          throw err;
        }
      }
      return {
        logLevel: this.logLevel,
        bytes,
        slots,
        maxBytes: this.maxFiles * this.maxFileBytes,
      };
    });
  }

  async query(rawQuery: AuditQuery = {}): Promise<AuditQueryResult> {
    this.assertOpen();
    const limit = rawQuery.limit ?? DEFAULT_AUDIT_QUERY_LIMIT;
    if (!Number.isSafeInteger(limit) || limit < 1 || limit > MAX_AUDIT_QUERY_LIMIT) {
      throw new AuditValidationError('invalid-audit-limit', `limit must be between 1 and ${MAX_AUDIT_QUERY_LIMIT}.`);
    }
    const order = rawQuery.order ?? 'desc';
    if (order !== 'asc' && order !== 'desc') {
      throw new AuditValidationError('invalid-audit-order', "order must be 'asc' or 'desc'.");
    }
    let cursorSeq: number | undefined;
    if (rawQuery.cursor !== undefined && rawQuery.cursor !== '') {
      if (typeof rawQuery.cursor !== 'string' || !CURSOR_RE.test(rawQuery.cursor)) {
        throw new AuditValidationError('invalid-audit-cursor', 'Invalid audit pagination cursor.');
      }
      cursorSeq = Number(rawQuery.cursor);
    }
    if (rawQuery.category !== undefined && rawQuery.category !== 'all' && !VALID_CATEGORIES.has(rawQuery.category)) {
      throw new AuditValidationError('invalid-audit-category', 'Invalid audit category filter.');
    }
    if (rawQuery.minLevel !== undefined && !VALID_LEVELS.has(rawQuery.minLevel)) {
      throw new AuditValidationError('invalid-audit-log-level', 'Invalid audit minLevel filter.');
    }
    if (rawQuery.outcome !== undefined && rawQuery.outcome !== 'all' && !VALID_OUTCOMES.has(rawQuery.outcome)) {
      throw new AuditValidationError('invalid-audit-outcome', 'Invalid audit outcome filter.');
    }
    if (rawQuery.fromTimeMs !== undefined && !Number.isFinite(rawQuery.fromTimeMs)) {
      throw new AuditValidationError('invalid-from-time', 'fromTimeMs must be a finite number.');
    }
    if (rawQuery.toTimeMs !== undefined && !Number.isFinite(rawQuery.toTimeMs)) {
      throw new AuditValidationError('invalid-to-time', 'toTimeMs must be a finite number.');
    }
    if (
      rawQuery.fromTimeMs !== undefined &&
      rawQuery.toTimeMs !== undefined &&
      rawQuery.fromTimeMs > rawQuery.toTimeMs
    ) {
      throw new AuditValidationError('invalid-time-range', 'fromTimeMs must be <= toTimeMs.');
    }

    return this.enqueueWork(async () => {
      if (this.closed) {
        throw new Error('audit-store-closed');
      }
      const parsedSlots = await this.readAllSlots();
      const totalBytes = parsedSlots.reduce((acc, s) => acc + s.bytes, 0);
      const nonEmptySlots = parsedSlots.filter((s) => s.events.length > 0);
      nonEmptySlots.sort((a, b) => (order === 'desc' ? b.maxSeq - a.maxSeq : a.minSeq - b.minSeq));

      const minRank = rawQuery.minLevel ? AUDIT_LEVEL_RANK[rawQuery.minLevel] : 0;
      const excludeSet =
        Array.isArray(rawQuery.excludeRpcMethods) && rawQuery.excludeRpcMethods.length > 0
          ? new Set(rawQuery.excludeRpcMethods)
          : null;
      const needleLower =
        typeof rawQuery.text === 'string' && rawQuery.text.trim().length > 0
          ? rawQuery.text.trim().toLowerCase()
          : null;

      const matched: AuditEvent[] = [];
      for (const slot of nonEmptySlots) {
        const len = slot.events.length;
        for (let i = 0; i < len; i += 1) {
          const event = order === 'desc' ? slot.events[len - 1 - i]! : slot.events[i]!;
          if (cursorSeq !== undefined) {
            if (order === 'desc' && event.seq >= cursorSeq) continue;
            if (order === 'asc' && event.seq <= cursorSeq) continue;
          }
          if (rawQuery.category && rawQuery.category !== 'all' && event.category !== rawQuery.category) continue;
          if (AUDIT_LEVEL_RANK[event.level] < minRank) continue;
          if (rawQuery.outcome && rawQuery.outcome !== 'all' && event.outcome !== rawQuery.outcome) continue;
          if (rawQuery.leaseId !== undefined && rawQuery.leaseId !== '') {
            if (event.actor.kind !== 'lease' || event.actor.leaseId !== rawQuery.leaseId) continue;
          }
          if (rawQuery.toolName !== undefined && rawQuery.toolName !== '') {
            if (event.mcp?.toolName !== rawQuery.toolName) continue;
          }
          if (rawQuery.rpcMethod !== undefined && rawQuery.rpcMethod !== '') {
            if (event.mcp?.rpcMethod !== rawQuery.rpcMethod) continue;
          }
          if (excludeSet && event.mcp && excludeSet.has(event.mcp.rpcMethod)) continue;
          if (rawQuery.fromTimeMs !== undefined && event.timeMs < rawQuery.fromTimeMs) continue;
          if (rawQuery.toTimeMs !== undefined && event.timeMs > rawQuery.toTimeMs) continue;
          if (needleLower !== null && !matchesSearchText(event, needleLower)) continue;

          matched.push(event);
          if (matched.length > limit) {
            break;
          }
        }
        if (matched.length > limit) {
          break;
        }
      }

      const hasMore = matched.length > limit;
      const events = hasMore ? matched.slice(0, limit) : matched;
      const nextCursor = hasMore && events.length > 0 ? String(events[events.length - 1]!.seq) : undefined;

      return {
        events,
        hasMore,
        ...(nextCursor !== undefined ? { nextCursor } : {}),
        config: { logLevel: this.logLevel },
        status: {
          logLevel: this.logLevel,
          bytes: totalBytes,
          slots: nonEmptySlots.length,
          maxBytes: this.maxFiles * this.maxFileBytes,
        },
      };
    });
  }

  async read(id: string): Promise<AuditReadResult> {
    this.assertOpen();
    if (typeof id !== 'string' || !EVENT_ID_RE.test(id)) {
      throw new AuditValidationError('invalid-audit-id', 'Invalid audit event id.');
    }
    return this.enqueueWork(async () => {
      if (this.closed) {
        throw new Error('audit-store-closed');
      }
      const parsedSlots = await this.readAllSlots();
      for (const slot of parsedSlots) {
        for (const event of slot.events) {
          if (event.id === id) {
            return { found: true, event };
          }
        }
      }
      return { found: false, event: null };
    });
  }

  async clear(): Promise<AuditStoreStatus> {
    this.assertOpen();
    return this.enqueueWork(async () => {
      if (this.closed) {
        throw new Error('audit-store-closed');
      }
      await this.closeActiveHandle();
      for (let slot = 0; slot < this.maxFiles; slot += 1) {
        const slotPath = this.slotPath(slot);
        try {
          const st = await lstat(slotPath);
          assertSafeFileStat(st, this.platform);
          await unlink(slotPath);
        } catch (err) {
          if ((err as NodeJS.ErrnoException).code === 'ENOENT') continue;
          throw err;
        }
      }
      this.activeSlot = 0;
      this.currentBytes = 0;
      await this.openActiveSlotForAppend();
      return {
        logLevel: this.logLevel,
        bytes: 0,
        slots: 0,
        maxBytes: this.maxFiles * this.maxFileBytes,
      };
    });
  }

  async flush(): Promise<void> {
    await this.workChain;
  }

  async close(): Promise<void> {
    if (this.closePromise) {
      return this.closePromise;
    }
    this.closed = true;
    this.closePromise = this.enqueueWork(async () => {
      this.handleTerminated = true;
      await this.closeActiveHandle();
    });
    return this.closePromise;
  }

  private assertInitialized(): void {
    if (!this.initialized) {
      throw new Error('audit-store-not-initialized');
    }
  }

  private assertOpen(): void {
    this.assertInitialized();
    if (this.closed) {
      throw new Error('audit-store-closed');
    }
  }

  private slotPath(slot: number): string {
    return join(this.auditDir, `${SLOT_PREFIX}${slot}${SLOT_SUFFIX}`);
  }

  private enqueueWork<T>(task: () => Promise<T>): Promise<T> {
    const next = this.workChain.then(task);
    this.workChain = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  private async closeActiveHandle(): Promise<void> {
    if (!this.handle) return;
    const h = this.handle;
    this.handle = undefined;
    await h.close().catch(() => {});
  }

  private async assertSafeExistingFile(filePath: string): Promise<boolean> {
    try {
      const st = await lstat(filePath);
      assertSafeFileStat(st, this.platform);
      return true;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === 'ENOENT') {
        return false;
      }
      throw err;
    }
  }

  private async writeConfigAtomic(logLevel: AuditLogLevel): Promise<void> {
    await this.assertSafeExistingFile(this.configPath);
    tempCounter += 1;
    const tmpPath = `${this.configPath}.tmp.${process.pid}.${tempCounter}.${randomBytes(4).toString('hex')}`;
    const payload: AuditConfigDiskPayload = { version: 1, logLevel };
    const flags =
      constants.O_CREAT |
      constants.O_EXCL |
      constants.O_WRONLY |
      (constants.O_NOFOLLOW ?? 0);
    let fh: FileHandle | undefined;
    try {
      fh = await open(tmpPath, flags, 0o600);
      if (isPosixPlatform(this.platform)) {
        await fh.chmod(0o600);
      }
      await fh.writeFile(`${JSON.stringify(payload, null, 2)}\n`, 'utf8');
      await fh.datasync();
      await fh.close();
      fh = undefined;
      await rename(tmpPath, this.configPath);
    } catch (err) {
      await fh?.close().catch(() => {});
      await rm(tmpPath, { force: true }).catch(() => {});
      throw err;
    }
  }

  private async loadOrCreateConfig(): Promise<void> {
    const exists = await this.assertSafeExistingFile(this.configPath);
    if (!exists) {
      await this.writeConfigAtomic(this.logLevel);
      return;
    }
    const fh = await open(this.configPath, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
    let raw: string;
    try {
      assertSafeFileStat(await fh.stat(), this.platform);
      raw = await fh.readFile('utf8');
    } finally {
      await fh.close();
    }
    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      throw new Error('invalid-audit-config-file');
    }
    if (
      parsed === null ||
      typeof parsed !== 'object' ||
      Array.isArray(parsed) ||
      (parsed as Record<string, unknown>).version !== 1 ||
      !VALID_LEVELS.has(String((parsed as Record<string, unknown>).logLevel))
    ) {
      throw new Error('invalid-audit-config-file');
    }
    this.logLevel = (parsed as AuditConfigDiskPayload).logLevel;
  }

  private async inspectAndHealSlot(slot: number): Promise<ParsedSlot | null> {
    const slotPath = this.slotPath(slot);
    const exists = await this.assertSafeExistingFile(slotPath);
    if (!exists) return null;

    const fh = await open(slotPath, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
    let buf: Buffer;
    try {
      assertSafeFileStat(await fh.stat(), this.platform);
      buf = await fh.readFile();
    } finally {
      await fh.close();
    }

    const events: AuditEvent[] = [];
    let validByteEnd = 0;
    let lineStart = 0;
    let minSeq = Number.MAX_SAFE_INTEGER;
    let maxSeq = 0;

    while (lineStart < buf.byteLength) {
      const prevLineStart = lineStart;
      const nlIdx = buf.indexOf(0x0a, lineStart);
      if (nlIdx === -1) {
        // Incomplete torn trailing line without newline; truncate below.
        break;
      }
      const lineStr = buf.subarray(lineStart, nlIdx).toString('utf8').trim();
      lineStart = nlIdx + 1;
      if (lineStr.length === 0) {
        if (validByteEnd === prevLineStart) {
          validByteEnd = lineStart;
        }
        continue;
      }
      try {
        const parsed = JSON.parse(lineStr) as unknown;
        if (isValidAuditEvent(parsed)) {
          events.push(parsed);
          if (parsed.seq < minSeq) minSeq = parsed.seq;
          if (parsed.seq > maxSeq) maxSeq = parsed.seq;
          validByteEnd = lineStart;
        }
      } catch {
        // If malformed line is at EOF (no later valid lines), validByteEnd stays before it for healing.
      }
    }

    if (validByteEnd < buf.byteLength) {
      const healHandle = await open(slotPath, constants.O_RDWR | (constants.O_NOFOLLOW ?? 0));
      try {
        assertSafeFileStat(await healHandle.stat(), this.platform);
        await healHandle.truncate(validByteEnd);
        await healHandle.datasync();
      } finally {
        await healHandle.close();
      }
    }

    return {
      slot,
      events,
      minSeq: events.length > 0 ? minSeq : 0,
      maxSeq,
      bytes: validByteEnd,
    };
  }

  private async readAllSlots(): Promise<ParsedSlot[]> {
    const out: ParsedSlot[] = [];
    for (let slot = 0; slot < this.maxFiles; slot += 1) {
      const slotPath = this.slotPath(slot);
      const exists = await this.assertSafeExistingFile(slotPath);
      if (!exists) continue;
      const fh = await open(slotPath, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
      let buf: Buffer;
      try {
        assertSafeFileStat(await fh.stat(), this.platform);
        buf = await fh.readFile();
      } finally {
        await fh.close();
      }
      const events: AuditEvent[] = [];
      let minSeq = Number.MAX_SAFE_INTEGER;
      let maxSeq = 0;
      let lineStart = 0;
      while (lineStart < buf.byteLength) {
        const nlIdx = buf.indexOf(0x0a, lineStart);
        if (nlIdx === -1) break;
        const lineStr = buf.subarray(lineStart, nlIdx).toString('utf8').trim();
        lineStart = nlIdx + 1;
        if (lineStr.length === 0) continue;
        try {
          const parsed = JSON.parse(lineStr) as unknown;
          if (isValidAuditEvent(parsed)) {
            events.push(parsed);
            if (parsed.seq < minSeq) minSeq = parsed.seq;
            if (parsed.seq > maxSeq) maxSeq = parsed.seq;
          }
        } catch {
          // Ignore any malformed line.
        }
      }
      out.push({
        slot,
        events,
        minSeq: events.length > 0 ? minSeq : 0,
        maxSeq,
        bytes: buf.byteLength,
      });
    }
    return out;
  }

  private async openActiveSlotForAppend(): Promise<void> {
    await this.closeActiveHandle();
    const slotPath = this.slotPath(this.activeSlot);
    await this.assertSafeExistingFile(slotPath);
    const flags =
      constants.O_CREAT |
      constants.O_APPEND |
      constants.O_WRONLY |
      (constants.O_NOFOLLOW ?? 0);
    const fh = await open(slotPath, flags, 0o600);
    try {
      const st = await fh.stat();
      assertSafeFileStat(st, this.platform);
      this.currentBytes = st.size;
      this.handle = fh;
    } catch (err) {
      await fh.close().catch(() => {});
      throw err;
    }
  }

  private async rotateActiveSlot(): Promise<void> {
    await this.closeActiveHandle();
    this.activeSlot = (this.activeSlot + 1) % this.maxFiles;
    const slotPath = this.slotPath(this.activeSlot);
    await this.assertSafeExistingFile(slotPath);
    // Open without O_TRUNC so fstat safety checks complete before truncating the target inode.
    const flags =
      constants.O_CREAT |
      constants.O_WRONLY |
      (constants.O_NOFOLLOW ?? 0);
    const fh = await open(slotPath, flags, 0o600);
    try {
      const st = await fh.stat();
      assertSafeFileStat(st, this.platform);
      await fh.truncate(0);
      this.currentBytes = 0;
      this.handle = fh;
    } catch (err) {
      await fh.close().catch(() => {});
      throw err;
    }
  }

  private async writeLineBuffer(lineBuf: Buffer): Promise<void> {
    if (!this.handle) {
      await this.openActiveSlotForAppend();
    }
    if (this.currentBytes > 0 && this.currentBytes + lineBuf.byteLength > this.maxFileBytes) {
      await this.rotateActiveSlot();
    }
    const fh = this.handle!;
    let offset = 0;
    try {
      while (offset < lineBuf.byteLength) {
        const { bytesWritten } = await fh.write(lineBuf, offset, lineBuf.byteLength - offset);
        if (bytesWritten <= 0) {
          throw new Error('audit-write-stalled');
        }
        offset += bytesWritten;
      }
      this.currentBytes += lineBuf.byteLength;
    } catch (err) {
      if (offset > 0) {
        await fh.truncate(this.currentBytes).catch(() => {});
      }
      await this.closeActiveHandle();
      throw err;
    }
  }
}
