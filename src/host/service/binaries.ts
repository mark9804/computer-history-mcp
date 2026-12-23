import { createHash } from 'node:crypto';
import { lstat, readFile } from 'node:fs/promises';
import { dirname, isAbsolute, join, resolve } from 'node:path';
import { isPosixPlatform } from '../../storage/platform-paths.ts';

export interface BinaryFacts {
  path: string;
  sha256: string;
}

export interface VerifyNativeBinaryOptions {
  manifestDir?: string;
  env?: NodeJS.ProcessEnv;
}

function sameDirectory(a: string, b: string): boolean {
  const left = resolve(a);
  const right = resolve(b);
  return process.platform === 'win32' ? left.toLowerCase() === right.toLowerCase() : left === right;
}

function resolveManifestDirectory(binaryPath: string, options: VerifyNativeBinaryOptions): string {
  if (options.manifestDir !== undefined) {
    return options.manifestDir;
  }
  const env = options.env ?? process.env;
  const envManifestDir = env.COMPUTER_HISTORY_NATIVE_MANIFEST_DIR?.trim();
  if (envManifestDir) {
    const envBinDir = env.COMPUTER_HISTORY_NATIVE_BIN_DIR?.trim();
    if (!envBinDir || sameDirectory(dirname(binaryPath), envBinDir)) {
      return envManifestDir;
    }
  }
  return dirname(binaryPath);
}

export async function verifyNativeBinary(
  path: string,
  name: 'computer-history-collector' | 'computer-history-key-store',
  options: VerifyNativeBinaryOptions = {},
): Promise<BinaryFacts> {
  if (!isAbsolute(path)) {
    throw new Error('native-path-must-be-absolute');
  }

  const metadata = await lstat(path);
  if (!metadata.isFile() || metadata.isSymbolicLink() || metadata.size > 128 * 1024 * 1024) {
    throw new Error('unsafe-native-file');
  }
  if (isPosixPlatform() && ((metadata.mode & 0o022) !== 0 || (metadata.mode & 0o111) === 0)) {
    throw new Error('unsafe-native-file');
  }

  const dirStat = await lstat(dirname(path));
  if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) {
    throw new Error('unsafe-native-file');
  }

  const manifestDir = resolveManifestDirectory(path, options);
  if (!isAbsolute(manifestDir)) {
    throw new Error('unsafe-native-manifest');
  }
  const manifestDirStat = await lstat(manifestDir);
  if (manifestDirStat.isSymbolicLink() || !manifestDirStat.isDirectory()) {
    throw new Error('unsafe-native-manifest');
  }

  const manifestPath = join(manifestDir, 'manifest.json');
  const manifestStat = await lstat(manifestPath);
  if (!manifestStat.isFile() || manifestStat.isSymbolicLink() || manifestStat.size > 16384) {
    throw new Error('unsafe-native-manifest');
  }
  if (isPosixPlatform() && (manifestStat.mode & 0o022) !== 0) {
    throw new Error('unsafe-native-manifest');
  }

  const parsed: unknown = JSON.parse(await readFile(manifestPath, 'utf8'));
  if (
    !parsed ||
    typeof parsed !== 'object' ||
    !('version' in parsed) ||
    parsed.version !== 1 ||
    !('platform' in parsed) ||
    parsed.platform !== process.platform ||
    !('arch' in parsed) ||
    parsed.arch !== process.arch ||
    !('files' in parsed) ||
    !parsed.files ||
    typeof parsed.files !== 'object'
  ) {
    throw new Error('native-manifest-mismatch');
  }

  const files = parsed.files as Record<string, unknown>;
  const record = files[name] ?? (process.platform === 'win32' ? files[`${name}.exe`] : undefined);
  if (
    !record ||
    typeof record !== 'object' ||
    !('sha256' in record) ||
    typeof record.sha256 !== 'string' ||
    !/^[a-f0-9]{64}$/.test(record.sha256)
  ) {
    throw new Error('native-manifest-entry-missing');
  }

  const hash = createHash('sha256').update(await readFile(path)).digest('hex');
  if (record.sha256 !== hash) {
    throw new Error('native-hash-mismatch');
  }

  return { path, sha256: hash };
}
