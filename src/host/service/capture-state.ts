import { randomBytes } from 'node:crypto';
import { constants } from 'node:fs';
import { chmod, lstat, open, rename, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import type { NormalizedCaptureStartOptions } from '../../shared/api-types.ts';
import { validateCaptureStartOptions } from '../../shared/app-policy.ts';
import { assertExistingSafeDirectory, assertSafeFileStat, isPosixPlatform } from '../../storage/platform-paths.ts';

export const CAPTURE_STATE_FILENAME = 'capture-state.json';

export type DesiredCaptureState = 'running' | 'stopped';

export interface PersistedCaptureState {
  version: 1;
  desiredState: DesiredCaptureState;
  scope: NormalizedCaptureStartOptions | null;
  updatedAtMs: number;
}

const MAX_CAPTURE_STATE_BYTES = 32_768;

export async function writeCaptureState(
  dataDir: string,
  state: { desiredState: DesiredCaptureState; scope: NormalizedCaptureStartOptions | null },
  options: { platform?: NodeJS.Platform; nowMs?: number } = {},
): Promise<void> {
  const platform = options.platform ?? process.platform;
  const nowMs = options.nowMs ?? Date.now();
  if (state.desiredState === 'running' && state.scope === null) {
    throw new Error('invalid-capture-state');
  }

  const safeRoot = await assertExistingSafeDirectory(dataDir, platform);
  const targetPath = join(safeRoot, CAPTURE_STATE_FILENAME);
  try {
    const existing = await lstat(targetPath);
    if (existing.isSymbolicLink() || !existing.isFile()) {
      throw new Error('unsafe-capture-state-file');
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw error;
    }
  }

  const normalizedScope = state.scope !== null ? validateCaptureStartOptions(state.scope, platform) : null;
  const payload: PersistedCaptureState = {
    version: 1,
    desiredState: state.desiredState,
    scope: normalizedScope,
    updatedAtMs: nowMs,
  };

  const tmpPath = `${targetPath}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`;
  try {
    await writeFile(tmpPath, `${JSON.stringify(payload, null, 2)}\n`, {
      encoding: 'utf8',
      mode: 0o600,
      flag: 'wx',
    });
    if (isPosixPlatform(platform)) {
      await chmod(tmpPath, 0o600);
    }
    await rename(tmpPath, targetPath);
    if (isPosixPlatform(platform)) {
      await chmod(targetPath, 0o600);
    }
  } catch (error) {
    await rm(tmpPath, { force: true }).catch(() => {});
    throw error;
  }
}

export async function readCaptureState(
  dataDir: string,
  options: { platform?: NodeJS.Platform } = {},
): Promise<PersistedCaptureState | null> {
  const platform = options.platform ?? process.platform;
  let safeRoot: string;
  try {
    safeRoot = await assertExistingSafeDirectory(dataDir, platform);
  } catch {
    return null;
  }

  const targetPath = join(safeRoot, CAPTURE_STATE_FILENAME);
  let pathStat;
  try {
    pathStat = await lstat(targetPath);
    assertSafeFileStat(pathStat, platform);
    if (pathStat.size <= 0 || pathStat.size > MAX_CAPTURE_STATE_BYTES) {
      return null;
    }
  } catch {
    return null;
  }

  const openFlags = constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0);
  let raw: string;
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    fh = await open(targetPath, openFlags);
    const openedStat = await fh.stat();
    assertSafeFileStat(openedStat, platform);
    if (
      openedStat.size <= 0 ||
      openedStat.size > MAX_CAPTURE_STATE_BYTES ||
      (isPosixPlatform(platform) && (openedStat.dev !== pathStat.dev || openedStat.ino !== pathStat.ino))
    ) {
      return null;
    }
    raw = await fh.readFile('utf8');
  } catch {
    return null;
  } finally {
    await fh?.close().catch(() => {});
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return null;
  }

  const rec = parsed as Record<string, unknown>;
  if (
    rec.version !== 1 ||
    (rec.desiredState !== 'running' && rec.desiredState !== 'stopped') ||
    typeof rec.updatedAtMs !== 'number' ||
    !Number.isFinite(rec.updatedAtMs)
  ) {
    return null;
  }

  if (rec.scope === null) {
    if (rec.desiredState !== 'stopped') {
      return null;
    }
    return {
      version: 1,
      desiredState: 'stopped',
      scope: null,
      updatedAtMs: rec.updatedAtMs,
    };
  }

  try {
    const normalized = validateCaptureStartOptions(rec.scope, platform);
    return {
      version: 1,
      desiredState: rec.desiredState,
      scope: normalized,
      updatedAtMs: rec.updatedAtMs,
    };
  } catch {
    return null;
  }
}

export async function markCaptureStateStoppedIfRunning(
  dataDir: string,
  fallbackScope: NormalizedCaptureStartOptions | null,
  options: { platform?: NodeJS.Platform; nowMs?: number } = {},
): Promise<void> {
  const current = await readCaptureState(dataDir, options);
  if (current?.desiredState !== 'running') {
    return;
  }
  await writeCaptureState(
    dataDir,
    {
      desiredState: 'stopped',
      scope: fallbackScope ?? current.scope,
    },
    options,
  );
}
