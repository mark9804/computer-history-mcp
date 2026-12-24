#!/usr/bin/env node
import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { constants, realpathSync } from 'node:fs';
import { chmod, lstat, mkdir, open, rename, rm, unlink, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import type { Readable, Writable } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import type { HistoryServiceContract, NormalizedCaptureStartOptions } from '../shared/api-types.ts';
import { validateCaptureStartOptions } from '../shared/app-policy.ts';
import { markCaptureStateStoppedIfRunning, readCaptureState } from '../host/service/capture-state.ts';
import { createHistoryService } from '../host/service/history-service.ts';
import { defaultDataRoot } from '../storage/platform-paths.ts';
import { DEFAULT_HTTP_HOST, DEFAULT_HTTP_PORT, startHttpServer } from './http-server.ts';
import type { RunningHttpServer } from './http-server.ts';
import { runMacosServiceCli } from './macos-service.ts';
import { MCP_SERVER_INFO } from './mcp-handler.ts';
import { DEFAULT_STDIO_MCP_URL, runStdioProxy } from './stdio-proxy.ts';

const CLI_SCRIPT_PATH = fileURLToPath(import.meta.url);
const PKG_ROOT = resolve(dirname(CLI_SCRIPT_PATH), '..', '..');

export const RESTART_EXIT_CODE = 75;
export const RESTART_RESUME_FILENAME = 'restart-resume.json';
export const RESTART_RESUME_TTL_MS = 30_000;

export interface ServeResolvedConfig {
  dataDir: string;
  port: number;
  host: string;
  debugTrace: boolean;
  pkgRoot: string;
}

export interface CliRuntimeOptions {
  env?: NodeJS.ProcessEnv;
  stdin?: Readable;
  stdout?: Writable;
  stderr?: Writable;
  signal?: AbortSignal;
  createService?: (config: ServeResolvedConfig) => HistoryServiceContract | Promise<HistoryServiceContract>;
}

export function resolveDefaultDataDir(
  platform: NodeJS.Platform = process.platform,
  env: NodeJS.ProcessEnv = process.env,
  home: string = homedir(),
): string {
  const override = env.COMPUTER_HISTORY_DATA_DIR?.trim();
  if (override) {
    return resolve(override);
  }
  return defaultDataRoot(platform, env, home);
}

function formatUsage(): string {
  return [
    `${MCP_SERVER_INFO.name} v${MCP_SERVER_INFO.version}`,
    '',
    'Usage:',
    '  computer-history-mcp serve [--port 43180] [--data-dir <dir>] [--debug-trace] [--no-supervisor]',
    '  computer-history-mcp stdio [--url http://127.0.0.1:43180/mcp]',
    '  computer-history-mcp service <install|uninstall|status> [options]   (macOS LaunchAgent)',
    '',
    'Environment:',
    '  COMPUTER_HISTORY_DATA_DIR   Default data directory override for serve',
    '  COMPUTER_HISTORY_TOKEN      Client lease bearer token for stdio',
    '  COMPUTER_HISTORY_URL        Target MCP HTTP endpoint for stdio',
  ].join('\n');
}

function createDefaultHistoryService(
  config: ServeResolvedConfig,
  env: NodeJS.ProcessEnv = process.env,
): HistoryServiceContract {
  const exeSuffix = process.platform === 'win32' ? '.exe' : '';
  const rawBinDir = env.COMPUTER_HISTORY_NATIVE_BIN_DIR?.trim();
  const nativeBinDir = rawBinDir ? resolve(rawBinDir) : join(config.pkgRoot, 'native-bin');
  const collectorPath = join(nativeBinDir, `computer-history-collector${exeSuffix}`);
  const keyStorePath = join(nativeBinDir, `computer-history-key-store${exeSuffix}`);

  return createHistoryService({
    dataRoot: config.dataDir,
    collectorPath,
    keyStorePath,
    debugTrace: config.debugTrace,
  });
}

function parsePort(rawPort: string | undefined): number {
  if (rawPort === undefined) {
    return DEFAULT_HTTP_PORT;
  }
  const parsed = Number(rawPort);
  if (!Number.isInteger(parsed) || parsed < 0 || parsed > 65535) {
    throw new Error(`Invalid --port value: ${rawPort}`);
  }
  return parsed;
}

export async function writeRestartResume(
  dataDir: string,
  activeScope: NormalizedCaptureStartOptions,
  nowMs: number = Date.now(),
): Promise<void> {
  const dir = resolve(dataDir);
  try {
    const dirInfo = await lstat(dir);
    if (dirInfo.isSymbolicLink() || !dirInfo.isDirectory()) {
      throw new Error('unsafe-restart-resume-dir');
    }
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw err;
    }
    await mkdir(dir, { recursive: true, mode: 0o700 });
  }
  if (process.platform !== 'win32') {
    await chmod(dir, 0o700);
  }

  const targetPath = join(dir, RESTART_RESUME_FILENAME);
  try {
    const existing = await lstat(targetPath);
    if (existing.isSymbolicLink() || !existing.isFile()) {
      throw new Error('unsafe-restart-resume-file');
    }
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw err;
    }
  }

  const normalized = validateCaptureStartOptions(activeScope);
  const payload = JSON.stringify({
    activeScope: normalized,
    expiresAtMs: nowMs + RESTART_RESUME_TTL_MS,
  });

  const tmpPath = `${targetPath}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`;
  try {
    await writeFile(tmpPath, `${payload}\n`, { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    if (process.platform !== 'win32') {
      await chmod(tmpPath, 0o600);
    }
    await rename(tmpPath, targetPath);
    if (process.platform !== 'win32') {
      await chmod(targetPath, 0o600);
    }
  } catch (err) {
    await rm(tmpPath, { force: true }).catch(() => {});
    throw err;
  }
}

export async function consumeRestartResume(
  dataDir: string,
  nowMs: number = Date.now(),
): Promise<NormalizedCaptureStartOptions | null> {
  const resumePath = join(resolve(dataDir), RESTART_RESUME_FILENAME);
  try {
    const info = await lstat(resumePath);
    if (info.isSymbolicLink() || !info.isFile()) {
      return null;
    }
  } catch {
    return null;
  }

  const openFlags = constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0);
  let raw: string | null = null;
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    fh = await open(resumePath, openFlags);
    const info = await fh.stat();
    if (info.isFile()) {
      raw = await fh.readFile('utf8');
    }
  } catch {
    return null;
  } finally {
    if (fh) {
      await fh.close().catch(() => {});
      // Always unlink immediately so one-shot handoff never persists across reboots.
      await unlink(resumePath).catch(() => {});
    }
  }

  if (raw === null) {
    return null;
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
  if (typeof rec.expiresAtMs !== 'number' || !Number.isFinite(rec.expiresAtMs) || rec.expiresAtMs <= nowMs) {
    return null;
  }

  try {
    return validateCaptureStartOptions(rec.activeScope);
  } catch {
    return null;
  }
}

