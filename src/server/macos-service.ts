import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { constants } from 'node:fs';
import { chmod, lstat, mkdir, open, rename, rm, unlink, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join, posix, resolve } from 'node:path';
import type { Writable } from 'node:stream';
import { parseArgs } from 'node:util';
import { readCaptureState } from '../host/service/capture-state.ts';
import { assertExistingSafeDirectory, assertSafeFileStat, defaultDataRoot } from '../storage/platform-paths.ts';
import { loadNativeStorageLock } from '../storage/storage-lock.ts';
import { DEFAULT_HTTP_PORT } from './http-server.ts';

export const LAUNCH_AGENT_LABEL = 'com.computer-history.mcp.host';
export const LAUNCH_AGENT_PLIST_FILENAME = 'com.computer-history.mcp.host.plist';
export const DEFAULT_APP_NAME = 'ComputerHistoryHost.app';
export const LAUNCH_AGENT_THROTTLE_INTERVAL = 10;

const HOST_EXECUTABLE_SUFFIX = '.app/Contents/MacOS/ComputerHistoryHost';
const HOST_LOCK_MAX_BYTES = 512;
const DRAIN_MAX_ATTEMPTS = 100;
// HostAppDelegate graceful shutdown allows up to 3.0s before releasing host-app.lock;
// wait past that window when launchctl bootout succeeded before sending a fallback SIGTERM.
const LAUNCHD_BOOTED_OUT_GRACE_ATTEMPTS = 35;
const LAUNCHD_BOOTOUT_FAILED_GRACE_ATTEMPTS = 5;

export interface CommandOutput {
  status: number;
  stdout: string;
  stderr: string;
}

export interface LiveServerProbe {
  reachable: boolean;
  state?: string;
  reason?: string;
}

export interface ServiceCliRuntime {
  env?: NodeJS.ProcessEnv;
  stdout?: Writable;
  stderr?: Writable;
  platform?: NodeJS.Platform;
  uid?: number;
  homeDir?: string;
  cliScriptPath?: string;
  runCommand?: (executable: string, args: readonly string[]) => CommandOutput;
  probeLockHeld?: (lockPath: string) => Promise<boolean>;
  probeLiveServer?: (port: number, dataDir: string) => Promise<LiveServerProbe>;
  signalProcess?: (pid: number, signal: NodeJS.Signals) => boolean;
  sleepMs?: (ms: number) => Promise<void>;
}

export interface LaunchAgentPlistSpec {
  hostExecutablePath: string;
  port: number;
  dataDir: string;
  debugTrace: boolean;
}

function xmlEscape(value: string): string {
  return value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
}

/**
 * Renders the canonical per-user Aqua LaunchAgent plist matching Swift `LaunchAgentManager.renderPlist`.
 */
export function renderLaunchAgentPlist(spec: LaunchAgentPlistSpec): string {
  const programArgs = [
    spec.hostExecutablePath,
    '--launched-by-agent',
    '--port',
    String(spec.port),
    '--data-dir',
    spec.dataDir,
  ];
  if (spec.debugTrace) {
    programArgs.push('--debug-trace');
  }
  const argLines = programArgs.map((arg) => `    <string>${xmlEscape(arg)}</string>`).join('\n');
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    '<dict>',
    '  <key>Label</key>',
    `  <string>${LAUNCH_AGENT_LABEL}</string>`,
    '  <key>AssociatedBundleIdentifiers</key>',
    '  <array>',
    `    <string>${LAUNCH_AGENT_LABEL}</string>`,
    '  </array>',
    '  <key>ProgramArguments</key>',
    '  <array>',
    argLines,
    '  </array>',
    '  <key>RunAtLoad</key>',
    '  <true/>',
    '  <key>KeepAlive</key>',
    '  <dict>',
    '    <key>SuccessfulExit</key>',
    '    <false/>',
    '  </dict>',
    '  <key>LimitLoadToSessionType</key>',
    '  <string>Aqua</string>',
    '  <key>ProcessType</key>',
    '  <string>Interactive</string>',
    '  <key>ThrottleInterval</key>',
    `  <integer>${LAUNCH_AGENT_THROTTLE_INTERVAL}</integer>`,
    '</dict>',
    '</plist>',
    '',
  ].join('\n');
}

export function resolveDefaultAppPath(cliScriptPath: string | undefined, homeDir: string): string {
  if (cliScriptPath) {
    const normalized = posix.resolve(cliScriptPath.replaceAll('\\', '/'));
    const suffix = '/Contents/Resources/runtime/dist/server/cli.js';
    if (normalized.endsWith(suffix)) {
      const bundleRoot = normalized.slice(0, -suffix.length);
      if (bundleRoot.endsWith('.app')) {
        return bundleRoot;
      }
    }
  }
  return join(homeDir, 'Applications', DEFAULT_APP_NAME);
}

export function parseLaunchctlPrintOutput(stdout: string): { pid: number | null; state: string | null } {
  const pidMatch = /^\s*pid\s*=\s*(\d+)\s*$/m.exec(stdout);
  const stateMatch = /^\s*state\s*=\s*([^\r\n]+?)\s*$/m.exec(stdout);
  const parsedPid = pidMatch?.[1] ? Number(pidMatch[1]) : null;
  return {
    pid: parsedPid !== null && Number.isInteger(parsedPid) && parsedPid > 0 ? parsedPid : null,
    state: stateMatch?.[1] ? stateMatch[1].trim() : null,
  };
}

