import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmod, lstat, mkdir, mkdtemp, realpath, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer as createNetServer } from 'node:net';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import test from 'node:test';
import type { TestContext } from 'node:test';
import {
  CAPTURE_STATE_FILENAME,
  markCaptureStateStoppedIfRunning,
  readCaptureState,
  writeCaptureState,
} from '../../src/host/service/capture-state.ts';
import { createHistoryService } from '../../src/host/service/history-service.ts';
import { validateCaptureStartOptions } from '../../src/shared/app-policy.ts';
import { encodeFrame, FrameDecoder } from '../../src/shared/protocol/validate.ts';
import type { ManagedProcess, SpawnManaged } from '../../src/host/collectors/process.ts';
import type { WireMessage } from '../../src/shared/protocol/generated.ts';
import { MemoryKeyProvider } from '../../src/storage/key-provider.ts';
import { RESTART_EXIT_CODE, RESTART_RESUME_FILENAME, runCli } from '../../src/server/cli.ts';
import {
  LAUNCH_AGENT_LABEL,
  LAUNCH_AGENT_PLIST_FILENAME,
  parseLaunchctlPrintOutput,
  renderLaunchAgentPlist,
  resolveDefaultAppPath,
  runMacosServiceCli,
} from '../../src/server/macos-service.ts';
import type { CommandOutput } from '../../src/server/macos-service.ts';

