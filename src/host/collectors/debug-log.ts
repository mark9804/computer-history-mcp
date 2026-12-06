import { constants } from 'node:fs';
import { lstat, open } from 'node:fs/promises';
import type { FileHandle } from 'node:fs/promises';
import { join } from 'node:path';
import type { DebugLogEntry } from '../../shared/ipc-types.ts';
import {
  assertExistingSafeDirectory,
  assertSafeFileStat,
  prepareDataDirectory,
} from '../../storage/platform-paths.ts';

const DEFAULT_FILE_PREFIX = 'trace';
const DEFAULT_MAX_FILE_BYTES = 1_048_576;
const DEFAULT_MAX_FILES = 4;
const MAX_QUEUE = 128;
const MAX_QUEUE_BYTES = 512 * 1024;
const MAX_LINE_BYTES = 8_192;
const FILE_PREFIX_PATTERN = /^[a-z0-9-]{1,32}$/;

export interface CollectorDebugLogOptions {
  filePrefix?: string;
  maxFiles?: number;
  maxFileBytes?: number;
}

function sanitizeEntry(entry: DebugLogEntry): DebugLogEntry | null {
  if (
    !entry ||
    typeof entry !== 'object' ||
    typeof entry.timeMs !== 'number' ||
    !Number.isFinite(entry.timeMs) ||
    typeof entry.event !== 'string' ||
    entry.event.length === 0 ||
    entry.event.length > 128
  ) {
    return null;
  }
  const clean: DebugLogEntry = {
    timeMs: Math.trunc(entry.timeMs),
    event: entry.event,
    ...(typeof entry.runId === 'string' && entry.runId.length > 0 && entry.runId.length <= 128
      ? { runId: entry.runId }
      : {}),
  };
  if (entry.detail && typeof entry.detail === 'object' && !Array.isArray(entry.detail)) {
    const detail: Record<string, string | number | boolean | null> = {};
    const keys = Object.keys(entry.detail).slice(0, 24);
    for (const key of keys) {
      if (key.length === 0 || key.length > 64) continue;
      const val = entry.detail[key];
      if (val === null || typeof val === 'boolean') {
        detail[key] = val;
      } else if (typeof val === 'number' && Number.isFinite(val)) {
        detail[key] = val;
      } else if (typeof val === 'string' && val.length <= 256 && val.isWellFormed()) {
        detail[key] = val;
      }
    }
    if (Object.keys(detail).length > 0) {
      clean.detail = detail;
    }
  }
  return clean;
}

export class CollectorDebugLog {
  readonly directory: string;
  readonly enabled: boolean;
  readonly #filePrefix: string;
  readonly #maxFiles: number;
  readonly #maxFileBytes: number;

  #handle: FileHandle | undefined;
  #slot = 0;
  #currentBytes = 0;
  #pending = 0;
  #queuedBytes = 0;
  #opened = false;
  #closed = false;
  #failed = false;
  #work: Promise<void> = Promise.resolve();

  constructor(directory: string, enabled = false, options: CollectorDebugLogOptions = {}) {
    const filePrefix = options.filePrefix ?? DEFAULT_FILE_PREFIX;
    const maxFiles = options.maxFiles ?? DEFAULT_MAX_FILES;
    const maxFileBytes = options.maxFileBytes ?? DEFAULT_MAX_FILE_BYTES;
    if (
      typeof filePrefix !== 'string' ||
      !FILE_PREFIX_PATTERN.test(filePrefix) ||
      !Number.isSafeInteger(maxFiles) ||
      maxFiles < 1 ||
      maxFiles > 32 ||
      !Number.isSafeInteger(maxFileBytes) ||
      maxFileBytes < 1024 ||
      maxFileBytes > 16 * 1024 * 1024
    ) {
      throw new Error('invalid-debug-log-options');
    }
    this.directory = directory;
    this.enabled = enabled === true;
    this.#filePrefix = filePrefix;
    this.#maxFiles = maxFiles;
    this.#maxFileBytes = maxFileBytes;
  }