function defaultRunCommand(executable: string, args: readonly string[]): CommandOutput {
  const res = spawnSync(executable, [...args], {
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
  });
  return {
    status: res.status ?? 1,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? (res.error ? res.error.message : ''),
  };
}

function defaultSleepMs(ms: number): Promise<void> {
  return new Promise((resolveDone) => setTimeout(resolveDone, ms));
}

function defaultSignalProcess(pid: number, signal: NodeJS.Signals): boolean {
  try {
    process.kill(pid, signal);
    return true;
  } catch {
    return false;
  }
}

async function verifyNoSymlinkChainForDir(targetDir: string): Promise<boolean> {
  // Stop before root-level OS firmlinks such as /tmp -> private/tmp and /var -> private/var.
  let current = targetDir;
  while (true) {
    const parent = dirname(current);
    if (parent === current || parent === '/') {
      break;
    }
    try {
      const st = await lstat(current);
      if (st.isSymbolicLink()) {
        return false;
      }
    } catch {
      return false;
    }
    current = parent;
  }
  return true;
}

async function readHostLockPidSafe(dataDir: string, uid: number): Promise<number | null> {
  if (
    typeof dataDir !== 'string' ||
    dataDir.length === 0 ||
    dataDir.length > 4096 ||
    !dataDir.isWellFormed() ||
    /[\u0000-\u001f\u007f]/.test(dataDir) ||
    !isAbsolute(dataDir)
  ) {
    return null;
  }
  const normalizedDir = resolve(dataDir);
  if (normalizedDir === dirname(normalizedDir)) {
    return null;
  }

  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    if (typeof process.getuid === 'function' && uid === process.getuid()) {
      await assertExistingSafeDirectory(normalizedDir, 'darwin');
    } else if (!(await verifyNoSymlinkChainForDir(normalizedDir))) {
      return null;
    }

    const dirStat = await lstat(normalizedDir);
    if (
      dirStat.isSymbolicLink() ||
      !dirStat.isDirectory() ||
      (Number(dirStat.mode) & 0o077) !== 0 ||
      Number(dirStat.uid) !== uid
    ) {
      return null;
    }

    const lockPath = join(normalizedDir, 'host-app.lock');
    const pathStat = await lstat(lockPath);
    if (
      pathStat.isSymbolicLink() ||
      !pathStat.isFile() ||
      Number(pathStat.nlink) !== 1 ||
      Number(pathStat.uid) !== uid ||
      (Number(pathStat.mode) & 0o077) !== 0 ||
      pathStat.size <= 0 ||
      pathStat.size > HOST_LOCK_MAX_BYTES
    ) {
      return null;
    }

    fh = await open(
      lockPath,
      constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0),
    );
    const openedStat = await fh.stat();
    if (
      openedStat.isSymbolicLink() ||
      !openedStat.isFile() ||
      Number(openedStat.nlink) !== 1 ||
      Number(openedStat.uid) !== uid ||
      (Number(openedStat.mode) & 0o077) !== 0 ||
      openedStat.size <= 0 ||
      openedStat.size > HOST_LOCK_MAX_BYTES ||
      openedStat.dev !== pathStat.dev ||
      openedStat.ino !== pathStat.ino
    ) {
      return null;
    }

    const buf = Buffer.alloc(HOST_LOCK_MAX_BYTES + 1);
    const { bytesRead } = await fh.read(buf, 0, buf.length, 0);
    if (bytesRead <= 0 || bytesRead > HOST_LOCK_MAX_BYTES) {
      return null;
    }

    const parsed = JSON.parse(buf.subarray(0, bytesRead).toString('utf8')) as unknown;
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return null;
    }
    const pid = (parsed as { pid?: unknown }).pid;
    if (
      typeof pid !== 'number' ||
      !Number.isInteger(pid) ||
      pid <= 1 ||
      pid > 0x7fffffff ||
      pid === process.pid
    ) {
      return null;
    }
    return pid;
  } catch {
    return null;
  } finally {
    await fh?.close().catch(() => {});
  }
}

async function trySignalVerifiedHostPid(
  dataDir: string,
  pid: number,
  uid: number,
  probeLockHeld: (lockPath: string) => Promise<boolean>,
  runCommand: (executable: string, args: readonly string[]) => CommandOutput,
  signalProcess: (pid: number, signal: NodeJS.Signals) => boolean,
): Promise<boolean> {
  const lockPath = join(dataDir, 'host-app.lock');
  if (!(await probeLockHeld(lockPath))) {
    return false;
  }

  // Pass `-ww` so macOS BSD `ps` never truncates long executable paths in non-TTY pipes.
  const ps = runCommand('/bin/ps', ['-ww', '-p', String(pid), '-o', 'uid=,comm=']);
  if (ps.status !== 0) {
    return false;
  }

  const nonEmptyLines = ps.stdout
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
  if (nonEmptyLines.length !== 1) {
    return false;
  }

  const match = /^(\d+)\s+(.+)$/.exec(nonEmptyLines[0]!);
  if (!match) {
    return false;
  }
  const procUid = Number(match[1]);
  const comm = match[2]!.trim();
  if (
    !Number.isInteger(procUid) ||
    procUid !== uid ||
    !comm.startsWith('/') ||
    !comm.endsWith(HOST_EXECUTABLE_SUFFIX) ||
    comm.length <= HOST_EXECUTABLE_SUFFIX.length
  ) {
    return false;
  }

  // Re-verify lock occupancy and PID payload right before signaling to close the TOCTOU window
  // against the non-unlinking lock file retaining a stale PID after the holder exits.
  if (!(await probeLockHeld(lockPath))) {
    return false;
  }
  const postPid = await readHostLockPidSafe(dataDir, uid);
  if (postPid !== pid) {
    return false;
  }

  return signalProcess(pid, 'SIGTERM');
}