async function makeTempDir(t: TestContext, prefix: string): Promise<string> {
  const base = await realpath(tmpdir());
  const dir = await mkdtemp(join(base, prefix));
  if (process.platform !== 'win32') {
    await chmod(dir, 0o700);
  }
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

function createFakeCollectorSpawn(options: { pauseAfterStartReason?: string } = {}): SpawnManaged {
  return (spec) => {
    const argv = spec.argv;
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const stdin = new PassThrough();
    const decoder = new FrameDecoder();

    let exited = false;
    let resolveDone!: (res: { exitCode: number | null; signal: NodeJS.Signals | null }) => void;
    const done = new Promise<{ exitCode: number | null; signal: NodeJS.Signals | null }>((resolve) => {
      resolveDone = resolve;
    });

    const finish = (code: number) => {
      if (exited) return;
      exited = true;
      stdout.end();
      stderr.end();
      resolveDone({ exitCode: code, signal: null });
    };

    if (argv.includes('--permissions')) {
      setImmediate(() => {
        stdout.write(
          JSON.stringify({
            accessibility: 'granted',
            inputMonitoring: 'granted',
            screenRecording: 'granted',
            desktopStatus: 'unlocked',
            desktopReason: 'ready',
          }) + '\n',
        );
        finish(0);
      });
    } else {
      const instanceIdx = argv.indexOf('--instance-id');
      const instanceId = instanceIdx >= 0 ? (argv[instanceIdx + 1] ?? 'inst-1') : 'inst-1';
      const ownerIdx = argv.indexOf('--owner-id');
      const ownerId = ownerIdx >= 0 ? (argv[ownerIdx + 1] ?? 'owner-1') : 'owner-1';
      let revision = 1;
      let epoch = 1;
      const send = (msg: WireMessage) => {
        if (!exited) stdout.write(encodeFrame(msg));
      };
      const stamp = () => ({
        captureEpoch: epoch,
        focusGeneration: epoch,
        foregroundGeneration: 1,
        policyRevision: revision,
      });

      queueMicrotask(() => {
        send({
          protocolVersion: 1,
          type: 'hello',
          instanceId,
          capabilities: [
            { name: 'text.snapshot', support: 'supported', direction: 'observe', scope: 'app-local', reason: '' },
            { name: 'input.activity', support: 'supported', direction: 'observe', scope: 'authorized-desktop', reason: '' },
            { name: 'text.visible-range', support: 'supported', direction: 'observe', scope: 'app-local', reason: '' },
            ...(
              ['ax.enablement', 'text.marker', 'surface.snapshot', 'selection.snapshot', 'input.text', 'menu.action', 'field.denylist'] as const
            ).map((name) => ({
              name,
              support: 'supported' as const,
              direction: 'observe' as const,
              scope: 'app-local' as const,
              reason: '',
            })),
          ],
          maxFrameBytes: 65536,
        });
      });

      stdin.on('data', (chunk: Buffer) => {
        for (const msg of decoder.push(chunk)) {
          if (msg.type === 'configure') {
            revision = msg.policyRevision;
            send({
              protocolVersion: 1,
              type: 'configured',
              requestId: msg.requestId,
              ownerId,
              instanceId,
              policyRevision: revision,
            });
          } else if (msg.type === 'control') {
            if (msg.command !== 'heartbeat') epoch++;
            if (msg.command === 'start') {
              send({
                protocolVersion: 1,
                type: 'state',
                requestId: msg.requestId,
                instanceId,
                state: 'running',
                stamp: stamp(),
                reason: '',
              });
              if (options.pauseAfterStartReason) {
                setImmediate(() => {
                  epoch++;
                  send({
                    protocolVersion: 1,
                    type: 'state',
                    requestId: 'async-fault-1',
                    instanceId,
                    state: 'paused',
                    stamp: stamp(),
                    reason: options.pauseAfterStartReason!,
                  });
                });
              }
            } else if (msg.command === 'pause') {
              send({
                protocolVersion: 1,
                type: 'state',
                requestId: msg.requestId,
                instanceId,
                state: 'paused',
                stamp: stamp(),
                reason: 'user-paused',
              });
            } else if (msg.command === 'stop') {
              send({
                protocolVersion: 1,
                type: 'state',
                requestId: msg.requestId,
                instanceId,
                state: 'stopped',
                stamp: stamp(),
                reason: 'stopped',
              });
              setImmediate(() => finish(0));
            }
          }
        }
      });
    }

    const proc: ManagedProcess = {
      stdin,
      stdout,
      stderr,
      done,
      terminate() {
        finish(0);
      },
      async waitForExit() {
        await done;
        return true;
      },
    };
    return proc;
  };
}

async function createFakeSignedBinaryDir(t: TestContext): Promise<string> {
  const { createHash } = await import('node:crypto');
  const dir = await makeTempDir(t, 'ch-fake-bin-');
  const suffix = process.platform === 'win32' ? '.exe' : '';
  const collectorName = `computer-history-collector${suffix}`;
  const collectorPath = join(dir, collectorName);
  const bytes = Buffer.from('synthetic-collector-binary\n');
  await writeFile(collectorPath, bytes, { mode: 0o700 });
  const hash = createHash('sha256').update(bytes).digest('hex');
  await writeFile(
    join(dir, 'manifest.json'),
    JSON.stringify({
      version: 1,
      platform: process.platform,
      arch: process.arch,
      files: {
        [collectorName]: { sha256: hash },
      },
    }),
    { mode: 0o600 },
  );
  return collectorPath;
}

async function waitForBanner(stream: PassThrough): Promise<{ baseUrl: string; adminToken: string }> {
  return new Promise((resolveBanner, rejectBanner) => {
    let buffer = '';
    const timer = setTimeout(() => rejectBanner(new Error(`Banner timed out: ${buffer}`)), 10_000);
    const onData = (chunk: Buffer) => {
      buffer += chunk.toString('utf8');
      const m = /^Web UI:\s+(http:\/\/127\.0\.0\.1:\d+)\/#token=([0-9a-f]{64})$/m.exec(buffer);
      if (m?.[1] && m[2]) {
        clearTimeout(timer);
        stream.off('data', onData);
        resolveBanner({ baseUrl: m[1], adminToken: m[2] });
      }
    };
    stream.on('data', onData);
  });
}

test('capture-state.json enforces 0600 permissions, policy validation, symlink rejection, and stopped fencing', async (t) => {
  const dir = await makeTempDir(t, 'ch-capture-state-');
  const scope = validateCaptureStartOptions({
    applicationScope: 'allowlist',
    allowedApplicationIds: ['com.tencent.xinWeChat'],
    visualOcrLanguages: ['en-US', 'zh-Hans'],
  });

  await writeCaptureState(dir, { desiredState: 'running', scope }, { nowMs: 1_700_000_000_000 });
  const filePath = join(dir, CAPTURE_STATE_FILENAME);
  if (process.platform !== 'win32') {
    const st = await stat(filePath);
    assert.equal(st.mode & 0o777, 0o600);
  }

  const loaded = await readCaptureState(dir);
  assert.ok(loaded);
  assert.equal(loaded.desiredState, 'running');
  assert.deepEqual(loaded.scope?.allowedApplicationIds, ['com.tencent.xinWeChat']);
  assert.deepEqual(loaded.scope?.visualOcrLanguages, ['en-US', 'zh-Hans']);

  // markCaptureStateStoppedIfRunning transitions running -> stopped while preserving scope.
  await markCaptureStateStoppedIfRunning(dir, null, { nowMs: 1_700_000_005_000 });
  const stopped = await readCaptureState(dir);
  assert.equal(stopped?.desiredState, 'stopped');
  assert.deepEqual(stopped?.scope?.allowedApplicationIds, ['com.tencent.xinWeChat']);

  // desiredState='running' with scope=null fails closed on read and write.
  await assert.rejects(writeCaptureState(dir, { desiredState: 'running', scope: null }), /invalid-capture-state/);
  await writeFile(
    filePath,
    JSON.stringify({ version: 1, desiredState: 'running', scope: null, updatedAtMs: 1_700_000_000_000 }),
    { mode: 0o600 },
  );
  assert.equal(await readCaptureState(dir), null);

  // Mandatory excluded password manager in visualFallbackApplicationIds is rejected fail-closed.
  await writeFile(
    filePath,
    JSON.stringify({
      version: 1,
      desiredState: 'running',
      scope: { ...scope, visualFallbackApplicationIds: ['com.1password.1password'] },
      updatedAtMs: 1_700_000_000_000,
    }),
    { mode: 0o600 },
  );
  assert.equal(await readCaptureState(dir), null);

  if (process.platform !== 'win32') {
    // 0644 permissions fail closed on POSIX.
    await writeCaptureState(dir, { desiredState: 'running', scope });
    await chmod(filePath, 0o644);
    assert.equal(await readCaptureState(dir), null);

    // Symlinked capture-state.json fails closed on both read and write.
    const decoy = join(dir, 'decoy.json');
    await writeFile(decoy, JSON.stringify({ version: 1, desiredState: 'running', scope, updatedAtMs: 1_700_000_000_000 }), {
      mode: 0o600,
    });
    await rm(filePath);
    await symlink(decoy, filePath);
    assert.equal(await readCaptureState(dir), null);
    await assert.rejects(writeCaptureState(dir, { desiredState: 'stopped', scope: null }), /unsafe-capture-state-file/);
  }
});

test('HistoryService + CLI serve persists desired capture state across reboot and enforces Invariant 4 on pause, forget, and server reload', async (t) => {
  const dir = await makeTempDir(t, 'ch-reboot-lifecycle-');
  const collectorPath = await createFakeSignedBinaryDir(t);
  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();

  const makeService = (pauseAfterStartReason?: string) =>
    createHistoryService({
      dataRoot: dir,
      deviceId: 'test-device',
      collectorPath,
      keyProvider,
      spawn: createFakeCollectorSpawn(pauseAfterStartReason ? { pauseAfterStartReason } : {}),
    });

  const controllers: AbortController[] = [];
  const workers: Array<Promise<number>> = [];
  t.after(async () => {
    for (const c of controllers) c.abort();
    await Promise.allSettled(workers);
  });

  // 1. Boot worker 1, initialize key, Admin starts capture with custom scope, then worker shuts down cleanly (reboot).
  const ac1 = new AbortController();
  controllers.push(ac1);
  const out1 = new PassThrough();
  const w1 = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
    stdout: out1,
    stderr: new PassThrough(),
    signal: ac1.signal,
    createService: () => makeService(),
  });
  workers.push(w1);
  const info1 = await waitForBanner(out1);
  const adminHeaders1 = { Authorization: `Bearer ${info1.adminToken}`, 'Content-Type': 'application/json' };

  assert.equal((await fetch(`${info1.baseUrl}/api/key/init`, { method: 'POST', headers: adminHeaders1, body: '{}' })).status, 200);
  const startRes = await fetch(`${info1.baseUrl}/api/capture/start`, {
    method: 'POST',
    headers: adminHeaders1,
    body: JSON.stringify({
      applicationScope: 'allowlist',
      allowedApplicationIds: ['com.tencent.xinWeChat'],
      visualOcrLanguages: ['en-US', 'zh-Hans'],
    }),
  });
  assert.equal(startRes.status, 200);
  ac1.abort();
  assert.equal(await w1, 0);

  // 2. Cold boot worker 2 (simulating reboot/login): auto-resumes exact Admin scope!
  const ac2 = new AbortController();
  controllers.push(ac2);
  const out2 = new PassThrough();
  const w2 = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
    stdout: out2,
    stderr: new PassThrough(),
    signal: ac2.signal,
    createService: () => makeService(),
  });
  workers.push(w2);
  const info2 = await waitForBanner(out2);
  const adminHeaders2 = { Authorization: `Bearer ${info2.adminToken}`, 'Content-Type': 'application/json' };

  const status2 = (await (await fetch(`${info2.baseUrl}/api/status?permissions=0`, { headers: adminHeaders2 })).json()) as {
    status: { state: string; activeScope: { allowedApplicationIds: string[]; visualOcrLanguages: string[] } | null };
  };
  assert.equal(status2.status.state, 'running');
  assert.deepEqual(status2.status.activeScope?.allowedApplicationIds, ['com.tencent.xinWeChat']);
  assert.deepEqual(status2.status.activeScope?.visualOcrLanguages, ['en-US', 'zh-Hans']);

  // 3. External MCP client with `pause` scope calls `history_pause`, then reboot -> MUST stay stopped while hydrating scope!
  const leaseRes = await fetch(`${info2.baseUrl}/api/leases`, {
    method: 'POST',
    headers: adminHeaders2,
    body: JSON.stringify({ label: 'agent-pause', scopes: ['read', 'pause', 'reload'], ttlMs: 60_000 }),
  });
  assert.equal(leaseRes.status, 201);
  const { token: clientToken } = (await leaseRes.json()) as { token: string };

  const mcpPause = await fetch(`${info2.baseUrl}/mcp`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${clientToken}`,
      'Content-Type': 'application/json',
      Accept: 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-11-25',
    },
    body: JSON.stringify({
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: { name: 'history_pause', arguments: {} },
    }),
  });
  assert.equal(mcpPause.status, 200);
  ac2.abort();
  assert.equal(await w2, 0);

  // Worker 3 cold boot: stays stopped, opens existing store automatically, and preserves saved activeScope!
  const ac3 = new AbortController();
  controllers.push(ac3);
  const out3 = new PassThrough();
  const w3 = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
    stdout: out3,
    stderr: new PassThrough(),
    signal: ac3.signal,
    createService: () => makeService(),
  });
  workers.push(w3);
  const info3 = await waitForBanner(out3);
  const adminHeaders3 = { Authorization: `Bearer ${info3.adminToken}`, 'Content-Type': 'application/json' };
  const status3 = (await (await fetch(`${info3.baseUrl}/api/status?permissions=0`, { headers: adminHeaders3 })).json()) as {
    status: { state: string; storage: { state: string } | null; activeScope: { allowedApplicationIds: string[] } | null };
  };
  assert.equal(status3.status.state, 'stopped');
  assert.equal(status3.status.storage?.state, 'open');
  assert.deepEqual(status3.status.activeScope?.allowedApplicationIds, ['com.tencent.xinWeChat']);

  // Admin Forget (all: true) clears saved scope and stays stopped across reboot.
  assert.equal(
    (await fetch(`${info3.baseUrl}/api/history/forget`, { method: 'POST', headers: adminHeaders3, body: '{"all":true}' })).status,
    200,
  );
  ac3.abort();
  assert.equal(await w3, 0);

  const afterForget = await readCaptureState(dir);
  assert.equal(afterForget?.desiredState, 'stopped');
  assert.equal(afterForget?.scope, null);

  // 4. Invariant 4 critical test: collector fault-pauses while capture-state.json is 'running',
  // then external MCP client calls history_reload(mode='server') -> worker exits 75 with NO restart-resume.json
  // and fences capture-state.json to 'stopped', so respawned worker MUST NOT resume capture!
  const ac4 = new AbortController();
  controllers.push(ac4);
  const out4 = new PassThrough();
  const w4 = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
    stdout: out4,
    stderr: new PassThrough(),
    signal: ac4.signal,
    createService: () => makeService('input-monitoring-disabled'),
  });
  workers.push(w4);
  const info4 = await waitForBanner(out4);
  const adminHeaders4 = { Authorization: `Bearer ${info4.adminToken}`, 'Content-Type': 'application/json' };

  assert.equal(
    (
      await fetch(`${info4.baseUrl}/api/capture/start`, {
        method: 'POST',
        headers: adminHeaders4,
        body: JSON.stringify({ applicationScope: 'allowlist', allowedApplicationIds: ['com.tencent.xinWeChat'] }),
      })
    ).status,
    200,
  );

  // Wait briefly until fake collector emits its fault-pause frame.
  let observedPaused = false;
  for (let i = 0; i < 20; i++) {
    const st = (await (await fetch(`${info4.baseUrl}/api/status?permissions=0`, { headers: adminHeaders4 })).json()) as {
      status: { state: string };
    };
    if (st.status.state === 'paused') {
      observedPaused = true;
      break;
    }
    await new Promise((r) => setTimeout(r, 15));
  }
  assert.equal(observedPaused, true);
  assert.equal((await readCaptureState(dir))?.desiredState, 'running');

  // External MCP client calls history_reload(mode='server') while fault-paused.
  const mcpReload = await fetch(`${info4.baseUrl}/mcp`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${clientToken}`,
      'Content-Type': 'application/json',
      Accept: 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-11-25',
    },
    body: JSON.stringify({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: { name: 'history_reload', arguments: { mode: 'server' } },
    }),
  });
  assert.equal(mcpReload.status, 200);
  assert.equal(await w4, RESTART_EXIT_CODE);
  await assert.rejects(lstat(join(dir, RESTART_RESUME_FILENAME)), { code: 'ENOENT' });
  assert.equal((await readCaptureState(dir))?.desiredState, 'stopped');

  // Respawned worker 5 MUST stay stopped (never widened from fault-paused into running).
  const ac5 = new AbortController();
  controllers.push(ac5);
  const out5 = new PassThrough();
  const w5 = runCli(['serve', '--worker', '--port', '0', '--data-dir', dir], {
    stdout: out5,
    stderr: new PassThrough(),
    signal: ac5.signal,
    createService: () => makeService(),
  });
  workers.push(w5);
  const info5 = await waitForBanner(out5);
  const status5 = (
    await (
      await fetch(`${info5.baseUrl}/api/status?permissions=0`, {
        headers: { Authorization: `Bearer ${info5.adminToken}` },
      })
    ).json()
  ) as { status: { state: string } };
  assert.equal(status5.status.state, 'stopped');
  ac5.abort();
  assert.equal(await w5, 0);
});