async function runServeSupervisor(
  serveArgs: string[],
  env: NodeJS.ProcessEnv,
  stderr: Writable,
  signal?: AbortSignal,
): Promise<number> {
  const childArgs = [...process.execArgv, CLI_SCRIPT_PATH, 'serve', '--worker', ...serveArgs];
  let shuttingDown = false;
  let currentChild: ChildProcess | null = null;
  let killFallbackTimer: ReturnType<typeof setTimeout> | null = null;

  const clearKillFallback = () => {
    if (killFallbackTimer) {
      clearTimeout(killFallbackTimer);
      killFallbackTimer = null;
    }
  };

  const forwardSignal = (sig: NodeJS.Signals) => {
    shuttingDown = true;
    const child = currentChild;
    if (!child || child.exitCode !== null || child.signalCode !== null) {
      return;
    }
    if (process.platform === 'win32') {
      let sent = false;
      if (child.connected) {
        try {
          sent = child.send('shutdown', (err) => {
            if (err && child.exitCode === null && child.signalCode === null) {
              try {
                child.kill(sig);
              } catch {
                // Child already exited.
              }
            }
          });
        } catch {
          sent = false;
        }
      }
      if (sent) {
        clearKillFallback();
        killFallbackTimer = setTimeout(() => {
          killFallbackTimer = null;
          if (child.exitCode === null && child.signalCode === null) {
            try {
              child.kill(sig);
            } catch {
              // Child already exited.
            }
          }
        }, 5_000);
        killFallbackTimer.unref();
        return;
      }
    }
    try {
      child.kill(sig);
    } catch {
      // Child already exited.
    }
  };
  const onSigInt = () => forwardSignal('SIGINT');
  const onSigTerm = () => forwardSignal('SIGTERM');
  const onAbort = () => forwardSignal('SIGTERM');

  process.on('SIGINT', onSigInt);
  process.on('SIGTERM', onSigTerm);
  if (signal) {
    if (signal.aborted) {
      shuttingDown = true;
    } else {
      signal.addEventListener('abort', onAbort, { once: true });
    }
  }

  try {
    while (!shuttingDown) {
      const child = spawn(process.execPath, childArgs, {
        stdio: ['inherit', 'inherit', 'inherit', 'ipc'],
        env,
      });
      currentChild = child;

      const result = await new Promise<{ code: number | null; sig: NodeJS.Signals | null; err?: Error }>(
        (resolveExit) => {
          child.once('error', (err) => resolveExit({ code: 1, sig: null, err }));
          child.once('exit', (code, sig) => resolveExit({ code, sig }));
        },
      );
      clearKillFallback();
      currentChild = null;

      if (result.err) {
        stderr.write(`computer-history-mcp supervisor failed to spawn worker: ${result.err.message}\n`);
        return 1;
      }

      if (shuttingDown) {
        return 0;
      }

      if (result.code === RESTART_EXIT_CODE) {
        continue;
      }

      return result.code ?? 0;
    }
    return 0;
  } finally {
    clearKillFallback();
    process.off('SIGINT', onSigInt);
    process.off('SIGTERM', onSigTerm);
    signal?.removeEventListener('abort', onAbort);
  }
}