interface StopAndDrainOptions {
  serviceTarget: string;
  drainDataDirs: readonly string[];
  targetDataDir: string;
  existingPlistDataDir: string | null;
  uid: number;
  mode: 'install' | 'uninstall';
  stderr?: Writable;
  runCommand: (executable: string, args: readonly string[]) => CommandOutput;
  probeLockHeld: (lockPath: string) => Promise<boolean>;
  signalProcess: (pid: number, signal: NodeJS.Signals) => boolean;
  sleepMs: (ms: number) => Promise<void>;
}

interface StopAndDrainResult {
  alreadyLoaded: boolean;
  bootedOut: boolean;
  launchdStillLoaded: boolean;
  standaloneSignaledPids: number[];
  remainingHostLockPaths: string[];
  remainingStoreLockPaths: string[];
}

async function stopExistingHostAndDrainLocks(options: StopAndDrainOptions): Promise<StopAndDrainResult> {
  const {
    serviceTarget,
    drainDataDirs,
    targetDataDir,
    existingPlistDataDir,
    uid,
    mode,
    stderr,
    runCommand,
    probeLockHeld,
    signalProcess,
    sleepMs,
  } = options;

  const warnedLockErrors = new Set<string>();
  const probeLock = async (lockPath: string): Promise<boolean> => {
    try {
      return await probeLockHeld(lockPath);
    } catch (error) {
      if (mode === 'uninstall') {
        if (!warnedLockErrors.has(lockPath)) {
          warnedLockErrors.add(lockPath);
          stderr?.write(
            `lock probe warning (${lockPath}): ${error instanceof Error ? error.message : String(error)}\n`,
          );
        }
        return false;
      }
      throw error;
    }
  };

  const initialPrint = runCommand('/bin/launchctl', ['print', serviceTarget]);
  const alreadyLoaded = initialPrint.status === 0;
  const initialLaunchdPid = alreadyLoaded ? parseLaunchctlPrintOutput(initialPrint.stdout).pid : null;
  let bootedOut = false;

  if (alreadyLoaded) {
    const bootout = runCommand('/bin/launchctl', ['bootout', serviceTarget]);
    if (bootout.status === 0) {
      bootedOut = true;
    } else if (stderr) {
      stderr.write(
        `launchctl bootout warning (${bootout.status}): ${bootout.stderr.trim() || bootout.stdout.trim()}\n`,
      );
    }
  }

  const waitStoreLockDirs = new Set<string>();
  if (mode === 'install') {
    waitStoreLockDirs.add(targetDataDir);
  }
  if (alreadyLoaded && initialLaunchdPid !== null) {
    waitStoreLockDirs.add(existingPlistDataDir ?? targetDataDir);
  }

  if (!alreadyLoaded) {
    let anyInitialHostLock = false;
    for (const dir of drainDataDirs) {
      if (await probeLock(join(dir, 'host-app.lock'))) {
        anyInitialHostLock = true;
        waitStoreLockDirs.add(dir);
      }
    }
    const initialTargetStoreLock =
      mode === 'install' ? await probeLock(join(targetDataDir, 'store.lock')) : false;
    if (!anyInitialHostLock && !initialTargetStoreLock) {
      return {
        alreadyLoaded: false,
        bootedOut: false,
        launchdStillLoaded: false,
        standaloneSignaledPids: [],
        remainingHostLockPaths: [],
        remainingStoreLockPaths: [],
      };
    }
  }

  let checkLaunchdLoaded = alreadyLoaded;
  const launchdFallbackAttempts = bootedOut
    ? LAUNCHD_BOOTED_OUT_GRACE_ATTEMPTS
    : LAUNCHD_BOOTOUT_FAILED_GRACE_ATTEMPTS;
  const attemptedPids = new Set<number>();
  const standaloneSignaledPids = new Set<number>();
  let drainedCleanly = false;

  for (let attempt = 0; attempt < DRAIN_MAX_ATTEMPTS; attempt++) {
    if (checkLaunchdLoaded) {
      const stillLoaded = runCommand('/bin/launchctl', ['print', serviceTarget]).status === 0;
      if (!stillLoaded) {
        checkLaunchdLoaded = false;
      }
    }

    let anyLocked = false;
    for (const dir of drainDataDirs) {
      const hostHeld = await probeLock(join(dir, 'host-app.lock'));
      if (hostHeld) {
        anyLocked = true;
        waitStoreLockDirs.add(dir);
        const candidatePid = await readHostLockPidSafe(dir, uid);
        const isLaunchdPid = initialLaunchdPid !== null && candidatePid === initialLaunchdPid;
        if (
          candidatePid !== null &&
          !attemptedPids.has(candidatePid) &&
          (!isLaunchdPid || attempt >= launchdFallbackAttempts)
        ) {
          attemptedPids.add(candidatePid);
          const signaled = await trySignalVerifiedHostPid(
            dir,
            candidatePid,
            uid,
            probeLock,
            runCommand,
            signalProcess,
          );
          if (signaled && !isLaunchdPid) {
            standaloneSignaledPids.add(candidatePid);
          }
        }
      }
      if (waitStoreLockDirs.has(dir) && (await probeLock(join(dir, 'store.lock')))) {
        anyLocked = true;
      }
    }

    if (!checkLaunchdLoaded && !anyLocked) {
      drainedCleanly = true;
      break;
    }
    await sleepMs(100);
  }

  const remainingHostLockPaths: string[] = [];
  const remainingStoreLockPaths: string[] = [];
  if (!drainedCleanly) {
    if (checkLaunchdLoaded) {
      checkLaunchdLoaded = runCommand('/bin/launchctl', ['print', serviceTarget]).status === 0;
    }
    for (const dir of drainDataDirs) {
      const hostLockPath = join(dir, 'host-app.lock');
      if (await probeLock(hostLockPath)) {
        remainingHostLockPaths.push(hostLockPath);
      }
    }
    const storeCheckDirs =
      mode === 'install' ? new Set([targetDataDir, ...waitStoreLockDirs]) : waitStoreLockDirs;
    for (const dir of storeCheckDirs) {
      const storeLockPath = join(dir, 'store.lock');
      if (await probeLock(storeLockPath)) {
        remainingStoreLockPaths.push(storeLockPath);
      }
    }
  }

  return {
    alreadyLoaded,
    bootedOut,
    launchdStillLoaded: checkLaunchdLoaded,
    standaloneSignaledPids: [...standaloneSignaledPids],
    remainingHostLockPaths,
    remainingStoreLockPaths,
  };
}