test('service CLI rejects non-macOS hosts and parses default app paths and launchctl output cross-platform', async () => {
  const syntheticHome = process.platform === 'win32' ? 'C:\\Users\\example' : '/Users/example';
  assert.equal(
    resolveDefaultAppPath('/Users/example/Applications/ComputerHistoryHost.app/Contents/Resources/runtime/dist/server/cli.js', syntheticHome),
    '/Users/example/Applications/ComputerHistoryHost.app',
  );
  assert.equal(
    resolveDefaultAppPath('/tmp/repo/dist/server/cli.js', syntheticHome),
    join(syntheticHome, 'Applications', 'ComputerHistoryHost.app'),
  );

  assert.deepEqual(parseLaunchctlPrintOutput('gui/501/com.computer-history.mcp.host = {\n\tstate = running\n\tpid = 4242\n}\n'), {
    pid: 4242,
    state: 'running',
  });

  const winStderr = new PassThrough();
  let winErr = '';
  winStderr.on('data', (c: Buffer) => (winErr += c.toString('utf8')));
  assert.equal(await runMacosServiceCli(['status'], { platform: 'win32', stderr: winStderr }), 1);
  assert.match(winErr, /only supported on macOS/);
});

test(
  'macOS service CLI handles missing app, store.lock cutover guard, install/status/uninstall lifecycle, and zero token leakage',
  { skip: process.platform !== 'darwin' },
  async (t) => {
  const root = await makeTempDir(t, 'ch-service-cli-');
  const homeDir = join(root, 'home');
  const dataDir = join(root, 'data');
  await mkdir(homeDir, { recursive: true, mode: 0o700 });
  await mkdir(dataDir, { recursive: true, mode: 0o700 });

  // 1. Missing .app fails with actionable hint.
  const missingStderr = new PassThrough();
  let missingErr = '';
  missingStderr.on('data', (c: Buffer) => (missingErr += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['install', '--data-dir', dataDir], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stderr: missingStderr,
      probeLockHeld: async () => false,
    }),
    1,
  );
  assert.match(missingErr, /pnpm build:macos-app -- --install/);

  const appPath = join(homeDir, 'Applications', 'ComputerHistoryHost.app');
  const hostExe = join(appPath, 'Contents', 'MacOS', 'ComputerHistoryHost');
  await mkdir(join(appPath, 'Contents', 'MacOS'), { recursive: true, mode: 0o755 });
  await chmod(appPath, 0o755);
  await chmod(join(appPath, 'Contents'), 0o755);
  await chmod(join(appPath, 'Contents', 'MacOS'), 0o755);
  await writeFile(hostExe, '#!/bin/sh\n', { mode: 0o755 });

  // P0-1 regression: codesign MUST fail closed BEFORE ever executing ComputerHistoryHost --print-layout.
  const verifyOrderCalls: string[] = [];
  assert.equal(
    await runMacosServiceCli(['install', '--data-dir', dataDir, '--no-start'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stderr: new PassThrough(),
      probeLockHeld: async () => false,
      runCommand: (exe) => {
        verifyOrderCalls.push(exe);
        if (exe === '/usr/bin/codesign') {
          return { status: 1, stdout: '', stderr: 'invalid signature' };
        }
        return { status: 0, stdout: '{}', stderr: '' };
      },
    }),
    1,
  );
  assert.deepEqual(verifyOrderCalls, ['/usr/bin/codesign']);

  // P0-1 regression: symlinked intermediate Contents/MacOS directory is rejected before codesign/exec.
  const movedMacOS = join(root, 'moved-macos-dir');
  await mkdir(movedMacOS, { recursive: true, mode: 0o755 });
  await writeFile(join(movedMacOS, 'ComputerHistoryHost'), '#!/bin/sh\n', { mode: 0o755 });
  await rm(join(appPath, 'Contents', 'MacOS'), { recursive: true, force: true });
  await symlink(movedMacOS, join(appPath, 'Contents', 'MacOS'));
  let ranOnSymlink = false;
  assert.equal(
    await runMacosServiceCli(['install', '--data-dir', dataDir, '--no-start'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stderr: new PassThrough(),
      probeLockHeld: async () => false,
      runCommand: () => {
        ranOnSymlink = true;
        return { status: 0, stdout: '{}', stderr: '' };
      },
    }),
    1,
  );
  assert.equal(ranOnSymlink, false);
  await rm(join(appPath, 'Contents', 'MacOS'));
  await mkdir(join(appPath, 'Contents', 'MacOS'), { recursive: true, mode: 0o755 });
  await chmod(join(appPath, 'Contents', 'MacOS'), 0o755);
  await writeFile(hostExe, '#!/bin/sh\n', { mode: 0o755 });

  // Track fake launchctl state & commands.
  const calls: Array<{ exe: string; args: string[] }> = [];
  let launchdLoaded = false;
  let storeLockHeld = true;
  let hostLockHeld = false;

  const fakeRunCommand = (exe: string, args: readonly string[]): CommandOutput => {
    calls.push({ exe, args: [...args] });
    if (exe === hostExe && args[0] === '--print-layout') {
      return { status: 0, stdout: '{}', stderr: '' };
    }
    if (exe === '/usr/bin/codesign') {
      return { status: 0, stdout: '', stderr: '' };
    }
    if (exe === '/usr/bin/plutil' && args[0] === '-lint') {
      return { status: 0, stdout: 'OK', stderr: '' };
    }
    if (exe === '/usr/bin/plutil' && args[0] === '-convert') {
      return {
        status: 0,
        stdout: JSON.stringify({
          Label: LAUNCH_AGENT_LABEL,
          ProgramArguments: [hostExe, '--launched-by-agent', '--port', '43188', '--data-dir', dataDir, '--debug-trace'],
        }),
        stderr: '',
      };
    }
    if (exe === '/bin/launchctl') {
      if (args[0] === 'print') {
        return launchdLoaded
          ? { status: 0, stdout: 'state = running\npid = 9191\n', stderr: '' }
          : { status: 113, stdout: '', stderr: 'Could not find service' };
      }
      if (args[0] === 'bootout') {
        launchdLoaded = false;
        hostLockHeld = false;
        return { status: 0, stdout: '', stderr: '' };
      }
      if (args[0] === 'bootstrap') {
        launchdLoaded = true;
        return { status: 0, stdout: '', stderr: '' };
      }
      if (args[0] === 'kickstart') {
        hostLockHeld = true;
        return { status: 0, stdout: '', stderr: '' };
      }
      return { status: 0, stdout: '', stderr: '' };
    }
    return { status: 1, stdout: '', stderr: `unexpected command: ${exe}` };
  };

  const fakeProbeLock = async (lockPath: string) =>
    lockPath.endsWith('store.lock') ? storeLockHeld : hostLockHeld;

  // 3. Active terminal serve (store.lock held, host-app.lock NOT held) blocks install before bootstrap!
  const blockedStderr = new PassThrough();
  let blockedErr = '';
  blockedStderr.on('data', (c: Buffer) => (blockedErr += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['install', '--port', '43188', '--data-dir', dataDir, '--debug-trace'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stderr: blockedStderr,
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    1,
  );
  assert.match(blockedErr, /store\.lock/);
  assert.equal(calls.some((c) => c.exe === '/bin/launchctl' && c.args[0] === 'bootstrap'), false);

  // 4. --no-start succeeds even while terminal serve runs, writing canonical 0644 plist without launchctl bootstrap.
  const noStartOut = new PassThrough();
  let noStartText = '';
  noStartOut.on('data', (c: Buffer) => (noStartText += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['install', '--port', '43188', '--data-dir', dataDir, '--debug-trace', '--no-start', '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: noStartOut,
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    0,
  );
  const noStartJson = JSON.parse(noStartText) as { ok: boolean; started: boolean; plistPath: string };
  assert.equal(noStartJson.ok, true);
  assert.equal(noStartJson.started, false);
  const plistPath = join(homeDir, 'Library', 'LaunchAgents', LAUNCH_AGENT_PLIST_FILENAME);
  assert.equal(noStartJson.plistPath, plistPath);

  // 5. After terminal serve stops (storeLockHeld=false), full install runs enable -> bootstrap -> kickstart.
  storeLockHeld = false;
  calls.length = 0;
  const installOut = new PassThrough();
  let installText = '';
  installOut.on('data', (c: Buffer) => (installText += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['install', '--port', '43188', '--data-dir', dataDir, '--debug-trace', '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: installOut,
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    0,
  );
  const installJson = JSON.parse(installText) as { ok: boolean; started: boolean };
  assert.equal(installJson.ok, true);
  assert.equal(installJson.started, true);
  // Codesign runs strictly before --print-layout, and kickstart omits `-k`.
  const codesignIdx = calls.findIndex((c) => c.exe === '/usr/bin/codesign');
  const layoutIdx = calls.findIndex((c) => c.exe === hostExe && c.args[0] === '--print-layout');
  assert.ok(codesignIdx >= 0 && layoutIdx > codesignIdx, 'codesign must run before --print-layout');
  assert.deepEqual(
    calls.filter((c) => c.exe === '/bin/launchctl').map((c) => c.args),
    [
      ['print', `gui/${process.getuid?.() ?? 501}/${LAUNCH_AGENT_LABEL}`],
      ['enable', `gui/${process.getuid?.() ?? 501}/${LAUNCH_AGENT_LABEL}`],
      ['bootstrap', `gui/${process.getuid?.() ?? 501}`, plistPath],
      ['kickstart', `gui/${process.getuid?.() ?? 501}/${LAUNCH_AGENT_LABEL}`],
    ],
  );

  // 6. Upgrade re-install while already loaded runs bootout -> enable -> bootstrap -> kickstart.
  calls.length = 0;
  assert.equal(
    await runMacosServiceCli(['install', '--port', '43188', '--data-dir', dataDir, '--debug-trace', '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: new PassThrough(),
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    0,
  );
  assert.deepEqual(
    calls.filter((c) => c.exe === '/bin/launchctl').map((c) => c.args[0]),
    ['print', 'bootout', 'print', 'enable', 'bootstrap', 'kickstart'],
  );

  // 7. service status --json reports launchd pid, locks, capture state, and live server without ever leaking admin.token!
  const secretToken = 'a1b2c3d4'.repeat(8);
  await writeFile(join(dataDir, 'admin.token'), `${secretToken}\n`, { mode: 0o600 });
  const statusOut = new PassThrough();
  let statusText = '';
  statusOut.on('data', (c: Buffer) => (statusText += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['status', '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: statusOut,
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      probeLiveServer: async (port) => ({ reachable: port === 43188, state: 'running', reason: '' }),
    }),
    0,
  );
  assert.equal(statusText.includes(secretToken), false, 'service status must never leak admin.token');
  const statusJson = JSON.parse(statusText) as {
    plistInstalled: boolean;
    appInstalled: boolean;
    launchdLoaded: boolean;
    launchdPid: number | null;
    port: number;
    serverReachable: boolean;
    serviceState: string;
  };
  assert.equal(statusJson.plistInstalled, true);
  assert.equal(statusJson.appInstalled, true);
  assert.equal(statusJson.launchdLoaded, true);
  assert.equal(statusJson.launchdPid, 9191);
  assert.equal(statusJson.port, 43188);
  assert.equal(statusJson.serverReachable, true);
  assert.equal(statusJson.serviceState, 'running');

  // 8. service uninstall boots out job, removes plist, leaves app & dataDir untouched, and is idempotent.
  const uninstallOut = new PassThrough();
  let uninstallText = '';
  uninstallOut.on('data', (c: Buffer) => (uninstallText += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['uninstall', '--data-dir', dataDir, '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: uninstallOut,
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    0,
  );
  const uninstallJson = JSON.parse(uninstallText) as { bootedOut: boolean; removedPlist: boolean };
  assert.equal(uninstallJson.bootedOut, true);
  assert.equal(uninstallJson.removedPlist, true);
  await assert.rejects(lstat(plistPath), { code: 'ENOENT' });
  assert.equal((await lstat(hostExe)).isFile(), true);

  // Second uninstall is a clean idempotent no-op.
  assert.equal(
    await runMacosServiceCli(['uninstall', '--data-dir', dataDir, '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: new PassThrough(),
      runCommand: fakeRunCommand,
      probeLockHeld: fakeProbeLock,
      sleepMs: async () => {},
    }),
    0,
  );
  },
);

test(
  'Node renderLaunchAgentPlist passes macOS plutil validation with canonical Aqua Interactive keys',
  { skip: process.platform !== 'darwin' },
  async (t) => {
    const dir = await makeTempDir(t, 'ch-plist-parity-');
    const plistFile = join(dir, LAUNCH_AGENT_PLIST_FILENAME);
    const hostExe = '/Applications/ComputerHistoryHost.app/Contents/MacOS/ComputerHistoryHost';
    const dataDir = join(dir, 'data & logs');
    const xml = renderLaunchAgentPlist({
      hostExecutablePath: hostExe,
      port: 43188,
      dataDir,
      debugTrace: true,
    });
    await writeFile(plistFile, xml, { mode: 0o644 });

    const lint = spawnSync('/usr/bin/plutil', ['-lint', plistFile], { encoding: 'utf8' });
    assert.equal(lint.status, 0, lint.stderr || lint.stdout);

    const converted = spawnSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistFile], { encoding: 'utf8' });
    assert.equal(converted.status, 0, converted.stderr);
    const parsed = JSON.parse(converted.stdout) as Record<string, unknown>;
    assert.equal(parsed.Label, LAUNCH_AGENT_LABEL);
    assert.deepEqual(parsed.AssociatedBundleIdentifiers, [LAUNCH_AGENT_LABEL]);
    assert.deepEqual(parsed.ProgramArguments, [
      hostExe,
      '--launched-by-agent',
      '--port',
      '43188',
      '--data-dir',
      dataDir,
      '--debug-trace',
    ]);
    assert.equal(parsed.RunAtLoad, true);
    assert.deepEqual(parsed.KeepAlive, { SuccessfulExit: false });
    assert.equal(parsed.LimitLoadToSessionType, 'Aqua');
    assert.equal(parsed.ProcessType, 'Interactive');
    assert.equal(parsed.ThrottleInterval, 10);
  },
);

test('openExistingStoreIfPresent stays inert on missing/uninitialized dirs, stop(!store) & reloadCollector(paused) fence capture-state, and early abort shuts down cleanly', async (t) => {
  const base = await makeTempDir(t, 'ch-edge-fences-');
  const collectorPath = await createFakeSignedBinaryDir(t);
  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();

  // 1. Non-existent dataRoot: openExistingStoreIfPresent returns not-initialized with empty reason and creates nothing.
  const nonExistentRoot = join(base, 'does-not-exist');
  const missingSvc = createHistoryService({
    dataRoot: nonExistentRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  try {
    const st = await missingSvc.openExistingStoreIfPresent!();
    assert.equal(st.state, 'not-initialized');
    assert.equal(st.reason, '');
    await assert.rejects(lstat(nonExistentRoot), { code: 'ENOENT' });
  } finally {
    await missingSvc.close();
  }

  // 2. Existing empty dir without store.meta: stays not-initialized with empty reason.
  const emptyRoot = join(base, 'empty-dir');
  await mkdir(emptyRoot, { recursive: true, mode: 0o700 });
  const emptySvc = createHistoryService({
    dataRoot: emptyRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  try {
    const st = await emptySvc.openExistingStoreIfPresent!();
    assert.equal(st.state, 'not-initialized');
    assert.equal(st.reason, '');
  } finally {
    await emptySvc.close();
  }

  // 3. reloadCollector() from fault-paused transitions to stopped AND persists desiredState='stopped'.
  const reloadRoot = join(base, 'reload-paused');
  const reloadSvc = createHistoryService({
    dataRoot: reloadRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn({ pauseAfterStartReason: 'input-monitoring-disabled' }),
  });
  try {
    await reloadSvc.initializeKey();
    await reloadSvc.start({ applicationScope: 'allowlist', allowedApplicationIds: ['com.tencent.xinWeChat'] });
    for (let i = 0; i < 20; i++) {
      if ((await reloadSvc.status()).state === 'paused') break;
      await new Promise((r) => setTimeout(r, 15));
    }
    assert.equal((await reloadSvc.status()).state, 'paused');
    assert.equal((await readCaptureState(reloadRoot))?.desiredState, 'running');

    const reloaded = await reloadSvc.reloadCollector();
    assert.equal(reloaded.state, 'stopped');
    assert.equal((await readCaptureState(reloadRoot))?.desiredState, 'stopped');
  } finally {
    await reloadSvc.close();
  }

  // 4. stop() before store is opened (e.g. after keychain failure) still fences capture-state.json to 'stopped'.
  const scope = validateCaptureStartOptions({
    applicationScope: 'allowlist',
    allowedApplicationIds: ['com.tencent.xinWeChat'],
  });
  await writeCaptureState(reloadRoot, { desiredState: 'running', scope });
  const closedStoreSvc = createHistoryService({
    dataRoot: reloadRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  try {
    await closedStoreSvc.stop();
    assert.equal((await readCaptureState(reloadRoot))?.desiredState, 'stopped');
  } finally {
    await closedStoreSvc.close();
  }

  // 5. Early abort during slow startup auto-resume exits 0 cleanly without printing listening banner.
  await writeCaptureState(reloadRoot, { desiredState: 'running', scope });
  let releaseSlowStart!: () => void;
  const slowStartGate = new Promise<void>((r) => {
    releaseSlowStart = r;
  });
  const baseSvc = createHistoryService({
    dataRoot: reloadRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  const wrappedSvc = {
    ...baseSvc,
    start: async (opts: Parameters<typeof baseSvc.start>[0]) => {
      await slowStartGate;
      return baseSvc.start(opts);
    },
  };
  const ac = new AbortController();
  const out = new PassThrough();
  let bannerText = '';
  out.on('data', (c: Buffer) => (bannerText += c.toString('utf8')));
  const workerPromise = runCli(['serve', '--worker', '--port', '0', '--data-dir', reloadRoot], {
    stdout: out,
    stderr: new PassThrough(),
    signal: ac.signal,
    createService: () => wrappedSvc,
  });
  await new Promise((r) => setTimeout(r, 40));
  ac.abort();
  releaseSlowStart();
  assert.equal(await workerPromise, 0);
  assert.equal(bannerText.includes('Web UI:'), false, 'aborted startup must not print listening banner');

  // 6. If startHttpServer fails (e.g. EADDRINUSE) while startupTask is already enqueued,
  // runCli must drain startupTask and close service cleanly without leaking store.lock.
  await writeCaptureState(reloadRoot, { desiredState: 'running', scope });
  const occupiedServer = createNetServer();
  const occupiedPort = await new Promise<number>((resolvePort, rejectPort) => {
    occupiedServer.once('error', rejectPort);
    occupiedServer.listen(0, '127.0.0.1', () => {
      resolvePort((occupiedServer.address() as AddressInfo).port);
    });
  });
  t.after(
    () =>
      new Promise<void>((resolveClose) => {
        occupiedServer.close(() => resolveClose());
      }),
  );

  let serviceClosed = false;
  const eaddrSvc = createHistoryService({
    dataRoot: reloadRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  const trackedSvc = {
    ...eaddrSvc,
    close: async () => {
      serviceClosed = true;
      await eaddrSvc.close();
    },
  };
  await assert.rejects(
    runCli(['serve', '--worker', '--port', String(occupiedPort), '--data-dir', reloadRoot], {
      stdout: new PassThrough(),
      stderr: new PassThrough(),
      createService: () => trackedSvc,
    }),
    { code: 'EADDRINUSE' },
  );
  assert.equal(serviceClosed, true, 'service.close() must run when startHttpServer fails');

  // Prove store.lock was released cleanly by reopening the same dataRoot immediately.
  const verifyReopenSvc = createHistoryService({
    dataRoot: reloadRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  try {
    const reopened = await verifyReopenSvc.openExistingStoreIfPresent!();
    assert.equal(reopened.state, 'stopped');
    assert.equal(reopened.storage?.state, 'open');
  } finally {
    await verifyReopenSvc.close();
  }
});

test('runCli and runMacosServiceCli tolerate pnpm-forwarded leading -- separators', async (t) => {
  const serveOut = new PassThrough();
  let serveHelp = '';
  serveOut.on('data', (c: Buffer) => (serveHelp += c.toString('utf8')));
  assert.equal(
    await runCli(['--', 'serve', '--', '--help'], {
      stdout: serveOut,
      stderr: new PassThrough(),
    }),
    0,
  );
  assert.match(serveHelp, /computer-history-mcp serve/);

  const homeDir = await makeTempDir(t, 'ch-cli-dd-');
  const statusOut = new PassThrough();
  let statusJsonText = '';
  statusOut.on('data', (c: Buffer) => (statusJsonText += c.toString('utf8')));
  assert.equal(
    await runMacosServiceCli(['--', 'status', '--', '--json'], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: statusOut,
      stderr: new PassThrough(),
      runCommand: () => ({ status: 1, stdout: '', stderr: 'not loaded' }),
      probeLockHeld: async () => false,
      probeLiveServer: async () => ({ reachable: false }),
    }),
    0,
  );
  const parsedStatus = JSON.parse(statusJsonText) as { label: string; plistInstalled: boolean };
  assert.equal(parsedStatus.label, LAUNCH_AGENT_LABEL);
  assert.equal(parsedStatus.plistInstalled, false);
});

test('COMPUTER_HISTORY_PARENT_LIFELINE=1 exits serve --worker on stdin EOF and service install aborts if store.lock stays held after bootout', async (t) => {
  const base = await makeTempDir(t, 'ch-lifeline-');
  const collectorPath = await createFakeSignedBinaryDir(t);
  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();

  const dataRoot = join(base, 'data');
  const svc = createHistoryService({
    dataRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  await svc.initializeKey();
  await svc.close();

  // 1. Closing parent lifeline stdin immediately shuts down serve --worker and releases store.lock.
  const lifelineStdin = new PassThrough();
  const out = new PassThrough();
  let readyResolve!: () => void;
  const readyPromise = new Promise<void>((r) => {
    readyResolve = r;
  });
  let outBuf = '';
  out.on('data', (c: Buffer) => {
    outBuf += c.toString('utf8');
    if (outBuf.includes('MCP HTTP:')) readyResolve();
  });

  const workerSvc = createHistoryService({
    dataRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  const cliPromise = runCli(['serve', '--worker', '--port', '0', '--data-dir', dataRoot], {
    env: { ...process.env, COMPUTER_HISTORY_PARENT_LIFELINE: '1' },
    stdin: lifelineStdin,
    stdout: out,
    stderr: new PassThrough(),
    createService: () => workerSvc,
  });

  await readyPromise;
  lifelineStdin.end();
  assert.equal(await cliPromise, 0);

  // Confirm store.lock was released by reopening immediately.
  const verifySvc = createHistoryService({
    dataRoot,
    deviceId: 'test-dev',
    collectorPath,
    keyProvider,
    spawn: createFakeCollectorSpawn(),
  });
  try {
    const st = await verifySvc.openExistingStoreIfPresent!();
    assert.equal(st.storage?.state, 'open');
  } finally {
    await verifySvc.close();
  }

  // 2. If an orphaned worker still holds store.lock after bootout releases host-app.lock,
  // service install refuses to bootstrap a duplicate host into an EADDRINUSE loop.
  if (process.platform === 'darwin') {
    const homeDir = join(base, 'home');
    const appPath = join(homeDir, 'Applications', 'ComputerHistoryHost.app');
    const hostExe = join(appPath, 'Contents', 'MacOS', 'ComputerHistoryHost');
    await mkdir(join(appPath, 'Contents', 'MacOS'), { recursive: true, mode: 0o755 });
    await writeFile(hostExe, '#!/bin/sh\n', { mode: 0o755 });

    let loaded = true;
    let hostHeld = true;
    const orphanStoreHeld = true;
    const calls: string[][] = [];
    const errOut = new PassThrough();
    let errText = '';
    errOut.on('data', (c: Buffer) => (errText += c.toString('utf8')));

    const exitCode = await runMacosServiceCli(['install', '--data-dir', dataRoot], {
      platform: 'darwin',
      uid: process.getuid?.() ?? 501,
      homeDir,
      stdout: new PassThrough(),
      stderr: errOut,
      probeLockHeld: async (p) => (p.endsWith('store.lock') ? orphanStoreHeld : hostHeld),
      sleepMs: async () => {},
      runCommand: (exe, args) => {
        if (exe === '/usr/bin/codesign') return { status: 0, stdout: '', stderr: '' };
        if (exe === '/usr/bin/plutil') return { status: 0, stdout: 'OK', stderr: '' };
        if (exe === hostExe && args[0] === '--print-layout') {
          return {
            status: 0,
            stdout: JSON.stringify({ hostExecutablePath: hostExe }),
            stderr: '',
          };
        }
        if (exe === '/bin/launchctl') {
          calls.push([...args]);
          if (args[0] === 'print') {
            return loaded
              ? { status: 0, stdout: 'state = running\npid = 4242\n', stderr: '' }
              : { status: 113, stdout: '', stderr: 'not found' };
          }
          if (args[0] === 'bootout') {
            loaded = false;
            hostHeld = false;
            return { status: 0, stdout: '', stderr: '' };
          }
        }
        return { status: 0, stdout: '', stderr: '' };
      },
    });

    assert.equal(exitCode, 1);
    assert.match(errText, /store\.lock/);
    assert.equal(
      calls.some((args) => args[0] === 'bootstrap'),
      false,
      'must not bootstrap while orphaned worker still holds store.lock',
    );
  }
});