  #slotPath(slot: number): string {
    return join(this.directory, `${this.#filePrefix}-${slot}.jsonl`);
  }

  async #assertSafeFileIfExists(filePath: string): Promise<void> {
    try {
      assertSafeFileStat(await lstat(filePath));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        return;
      }
      throw error;
    }
  }

  async #selectResumeSlot(): Promise<number> {
    let bestSlot = 0;
    let bestMtimeNs = -1n;
    let bestSize = BigInt(Number.MAX_SAFE_INTEGER);

    for (let slot = 0; slot < this.#maxFiles; slot++) {
      const candidatePath = this.#slotPath(slot);
      try {
        const st = await lstat(candidatePath, { bigint: true });
        assertSafeFileStat(st);
        const mtimeNs = st.mtimeNs;
        const size = st.size;
        // On equal mtimeNs (e.g., wrap-around within one FS timestamp tick), the freshly
        // rotated active slot is strictly smaller than the full slot it rotated out of.
        if (
          mtimeNs > bestMtimeNs ||
          (mtimeNs === bestMtimeNs && (size < bestSize || (size === bestSize && slot > bestSlot)))
        ) {
          bestSlot = slot;
          bestMtimeNs = mtimeNs;
          bestSize = size;
        }
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
          continue;
        }
        throw error;
      }
    }
    return bestSlot;
  }

  async prepare(): Promise<void> {
    if (!this.enabled || this.#opened || this.#closed || this.#failed) {
      return;
    }
    const init = this.#work.then(async () => {
      if (this.#opened || this.#closed || this.#failed) return;
      try {
        await prepareDataDirectory(this.directory);
        // Resume the most recently written ring slot so restart rotation always evicts the oldest log, never the newest.
        this.#slot = await this.#selectResumeSlot();
        const filePath = this.#slotPath(this.#slot);
        await this.#assertSafeFileIfExists(filePath);
        this.#handle = await open(
          filePath,
          constants.O_CREAT | constants.O_APPEND | constants.O_WRONLY | (constants.O_NOFOLLOW ?? 0),
          0o600,
        );
        const st = await this.#handle.stat();
        assertSafeFileStat(st);
        this.#currentBytes = st.size;
        this.#opened = true;
      } catch {
        this.#failed = true;
        await this.#releaseHandle();
      }
    });
    this.#work = init;
    await init;
  }

  append(entry: DebugLogEntry): void {
    if (!this.enabled || !this.#opened || this.#closed || this.#failed) {
      return;
    }
    const sanitized = sanitizeEntry(entry);
    if (!sanitized) return;

    const line = Buffer.from(JSON.stringify(sanitized) + '\n', 'utf8');
    if (
      line.length > MAX_LINE_BYTES ||
      this.#pending >= MAX_QUEUE ||
      this.#queuedBytes + line.length > MAX_QUEUE_BYTES
    ) {
      return;
    }

    this.#pending++;
    this.#queuedBytes += line.length;
    this.#work = this.#work
      .then(async () => {
        // Drain entries queued before close() runs; close() only rejects new appends synchronously.
        if (!this.#opened || this.#failed || !this.#handle) return;
        if (this.#currentBytes + line.length > this.#maxFileBytes) {
          await this.#rotate();
        }
        if (!this.#handle) return;
        await this.#handle.write(line);
        this.#currentBytes += line.length;
      })
      .catch(async () => {
        this.#failed = true;
        await this.#releaseHandle();
      })
      .finally(() => {
        this.#pending--;
        this.#queuedBytes -= line.length;
      });
  }

  async flush(): Promise<void> {
    if (!this.enabled) return;
    const drain = this.#work.then(async () => {
      try {
        await this.#handle?.datasync();
      } catch {
        // Ignore datasync failure on optional debug log.
      }
    });
    this.#work = drain;
    await drain;
  }

  async close(): Promise<void> {
    if (!this.enabled) {
      this.#closed = true;
      return;
    }
    if (this.#closed) {
      await this.#work;
      return;
    }
    this.#closed = true;
    const shutdown = this.#work.then(async () => {
      try {
        await this.#handle?.datasync();
      } catch {
        // Ignore datasync failure on close.
      } finally {
        await this.#releaseHandle();
      }
    });
    this.#work = shutdown;
    await shutdown;
  }

  async #rotate(): Promise<void> {
    await this.#releaseHandle();
    await assertExistingSafeDirectory(this.directory);
    this.#slot = (this.#slot + 1) % this.#maxFiles;
    const filePath = this.#slotPath(this.#slot);
    await this.#assertSafeFileIfExists(filePath);
    this.#handle = await open(
      filePath,
      constants.O_CREAT | constants.O_TRUNC | constants.O_WRONLY | (constants.O_NOFOLLOW ?? 0),
      0o600,
    );
    assertSafeFileStat(await this.#handle.stat());
    this.#currentBytes = 0;
  }

  async #releaseHandle(): Promise<void> {
    const h = this.#handle;
    this.#handle = undefined;
    if (h) {
      await h.close().catch(() => {});
    }
  }
}