function stripLeadingDoubleDash(args: readonly string[]): string[] {
  return args[0] === '--' ? args.slice(1) : [...args];
}

export async function runCli(argv: string[], runtime: CliRuntimeOptions = {}): Promise<number> {
  const env = runtime.env ?? process.env;
  const stdout = runtime.stdout ?? process.stdout;
  const stderr = runtime.stderr ?? process.stderr;
  const stdin = runtime.stdin ?? process.stdin;

  const headArgs = stripLeadingDoubleDash(argv);
  const first = headArgs[0];
  if (!first || first === '--help' || first === '-h' || first === 'help') {
    stdout.write(`${formatUsage()}\n`);
    return 0;
  }
  if (first === '--version' || first === '-v') {
    stdout.write(`${MCP_SERVER_INFO.version}\n`);
    return 0;
  }

  const subArgs = stripLeadingDoubleDash(headArgs.slice(1));

  if (first === 'serve') {
    const { values } = parseArgs({
      args: subArgs,
      options: {
        port: { type: 'string', short: 'p' },
        'data-dir': { type: 'string', short: 'd' },
        'debug-trace': { type: 'boolean', default: false },
        worker: { type: 'boolean', default: false },
        'no-supervisor': { type: 'boolean', default: false },
        help: { type: 'boolean', short: 'h', default: false },
      },
      strict: true,
    });

    if (values.help) {
      stdout.write(`${formatUsage()}\n`);
      return 0;
    }

    const port = parsePort(values.port);
    const dataDir = values['data-dir'] ? resolve(values['data-dir']) : resolveDefaultDataDir(process.platform, env);
    const debugTrace = Boolean(values['debug-trace']);
    const isWorker = Boolean(values.worker);
    const noSupervisor = Boolean(values['no-supervisor']);

    // Default `serve` runs under a lightweight supervisor that respawns on RESTART_EXIT_CODE (75).
    if (!isWorker && !noSupervisor && runtime.createService === undefined) {
      return runServeSupervisor(subArgs, env, stderr, runtime.signal);
    }

    const resolvedConfig: ServeResolvedConfig = {
      dataDir,
      port,
      host: DEFAULT_HTTP_HOST,
      debugTrace,
      pkgRoot: PKG_ROOT,
    };

    const hasIpcChannel = isWorker && typeof process.send === 'function';
    const watchParentLifeline = env.COMPUTER_HISTORY_PARENT_LIFELINE === '1';
    let exitCode = 0;
    let stopping = false;
    let parentShutdownRequested = false;
    let resolveStop!: () => void;
    const stopPromise = new Promise<void>((resolveDone) => {
      resolveStop = resolveDone;
    });
    let running: RunningHttpServer | null = null;
    let createdService: HistoryServiceContract | null = null;
    let startupTask: Promise<void> | null = null;
    let closingStarted = false;

    const cleanupListeners = () => {
      process.off('SIGINT', onSignal);
      process.off('SIGTERM', onSignal);
      if (hasIpcChannel) {
        process.off('message', onParentMessage);
        process.off('disconnect', onParentDisconnect);
      }
      if (watchParentLifeline) {
        stdin.off('end', onParentDisconnect);
        stdin.off('close', onParentDisconnect);
        stdin.off('error', onParentDisconnect);
        stdin.pause();
      }
      runtime.signal?.removeEventListener('abort', onAbort);
    };

    const closeActiveResources = () => {
      if (closingStarted) return;
      closingStarted = true;
      const closeOp = running
        ? running.close()
        : createdService
          ? createdService.close()
          : Promise.resolve();
      void closeOp.catch(() => {}).finally(() => resolveStop());
    };

    const shutdown = (code: number) => {
      if (stopping) return;
      stopping = true;
      exitCode = code;
      cleanupListeners();
      // If startHttpServer() is already done, close immediately; otherwise the startup path closes right after await.
      if (running) {
        closeActiveResources();
      }
    };
    const onSignal = () => {
      stdout.write('\nShutting down computer-history-mcp...\n');
      shutdown(0);
    };
    const onAbort = () => {
      shutdown(0);
    };
    const onParentMessage = (msg: unknown) => {
      if (msg === 'shutdown') {
        parentShutdownRequested = true;
        shutdown(0);
      }
    };
    const onParentDisconnect = () => {
      parentShutdownRequested = true;
      shutdown(0);
    };

    try {
      if (hasIpcChannel) {
        process.on('message', onParentMessage);
        process.on('disconnect', onParentDisconnect);
        if (!process.connected) {
          parentShutdownRequested = true;
        }
      }
      if (watchParentLifeline) {
        stdin.on('end', onParentDisconnect);
        stdin.on('close', onParentDisconnect);
        stdin.on('error', onParentDisconnect);
        stdin.resume();
        (stdin as { unref?: () => void }).unref?.();
        if (stdin.readableEnded || stdin.destroyed) {
          parentShutdownRequested = true;
        }
      }

      if (runtime.signal) {
        if (runtime.signal.aborted) {
          shutdown(0);
        } else {
          runtime.signal.addEventListener('abort', onAbort, { once: true });
        }
      }
      if (!stopping) {
        process.on('SIGINT', onSignal);
        process.on('SIGTERM', onSignal);
      }

      if (stopping || parentShutdownRequested) {
        return exitCode;
      }

      const service = runtime.createService
        ? await runtime.createService(resolvedConfig)
        : createDefaultHistoryService(resolvedConfig, env);
      createdService = service;

      if (stopping || parentShutdownRequested || (hasIpcChannel && !process.connected)) {
        closeActiveResources();
        await stopPromise;
        return exitCode;
      }

      const onRequestServerRestart = isWorker
        ? async (): Promise<void> => {
            const current = await service.status();
            if (current.state === 'running' && current.activeScope) {
              try {
                await writeRestartResume(dataDir, current.activeScope);
              } catch (err) {
                const msg = err instanceof Error ? err.message : String(err);
                stderr.write(`computer-history-mcp warning: failed to write restart-resume state: ${msg}\n`);
              }
            } else {
              // Fail closed on Invariant 4: never respawn via exit 75 if fencing a non-running capture-state.json fails.
              try {
                await markCaptureStateStoppedIfRunning(dataDir, current.activeScope);
              } catch (err) {
                const msg = err instanceof Error ? err.message : String(err);
                stderr.write(`computer-history-mcp error: failed to fence capture-state.json before server reload; aborting restart: ${msg}\n`);
                throw err;
              }
            }
            stdout.write('\nRestarting computer-history-mcp worker...\n');
            shutdown(RESTART_EXIT_CODE);
          }
        : undefined;

      // Read handoff/persisted state BEFORE opening the HTTP listener and initiate startup restoration
      // synchronously so controlEpoch and exclusive() ordering are locked before any HTTP request can arrive.
      const resumedScope = await consumeRestartResume(dataDir);
      const persistedState = resumedScope ? null : await readCaptureState(dataDir);

      if (stopping || parentShutdownRequested || (hasIpcChannel && !process.connected)) {
        closeActiveResources();
        await stopPromise;
        return exitCode;
      }

      if (resumedScope) {
        startupTask = service.start(resumedScope).then(
          () => {},
          (err) => {
            const msg = err instanceof Error ? err.message : String(err);
            stderr.write(`computer-history-mcp warning: failed to resume capture after restart: ${msg}\n`);
          },
        );
      } else if (persistedState?.desiredState === 'running' && persistedState.scope) {
        startupTask = service.start(persistedState.scope).then(
          () => {},
          (err) => {
            const msg = err instanceof Error ? err.message : String(err);
            stderr.write(`computer-history-mcp warning: failed to auto-resume capture on startup: ${msg}\n`);
          },
        );
      } else if (service.openExistingStoreIfPresent) {
        startupTask = service.openExistingStoreIfPresent().then(
          () => {},
          (err) => {
            const msg = err instanceof Error ? err.message : String(err);
            stderr.write(`computer-history-mcp warning: failed to open existing store on startup: ${msg}\n`);
          },
        );
      }

      running = await startHttpServer({
        dataDir,
        host: DEFAULT_HTTP_HOST,
        port,
        pkgRoot: PKG_ROOT,
        webDistDir: join(PKG_ROOT, 'dist', 'web'),
        service,
        ...(onRequestServerRestart ? { onRequestServerRestart } : {}),
      });

      if (stopping || parentShutdownRequested || (hasIpcChannel && !process.connected)) {
        closeActiveResources();
        if (startupTask) {
          await startupTask;
        }
        await stopPromise;
        return exitCode;
      }

      if (startupTask) {
        await startupTask;
      }

      if (stopping || parentShutdownRequested || (hasIpcChannel && !process.connected)) {
        closeActiveResources();
      } else {
        stdout.write(
          [
            `${MCP_SERVER_INFO.name} v${MCP_SERVER_INFO.version} listening on ${running.baseUrl}`,
            `Data Dir: ${dataDir}`,
            `Web UI: ${running.baseUrl}/#token=${running.adminToken}`,
            `MCP HTTP: ${running.mcpUrl}`,
          ].join('\n') + '\n',
        );
      }

      await stopPromise;
      return exitCode;
    } catch (err) {
      stopping = true;
      closeActiveResources();
      if (startupTask) {
        await startupTask;
      }
      await stopPromise;
      throw err;
    } finally {
      cleanupListeners();
      if (hasIpcChannel && process.connected) {
        try {
          process.disconnect();
        } catch {
          // IPC channel already closed.
        }
      }
    }
  }

  if (first === 'stdio') {
    const { values } = parseArgs({
      args: subArgs,
      options: {
        url: { type: 'string', short: 'u' },
        help: { type: 'boolean', short: 'h', default: false },
      },
      strict: true,
    });

    if (values.help) {
      stdout.write(`${formatUsage()}\n`);
      return 0;
    }

    await runStdioProxy({
      url: values.url ?? env.COMPUTER_HISTORY_URL ?? DEFAULT_STDIO_MCP_URL,
      env,
      input: stdin,
      output: stdout,
      errorOutput: stderr,
    });
    return 0;
  }

  if (first === 'service') {
    return runMacosServiceCli(subArgs, {
      env,
      stdout,
      stderr,
      cliScriptPath: CLI_SCRIPT_PATH,
    });
  }

  stderr.write(`Unknown command: ${first}\n\n${formatUsage()}\n`);
  return 1;
}

function isDirectEntrypoint(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(entry) === realpathSync(CLI_SCRIPT_PATH);
  } catch {
    return resolve(entry) === resolve(CLI_SCRIPT_PATH);
  }
}

if (isDirectEntrypoint()) {
  runCli(process.argv.slice(2)).then(
    (code) => {
      if (code === RESTART_EXIT_CODE) {
        process.exit(code);
      }
      if (code !== 0) {
        process.exitCode = code;
      }
    },
    (err) => {
      const msg = err instanceof Error ? err.message : String(err);
      process.stderr.write(`computer-history-mcp error: ${msg}\n`);
      process.exitCode = 1;
    },
  );
}