export async function isLockFileHeld(lockPath: string): Promise<boolean> {
  if (!isAbsolute(lockPath)) {
    throw new Error('unsafe-lock-path');
  }
  try {
    const st = await lstat(lockPath);
    if (st.isSymbolicLink() || !st.isFile()) {
      throw new Error('unsafe-lock-file');
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      return false;
    }
    throw error;
  }

  const nativeLock = await loadNativeStorageLock();
  const flags = constants.O_RDWR | (constants.O_NOFOLLOW ?? 0);
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    fh = await open(lockPath, flags);
    const st = await fh.stat();
    if (!st.isFile()) {
      throw new Error('unsafe-lock-file');
    }
    const acquired = nativeLock.tryLock(fh.fd);
    if (acquired) {
      nativeLock.unlock(fh.fd);
      return false;
    }
    return true;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      return false;
    }
    throw error;
  } finally {
    await fh?.close().catch(() => {});
  }
}

async function readAdminTokenSafe(dataDir: string): Promise<string | null> {
  let safeRoot: string;
  try {
    safeRoot = await assertExistingSafeDirectory(dataDir, 'darwin');
  } catch {
    return null;
  }
  const tokenPath = join(safeRoot, 'admin.token');
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    const pathStat = await lstat(tokenPath);
    assertSafeFileStat(pathStat, 'darwin');
    if (pathStat.size <= 0 || pathStat.size > 256) return null;

    fh = await open(tokenPath, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
    const openedStat = await fh.stat();
    assertSafeFileStat(openedStat, 'darwin');
    if (openedStat.dev !== pathStat.dev || openedStat.ino !== pathStat.ino) return null;
    const raw = (await fh.readFile('utf8')).trim();
    return /^[A-Za-z0-9_-]{16,128}$/.test(raw) ? raw : null;
  } catch {
    return null;
  } finally {
    await fh?.close().catch(() => {});
  }
}

async function defaultProbeLiveServer(port: number, dataDir: string): Promise<LiveServerProbe> {
  const token = await readAdminTokenSafe(dataDir);
  if (!token) {
    return { reachable: false };
  }
  try {
    const res = await fetch(`http://127.0.0.1:${port}/api/status?permissions=0`, {
      headers: { Authorization: `Bearer ${token}` },
      redirect: 'manual',
      signal: AbortSignal.timeout(1_500),
    });
    if (!res.ok) {
      return { reachable: false };
    }
    const body = (await res.json()) as { status?: { state?: unknown; reason?: unknown } };
    return {
      reachable: true,
      ...(typeof body.status?.state === 'string' ? { state: body.status.state } : {}),
      ...(typeof body.status?.reason === 'string' ? { reason: body.status.reason } : {}),
    };
  } catch {
    return { reachable: false };
  }
}

function parseServicePort(rawPort: string | undefined): number {
  if (rawPort === undefined) return DEFAULT_HTTP_PORT;
  const parsed = Number(rawPort);
  if (!Number.isInteger(parsed) || parsed < 1 || parsed > 65535) {
    throw new Error(`Invalid --port value for LaunchAgent (expected 1..65535): ${rawPort}`);
  }
  return parsed;
}

function resolveServiceDataDir(rawDir: string | undefined, env: NodeJS.ProcessEnv, homeDir: string): string {
  if (rawDir !== undefined) {
    const trimmed = rawDir.trim();
    if (!trimmed) throw new Error('Invalid empty --data-dir value');
    return resolve(trimmed);
  }
  const envOverride = env.COMPUTER_HISTORY_DATA_DIR?.trim();
  if (envOverride) {
    return resolve(envOverride);
  }
  return defaultDataRoot('darwin', env, homeDir);
}

async function assertSafeDirectory(dirPath: string, uid: number): Promise<void> {
  const st = await lstat(dirPath);
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(`unsafe-directory: ${dirPath}`);
  }
  if ((st.mode & 0o022) !== 0) {
    throw new Error(`unsafe-directory-permissions: ${dirPath}`);
  }
  if (typeof st.uid === 'number' && st.uid !== uid) {
    throw new Error(`unsafe-directory-owner: ${dirPath}`);
  }
}

