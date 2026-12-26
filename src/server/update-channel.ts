import { constants } from 'node:fs';
import { lstat, open } from 'node:fs/promises';
import { join } from 'node:path';
import type { UpdateChannel } from '../shared/api-types.ts';

export const UPDATE_CHANNEL_FILENAME = 'update-channel.json';
export const MAX_UPDATE_CHANNEL_BYTES = 4096;
export const DEFAULT_UPDATE_CHANNEL_ENV_KEY = 'COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL';

export function parseUpdateChannel(raw: unknown): UpdateChannel | null {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (trimmed === 'stable' || trimmed === 'canary') {
    return trimmed;
  }
  return null;
}

function isStrictUpdateChannel(raw: unknown): raw is UpdateChannel {
  return raw === 'stable' || raw === 'canary';
}

/**
 * Reads `<dataDir>/update-channel.json` safely, rejecting symlinks, non-regular files,
 * oversized files (> 4096 bytes), TOCTOU inode swaps, or invalid JSON schemas.
 */
export async function readSavedUpdateChannel(dataDir: string): Promise<UpdateChannel | null> {
  if (!dataDir) return null;
  const filePath = join(dataDir, UPDATE_CHANNEL_FILENAME);

  let preStat;
  try {
    preStat = await lstat(filePath);
  } catch {
    return null;
  }
  if (preStat.isSymbolicLink() || !preStat.isFile() || preStat.size > MAX_UPDATE_CHANNEL_BYTES) {
    return null;
  }

  const openFlags = constants.O_RDONLY | (typeof constants.O_NOFOLLOW === 'number' ? constants.O_NOFOLLOW : 0);
  let handle;
  try {
    handle = await open(filePath, openFlags);
  } catch {
    return null;
  }

  try {
    const fdStat = await handle.stat();
    if (
      !fdStat.isFile() ||
      fdStat.size > MAX_UPDATE_CHANNEL_BYTES ||
      fdStat.ino !== preStat.ino ||
      fdStat.dev !== preStat.dev
    ) {
      return null;
    }

    // Read at most MAX_UPDATE_CHANNEL_BYTES + 1 bytes so concurrent file growth cannot over-allocate.
    const buffer = Buffer.allocUnsafe(MAX_UPDATE_CHANNEL_BYTES + 1);
    let offset = 0;
    while (offset < buffer.length) {
      const { bytesRead } = await handle.read(buffer, offset, buffer.length - offset, offset);
      if (bytesRead <= 0) break;
      offset += bytesRead;
    }
    if (offset === 0 || offset > MAX_UPDATE_CHANNEL_BYTES) {
      return null;
    }

    const parsed: unknown = JSON.parse(buffer.subarray(0, offset).toString('utf8'));
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return null;
    }
    const record = parsed as Record<string, unknown>;
    if (record.version !== 1 || !isStrictUpdateChannel(record.channel)) {
      return null;
    }
    return record.channel;
  } catch {
    return null;
  } finally {
    await handle.close().catch(() => {});
  }
}

export async function hasUpdateChannelConfig(
  dataDir: string,
  env: NodeJS.ProcessEnv = process.env,
): Promise<boolean> {
  if (env[DEFAULT_UPDATE_CHANNEL_ENV_KEY]?.trim()) {
    return true;
  }
  if (!dataDir) {
    return false;
  }
  try {
    await lstat(join(dataDir, UPDATE_CHANNEL_FILENAME));
    return true;
  } catch {
    return false;
  }
}

/**
 * Resolves the active update channel using the shared precedence contract:
 * 1. `<dataDir>/update-channel.json` (version === 1, channel === 'stable' | 'canary', symlink-safe)
 * 2. `env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL` ('stable' | 'canary')
 * 3. `'stable'` fallback
 */
export async function readUpdateChannel(
  dataDir: string,
  env: NodeJS.ProcessEnv = process.env,
): Promise<UpdateChannel> {
  const fromFile = await readSavedUpdateChannel(dataDir);
  if (fromFile !== null) {
    return fromFile;
  }
  return parseUpdateChannel(env[DEFAULT_UPDATE_CHANNEL_ENV_KEY]) ?? 'stable';
}