async function ensureSafeLaunchAgentsDir(homeDir: string, uid: number): Promise<string> {
  await assertSafeDirectory(homeDir, uid);
  const libraryDir = join(homeDir, 'Library');
  try {
    await assertSafeDirectory(libraryDir, uid);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      await mkdir(libraryDir, { mode: 0o700 });
      await assertSafeDirectory(libraryDir, uid);
    } else {
      throw error;
    }
  }

  const agentsDir = join(libraryDir, 'LaunchAgents');
  try {
    await assertSafeDirectory(agentsDir, uid);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      await mkdir(agentsDir, { mode: 0o755 });
      await assertSafeDirectory(agentsDir, uid);
    } else {
      throw error;
    }
  }
  return agentsDir;
}

async function verifyInstalledAppBundle(
  appPath: string,
  runCommand: (exe: string, args: readonly string[]) => CommandOutput,
): Promise<string> {
  const contentsDir = join(appPath, 'Contents');
  const macOSDir = join(contentsDir, 'MacOS');
  const hostExe = join(macOSDir, 'ComputerHistoryHost');

  for (const [index, dir] of [appPath, contentsDir, macOSDir].entries()) {
    let dirStat;
    try {
      dirStat = await lstat(dir);
    } catch (error) {
      if (index === 0 && (error as NodeJS.ErrnoException).code === 'ENOENT') {
        throw new Error(
          `ComputerHistoryHost.app not found at ${appPath}. Run "pnpm build:macos-app -- --install" first or pass --app <path>.`,
        );
      }
      throw error;
    }
    if (dirStat.isSymbolicLink() || !dirStat.isDirectory() || (dirStat.mode & 0o022) !== 0) {
      throw new Error(`unsafe-app-bundle: ${dir}`);
    }
  }

  const hostStat = await lstat(hostExe);
  if (hostStat.isSymbolicLink() || !hostStat.isFile() || (hostStat.mode & 0o022) !== 0 || (hostStat.mode & 0o111) === 0) {
    throw new Error(`unsafe-host-executable: ${hostExe}`);
  }

  // Always verify code signature BEFORE executing the host binary.
  const sigCheck = runCommand('/usr/bin/codesign', ['--verify', '--deep', '--strict', appPath]);
  if (sigCheck.status !== 0) {
    throw new Error(`app-codesign-verify-failed: ${sigCheck.stderr.trim() || sigCheck.stdout.trim() || `exit ${sigCheck.status}`}`);
  }

  const layoutCheck = runCommand(hostExe, ['--print-layout']);
  if (layoutCheck.status !== 0) {
    throw new Error(`app-layout-check-failed: ${layoutCheck.stderr.trim() || layoutCheck.stdout.trim() || `exit ${layoutCheck.status}`}`);
  }

  return hostExe;
}

interface ParsedPlistConfig {
  plistInstalled: boolean;
  appPath: string | null;
  port: number | null;
  dataDir: string | null;
  debugTrace: boolean;
}

function parseProgramArgsFromPlist(programArgs: unknown): {
  appPath: string | null;
  port: number | null;
  dataDir: string | null;
  debugTrace: boolean;
} {
  if (!Array.isArray(programArgs) || typeof programArgs[0] !== 'string') {
    return { appPath: null, port: null, dataDir: null, debugTrace: false };
  }
  const hostExe = programArgs[0];
  const exeSuffix = '/Contents/MacOS/ComputerHistoryHost';
  const rawAppPath = hostExe.endsWith(exeSuffix) ? hostExe.slice(0, -exeSuffix.length) : null;
  const appPath = rawAppPath && isAbsolute(rawAppPath) ? rawAppPath : null;
  let port: number | null = null;
  let dataDir: string | null = null;
  let debugTrace = false;

  for (let i = 1; i < programArgs.length; i++) {
    const token = programArgs[i];
    if (token === '--port' && typeof programArgs[i + 1] === 'string') {
      const n = Number(programArgs[i + 1]);
      if (Number.isInteger(n) && n >= 1 && n <= 65535) port = n;
      i += 1;
    } else if (token === '--data-dir' && typeof programArgs[i + 1] === 'string') {
      const candidate = (programArgs[i + 1] as string).trim();
      if (candidate && isAbsolute(candidate)) {
        dataDir = resolve(candidate);
      }
      i += 1;
    } else if (token === '--debug-trace') {
      debugTrace = true;
    }
  }
  return { appPath, port, dataDir, debugTrace };
}

async function readExistingPlistConfig(
  homeDir: string,
  uid: number,
  plistPath: string,
  runCommand: (exe: string, args: readonly string[]) => CommandOutput,
): Promise<ParsedPlistConfig> {
  const empty: ParsedPlistConfig = {
    plistInstalled: false,
    appPath: null,
    port: null,
    dataDir: null,
    debugTrace: false,
  };
  try {
    await assertSafeDirectory(homeDir, uid);
    await assertSafeDirectory(join(homeDir, 'Library'), uid);
    await assertSafeDirectory(join(homeDir, 'Library', 'LaunchAgents'), uid);
    const st = await lstat(plistPath);
    if (
      st.isSymbolicLink() ||
      !st.isFile() ||
      (st.mode & 0o022) !== 0 ||
      st.size <= 0 ||
      st.size > 65_536 ||
      (typeof st.uid === 'number' && st.uid !== uid)
    ) {
      return empty;
    }
    const converted = runCommand('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistPath]);
    if (converted.status !== 0) {
      return empty;
    }
    const parsed = JSON.parse(converted.stdout) as Record<string, unknown>;
    if (parsed.Label !== LAUNCH_AGENT_LABEL) {
      return empty;
    }
    const extracted = parseProgramArgsFromPlist(parsed.ProgramArguments);
    return {
      plistInstalled: true,
      ...extracted,
    };
  } catch {
    return empty;
  }
}

function formatServiceUsage(): string {
  return [
    'Usage:',
    '  computer-history-mcp service install [--app <path>] [--port 43180] [--data-dir <dir>] [--debug-trace] [--no-start] [--json]',
    '  computer-history-mcp service uninstall [--data-dir <dir>] [--json]',
    '  computer-history-mcp service status [--port 43180] [--data-dir <dir>] [--json]',
  ].join('\n');
}

function stripLeadingDoubleDash(args: readonly string[]): string[] {
  return args[0] === '--' ? args.slice(1) : [...args];
}

export async function runMacosServiceCli(argv: string[], runtime: ServiceCliRuntime = {}): Promise<number> {
  const env = runtime.env ?? process.env;
  const stdout = runtime.stdout ?? process.stdout;
  const stderr = runtime.stderr ?? process.stderr;
  const platform = runtime.platform ?? process.platform;
  const headArgs = stripLeadingDoubleDash(argv);
  const subcommand = headArgs[0];
  const subArgs = stripLeadingDoubleDash(headArgs.slice(1));

  if (!subcommand || subcommand === '--help' || subcommand === '-h' || subcommand === 'help') {
    stdout.write(`${formatServiceUsage()}\n`);
    return 0;
  }

  if (platform !== 'darwin') {
    stderr.write(`computer-history-mcp service is only supported on macOS (current platform: ${platform}).\n`);
    return 1;
  }

  const uid = runtime.uid ?? (typeof process.getuid === 'function' ? process.getuid() : 0);
  const homeDir = resolve(runtime.homeDir ?? homedir());
  const runCommand = runtime.runCommand ?? defaultRunCommand;
  const probeLockHeld = runtime.probeLockHeld ?? isLockFileHeld;
  const probeLiveServer = runtime.probeLiveServer ?? defaultProbeLiveServer;
  const signalProcess = runtime.signalProcess ?? defaultSignalProcess;
  const sleepMs = runtime.sleepMs ?? defaultSleepMs;
  const domainTarget = `gui/${uid}`;
  const serviceTarget = `${domainTarget}/${LAUNCH_AGENT_LABEL}`;
  const plistPath = join(homeDir, 'Library', 'LaunchAgents', LAUNCH_AGENT_PLIST_FILENAME);

  if (subcommand === 'install') {
    const { values } = parseArgs({
      args: subArgs,
      options: {
        app: { type: 'string' },
        port: { type: 'string', short: 'p' },
        'data-dir': { type: 'string', short: 'd' },
        'debug-trace': { type: 'boolean', default: false },
        'no-start': { type: 'boolean', default: false },
        json: { type: 'boolean', default: false },
        help: { type: 'boolean', short: 'h', default: false },
      },
      strict: true,
    });

    if (values.help) {
      stdout.write(`${formatServiceUsage()}\n`);
      return 0;
    }

    const port = parseServicePort(values.port);
    const dataDir = resolveServiceDataDir(values['data-dir'], env, homeDir);
    const debugTrace = Boolean(values['debug-trace']);
    const noStart = Boolean(values['no-start']);
    const appPath = values.app ? resolve(values.app) : resolveDefaultAppPath(runtime.cliScriptPath, homeDir);

    let hostExe: string;
    try {
      hostExe = await verifyInstalledAppBundle(appPath, runCommand);
    } catch (error) {
      stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
      return 1;
    }

    if (!noStart) {
      try {
        const storeHeld = await probeLockHeld(join(dataDir, 'store.lock'));
        const hostHeld = await probeLockHeld(join(dataDir, 'host-app.lock'));
        if (storeHeld && !hostHeld) {
          stderr.write(
            `Another computer-history-mcp server currently holds ${join(dataDir, 'store.lock')} (likely a terminal 'serve' session). Stop it first so the LaunchAgent can take over cleanly, or pass --no-start to write the plist only.\n`,
          );
          return 1;
        }
      } catch (error) {
        stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
        return 1;
      }
    }

    const existingPlistConfig = await readExistingPlistConfig(homeDir, uid, plistPath, runCommand);

    const agentsDir = await ensureSafeLaunchAgentsDir(homeDir, uid);
    const targetPlistPath = join(agentsDir, LAUNCH_AGENT_PLIST_FILENAME);
    try {
      const existing = await lstat(targetPlistPath);
      if (
        existing.isSymbolicLink() ||
        !existing.isFile() ||
        (typeof existing.uid === 'number' && existing.uid !== uid)
      ) {
        throw new Error(`unsafe-launch-agent-plist: ${targetPlistPath}`);
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
        throw error;
      }
    }

    const plistXml = renderLaunchAgentPlist({
      hostExecutablePath: hostExe,
      port,
      dataDir,
      debugTrace,
    });
    const tmpPath = join(agentsDir, `.${LAUNCH_AGENT_PLIST_FILENAME}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`);
    let tmpPresent = false;
    let started = false;
    try {
      await writeFile(tmpPath, plistXml, { encoding: 'utf8', mode: 0o644, flag: 'wx' });
      tmpPresent = true;
      await chmod(tmpPath, 0o644);
      const lint = runCommand('/usr/bin/plutil', ['-lint', tmpPath]);
      if (lint.status !== 0) {
        throw new Error(`plist-lint-failed: ${lint.stderr.trim() || lint.stdout.trim()}`);
      }

      if (!noStart) {
        const drainDataDirs = [
          ...new Set([dataDir, ...(existingPlistConfig.dataDir ? [existingPlistConfig.dataDir] : [])]),
        ];
        let drainResult: StopAndDrainResult;
        try {
          drainResult = await stopExistingHostAndDrainLocks({
            serviceTarget,
            drainDataDirs,
            targetDataDir: dataDir,
            existingPlistDataDir: existingPlistConfig.dataDir,
            uid,
            mode: 'install',
            stderr,
            runCommand,
            probeLockHeld,
            signalProcess,
            sleepMs,
          });
        } catch (error) {
          stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
          return 1;
        }

        if (drainResult.launchdStillLoaded) {
          stderr.write(
            `LaunchAgent ${serviceTarget} is still loaded after bootout. Unload it with "launchctl bootout ${serviceTarget}", then re-run service install.\n`,
          );
          return 1;
        }

        if (drainResult.remainingHostLockPaths.length > 0) {
          stderr.write(
            `Another ComputerHistoryHost instance still holds ${drainResult.remainingHostLockPaths[0]} after stopping existing instances. Quit ComputerHistoryHost first, then re-run service install.\n`,
          );
          return 1;
        }

        if (drainResult.remainingStoreLockPaths.length > 0) {
          stderr.write(
            `Another computer-history-mcp worker still holds ${drainResult.remainingStoreLockPaths[0]} after stopping the LaunchAgent. Stop that process first, then re-run service install.\n`,
          );
          return 1;
        }
      }

      // Commit the validated plist only after existing instances and locks have drained so a
      // failed install never leaves behind a stale RunAtLoad plist or forgets existingPlistConfig.dataDir.
      await rename(tmpPath, targetPlistPath);
      tmpPresent = false;
      await chmod(targetPlistPath, 0o644);
    } finally {
      if (tmpPresent) {
        await rm(tmpPath, { force: true }).catch(() => {});
      }
    }

    if (!noStart) {
      runCommand('/bin/launchctl', ['enable', serviceTarget]);

      const bootstrap = runCommand('/bin/launchctl', ['bootstrap', domainTarget, targetPlistPath]);
      if (bootstrap.status !== 0) {
        stderr.write(
          `launchctl bootstrap failed (${bootstrap.status}): ${bootstrap.stderr.trim() || bootstrap.stdout.trim()}\n`,
        );
        return 1;
      }

      // Omit `-k` because RunAtLoad=true already starts the job during bootstrap;
      // plain `kickstart` ensures it is running without killing the freshly spawned PID.
      const kickstart = runCommand('/bin/launchctl', ['kickstart', serviceTarget]);
      if (kickstart.status !== 0) {
        stderr.write(
          `launchctl kickstart failed (${kickstart.status}): ${kickstart.stderr.trim() || kickstart.stdout.trim()}\n`,
        );
        return 1;
      }
      started = true;
    }

    const result = {
      ok: true,
      action: 'install',
      label: LAUNCH_AGENT_LABEL,
      domainTarget,
      plistPath: targetPlistPath,
      appPath,
      port,
      dataDir,
      debugTrace,
      started,
    };
    if (values.json) {
      stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    } else {
      stdout.write(
        [
          `Installed LaunchAgent: ${targetPlistPath}`,
          `Host App: ${appPath}`,
          `Endpoint: http://127.0.0.1:${port}/ (MCP: http://127.0.0.1:${port}/mcp)`,
          `Data Dir: ${dataDir}`,
          `Started: ${started ? 'yes' : 'no (--no-start)'}`,
        ].join('\n') + '\n',
      );
    }
    return 0;
  }

  if (subcommand === 'uninstall') {
    const { values } = parseArgs({
      args: subArgs,
      options: {
        'data-dir': { type: 'string', short: 'd' },
        json: { type: 'boolean', default: false },
        help: { type: 'boolean', short: 'h', default: false },
      },
      strict: true,
    });

    if (values.help) {
      stdout.write(`${formatServiceUsage()}\n`);
      return 0;
    }

    const existingPlistConfig = await readExistingPlistConfig(homeDir, uid, plistPath, runCommand);
    const dataDir =
      values['data-dir'] !== undefined
        ? resolveServiceDataDir(values['data-dir'], env, homeDir)
        : (existingPlistConfig.dataDir ?? resolveServiceDataDir(undefined, env, homeDir));
    const drainDataDirs = [...new Set([dataDir, ...(existingPlistConfig.dataDir ? [existingPlistConfig.dataDir] : [])])];
    const drainResult = await stopExistingHostAndDrainLocks({
      serviceTarget,
      drainDataDirs,
      targetDataDir: dataDir,
      existingPlistDataDir: existingPlistConfig.dataDir,
      uid,
      mode: 'uninstall',
      stderr,
      runCommand,
      probeLockHeld,
      signalProcess,
      sleepMs,
    });
    const bootedOut = drainResult.bootedOut;
    const stoppedStandaloneHost =
      drainResult.standaloneSignaledPids.length > 0 && drainResult.remainingHostLockPaths.length === 0;
    if (drainResult.remainingHostLockPaths.length > 0) {
      stderr.write(
        `Warning: ComputerHistoryHost still holds ${drainResult.remainingHostLockPaths[0]} after stop attempt. Quit ComputerHistoryHost manually if it remains running.\n`,
      );
    }

    let removedPlist = false;
    try {
      await assertSafeDirectory(homeDir, uid);
      const libraryDir = join(homeDir, 'Library');
      const agentsDir = join(libraryDir, 'LaunchAgents');
      await assertSafeDirectory(libraryDir, uid);
      await assertSafeDirectory(agentsDir, uid);
      const st = await lstat(plistPath);
      if (st.isSymbolicLink() || !st.isFile() || (typeof st.uid === 'number' && st.uid !== uid)) {
        throw new Error(`unsafe-launch-agent-plist: ${plistPath}`);
      }
      await unlink(plistPath);
      removedPlist = true;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
        throw error;
      }
    }

    const result = {
      ok: true,
      action: 'uninstall',
      label: LAUNCH_AGENT_LABEL,
      plistPath,
      bootedOut,
      stoppedStandaloneHost,
      removedPlist,
    };
    if (values.json) {
      stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    } else {
      const stoppedLabel = bootedOut
        ? 'yes'
        : stoppedStandaloneHost
          ? 'yes (standalone host)'
          : 'no (not loaded)';
      stdout.write(
        [
          `LaunchAgent uninstalled (${LAUNCH_AGENT_LABEL}).`,
          `Stopped running job: ${stoppedLabel}`,
          `Removed plist: ${removedPlist ? plistPath : 'none (not present)'}`,
        ].join('\n') + '\n',
      );
    }
    return 0;
  }

  if (subcommand === 'status') {
    const { values } = parseArgs({
      args: subArgs,
      options: {
        port: { type: 'string', short: 'p' },
        'data-dir': { type: 'string', short: 'd' },
        json: { type: 'boolean', default: false },
        help: { type: 'boolean', short: 'h', default: false },
      },
      strict: true,
    });

    if (values.help) {
      stdout.write(`${formatServiceUsage()}\n`);
      return 0;
    }

    const existingPlistConfig = await readExistingPlistConfig(homeDir, uid, plistPath, runCommand);
    const {
      plistInstalled,
      appPath: configuredAppPath,
      port: configuredPort,
      dataDir: configuredDataDir,
      debugTrace: configuredDebugTrace,
    } = existingPlistConfig;

    const port =
      values.port !== undefined
        ? parseServicePort(values.port)
        : (configuredPort ?? DEFAULT_HTTP_PORT);
    const dataDir =
      values['data-dir'] !== undefined
        ? resolveServiceDataDir(values['data-dir'], env, homeDir)
        : (configuredDataDir ?? resolveServiceDataDir(undefined, env, homeDir));
    const appPath = configuredAppPath ?? resolveDefaultAppPath(runtime.cliScriptPath, homeDir);

    let appInstalled = false;
    try {
      const hostExe = join(appPath, 'Contents', 'MacOS', 'ComputerHistoryHost');
      const st = await lstat(hostExe);
      appInstalled = !st.isSymbolicLink() && st.isFile() && (st.mode & 0o111) !== 0;
    } catch {
      appInstalled = false;
    }

    const printRes = runCommand('/bin/launchctl', ['print', serviceTarget]);
    const launchdLoaded = printRes.status === 0;
    const launchdInfo = launchdLoaded ? parseLaunchctlPrintOutput(printRes.stdout) : { pid: null, state: null };

    const hostLockHeld = await probeLockHeld(join(dataDir, 'host-app.lock'));
    const storeLockHeld = await probeLockHeld(join(dataDir, 'store.lock'));
    const persisted = await readCaptureState(dataDir, { platform: 'darwin' });
    const liveServer = await probeLiveServer(port, dataDir);

    const status = {
      label: LAUNCH_AGENT_LABEL,
      domainTarget,
      plistPath,
      plistInstalled,
      appPath,
      appInstalled,
      port,
      dataDir,
      debugTrace: configuredDebugTrace,
      launchdLoaded,
      launchdPid: launchdInfo.pid,
      launchdState: launchdInfo.state,
      hostLockHeld,
      storeLockHeld,
      persistedCaptureState: persisted
        ? {
            desiredState: persisted.desiredState,
            hasSavedScope: persisted.scope !== null,
            updatedAtMs: persisted.updatedAtMs,
          }
        : null,
      serverReachable: liveServer.reachable,
      ...(liveServer.state !== undefined ? { serviceState: liveServer.state } : {}),
      ...(liveServer.reason !== undefined ? { serviceReason: liveServer.reason } : {}),
    };

    if (values.json) {
      stdout.write(`${JSON.stringify(status, null, 2)}\n`);
    } else {
      stdout.write(
        [
          `LaunchAgent (${LAUNCH_AGENT_LABEL}): ${plistInstalled ? 'installed' : 'not installed'} (${plistPath})`,
          `Host App: ${appInstalled ? 'present' : 'missing'} (${appPath})`,
          `launchd (${serviceTarget}): ${launchdLoaded ? `loaded${launchdInfo.pid ? ` (pid ${launchdInfo.pid})` : ''}` : 'not loaded'}`,
          `Locks: host-app.lock=${hostLockHeld ? 'held' : 'free'}, store.lock=${storeLockHeld ? 'held' : 'free'}`,
          `Saved Capture State: ${persisted ? `${persisted.desiredState} (savedScope=${persisted.scope ? 'yes' : 'no'})` : 'none'}`,
          `Loopback Server (127.0.0.1:${port}): ${liveServer.reachable ? `reachable (state=${liveServer.state ?? 'unknown'}${liveServer.reason ? `, reason=${liveServer.reason}` : ''})` : 'unreachable'}`,
        ].join('\n') + '\n',
      );
    }
    return 0;
  }

  stderr.write(`Unknown service subcommand: ${subcommand}\n\n${formatServiceUsage()}\n`);
  return 1;
}
