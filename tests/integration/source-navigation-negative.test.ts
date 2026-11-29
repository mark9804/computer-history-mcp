import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { realpathSync } from 'node:fs';
import { basename } from 'node:path';
import test from 'node:test';
import { performance } from 'node:perf_hooks';

// Negative-only native navigation CLI tests. NEVER send a valid navigation target.
// No AppKit/AX gate or activation should be reached: every payload is incomplete,
// malformed, or oversized, or stdin/stdout/parent is deliberately disrupted.

const rawHelperPath = process.env.COMPUTER_HISTORY_TEST_FIXTURE_HELPER ?? process.env.DSH_TEST_FIXTURE_HELPER;
const opts = { skip: process.platform !== 'darwin' || !rawHelperPath, timeout: 25_000 };

function resolveCollectorBinary(): string {
  assert.ok(rawHelperPath, 'set COMPUTER_HISTORY_TEST_FIXTURE_HELPER to run navigation negative CLI tests');
  const resolved = realpathSync(rawHelperPath);
  assert.equal(basename(resolved), 'computer-history-collector', 'not a collector binary');
  return resolved;
}

function assertRefusalReceipt(output: Buffer, reason: string): void {
  assert.ok(output.length <= 1024, `receipt too large: ${output.length}`);
  assert.equal(output.subarray(output.length - 1).toString('utf8'), '\n', `missing trailing newline: ${output.toString('utf8')}`);
  let newlineCount = 0;
  for (const byte of output) {
    if (byte === 0x0a) newlineCount++;
  }
  assert.equal(newlineCount, 1, `expected single-line receipt: ${output.toString('utf8')}`);
  assert.deepEqual(JSON.parse(output.toString('utf8')), {
    version: 1,
    outcome: 'refused',
    reason,
    captured: false,
    launched: false,
  });
}

function runNegative(binary: string, args: string[], payload: Buffer, expectedCode: number, reason?: string): void {
  const result = spawnSync(binary, args, {
    input: payload,
    stdio: ['pipe', 'pipe', 'pipe'],
    timeout: 6_000,
    killSignal: 'SIGKILL',
  });
  assert.equal(result.error, undefined, `spawn error for args=${JSON.stringify(args)}: ${result.error?.message}`);
  assert.equal(result.status, expectedCode, `args=${JSON.stringify(args)} stdout=${result.stdout?.toString('utf8')} stderr=${result.stderr?.toString('utf8')}`);
  assert.equal(result.stderr.length, 0, `unexpected stderr: ${result.stderr.toString('utf8')}`);
  if (reason === undefined) {
    assert.equal(result.stdout.length, 0, `unexpected stdout: ${result.stdout.toString('utf8')}`);
  } else {
    assertRefusalReceipt(result.stdout, reason);
  }
}

function waitForExit(child: ReturnType<typeof spawn>, timeoutMs = 6_000): Promise<{ code: number | null; signal: NodeJS.Signals | null }> {
  if (child.exitCode !== null || child.signalCode !== null) {
    return Promise.resolve({ code: child.exitCode, signal: child.signalCode });
  }
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      child.kill('SIGKILL');
      reject(new Error('subprocess exit timeout'));
    }, timeoutMs);
    child.once('error', (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.once('exit', (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal });
    });
  });
}

function collectStream(stream: NodeJS.ReadableStream): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    stream.on('data', (chunk: Buffer | string) => {
      chunks.push(typeof chunk === 'string' ? Buffer.from(chunk) : chunk);
    });
    stream.once('error', reject);
    stream.once('end', () => resolve(Buffer.concat(chunks)));
  });
}

test('navigation CLI rejects invalid arguments, malformed payloads, and oversized stdin without reaching activation', opts, () => {
  const binary = resolveCollectorBinary();

  // 5 invalid CLI argument invocations.
  for (const args of [
    [],
    ['--navigate-source', 'extra'],
    ['--navigate-source', '--serve'],
    ['--navigate-source', '--navigate-source'],
    ['--navigate-source=1'],
  ]) {
    runNegative(binary, args, Buffer.from('{}'), 64);
  }

  // 13 malformed / incomplete / duplicate-key / trailing-data JSON inputs.
  for (const payload of [
    Buffer.alloc(0),
    Buffer.from('{}'),
    Buffer.from('{'),
    Buffer.from('null'),
    Buffer.from('[]'),
    Buffer.from('not-json'),
    Buffer.from([0xff]),
    Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from('{}')]),
    Buffer.from('{"version":1,"version":1}'),
    Buffer.from('{"version":true}'),
    Buffer.from('{"version":1,"url":"x"}'),
    Buffer.from('{}\n{}'),
    Buffer.from('{} trailing'),
  ]) {
    runNegative(binary, ['--navigate-source'], payload, 64, 'invalid-request');
  }

  // 2 exact boundary size cases: 2048 bytes vs 2049 bytes.
  runNegative(binary, ['--navigate-source'], Buffer.alloc(2048, 0x20), 64, 'invalid-request');
  runNegative(binary, ['--navigate-source'], Buffer.alloc(2049, 0x20), 64, 'input-too-large');
  // Closed fd 0 (`input-unavailable`, exit 74) and full non-blocking stdout pipe (exit 74)
  // are tested via native Darwin posix_spawn in `SourceNavigationNegativeCLITests.swift` (no shell).
});

test('navigation CLI enforces stdin timeout and SIGTERM cancellation', opts, async () => {
  const binary = resolveCollectorBinary();

  for (const cancel of [false, true]) {
    const child = spawn(binary, ['--navigate-source'], { stdio: ['pipe', 'pipe', 'pipe'] });
    child.stdin.on('error', () => {
      // Child may exit before incomplete stdin write completes on SIGTERM.
    });
    const stdoutPromise = collectStream(child.stdout);
    const stderrPromise = collectStream(child.stderr);
    try {
      const started = performance.now();
      child.stdin.write('{'); // Incomplete JSON, never a legitimate request.
      if (cancel) {
        child.kill('SIGTERM');
      }
      const exit = await waitForExit(child, 6_000);
      const [stdout, stderr] = await Promise.all([stdoutPromise, stderrPromise]);
      assert.equal(stderr.length, 0, stderr.toString('utf8'));
      if (cancel) {
        assert.equal(exit.signal, 'SIGTERM');
        assert.equal(stdout.length, 0, stdout.toString('utf8'));
      } else {
        assert.equal(exit.code, 75);
        assert.ok(performance.now() - started < 3_000, 'stdin deadline did not stop promptly');
        assertRefusalReceipt(stdout, 'input-timeout');
      }
    } finally {
      if (child.exitCode === null && child.signalCode === null) {
        child.kill('SIGKILL');
      }
      child.stdin.destroy();
    }
  }
});

test('navigation CLI exits with parent-unavailable when intermediary parent is SIGKILLed while stdin stays open', opts, async () => {
  const binary = resolveCollectorBinary();

  // The outer test keeps stdin open. Killing this intermediary cannot turn
  // parent loss into EOF; the collector must notice parent death via watchdog/getppid.
  const intermediaryScript = [
    'const { spawn } = require("node:child_process");',
    'const fs = require("node:fs");',
    'const child = spawn(process.argv[1], ["--navigate-source"], { stdio: ["inherit", "inherit", "inherit"] });',
    'fs.writeSync(3, String(child.pid));',
    'fs.closeSync(3);',
    'child.on("exit", (code) => process.exit(code ?? 1));',
  ].join('\n');

  const parent = spawn(process.execPath, ['-e', intermediaryScript, binary], {
    stdio: ['pipe', 'pipe', 'pipe', 'pipe'],
    detached: true,
  });
  const readyStream = parent.stdio[3] as NodeJS.ReadableStream;
  const stdoutPromise = collectStream(parent.stdout);
  const stderrPromise = collectStream(parent.stderr);
  try {
    const childPidText = (await new Promise<Buffer>((resolve, reject) => {
      const chunks: Buffer[] = [];
      const timer = setTimeout(() => reject(new Error('intermediary never started collector')), 5_000);
      readyStream.on('data', (chunk: Buffer | string) => {
        chunks.push(typeof chunk === 'string' ? Buffer.from(chunk) : chunk);
      });
      readyStream.once('error', (err) => {
        clearTimeout(timer);
        reject(err);
      });
      readyStream.once('end', () => {
        clearTimeout(timer);
        resolve(Buffer.concat(chunks));
      });
    })).toString('utf8').trim();
    const childPid = Number(childPidText);
    assert.ok(Number.isInteger(childPid) && childPid > 1, `unexpected child pid: ${childPidText}`);

    parent.kill('SIGKILL');
    const exit = await waitForExit(parent, 6_000);
    assert.equal(exit.signal, 'SIGKILL');

    let drainTimer: NodeJS.Timeout | undefined;
    const [stdout, stderr] = await Promise.race([
      Promise.all([stdoutPromise, stderrPromise]),
      new Promise<never>((_, reject) => {
        drainTimer = setTimeout(() => reject(new Error('orphan collector did not close stdio after parent SIGKILL')), 6_000);
      }),
    ]).finally(() => {
      if (drainTimer) clearTimeout(drainTimer);
    });
    assert.equal(stderr.length, 0, stderr.toString('utf8'));
    assertRefusalReceipt(stdout, 'parent-unavailable');
  } finally {
    if (parent.pid) {
      try {
        process.kill(-parent.pid, 'SIGKILL');
      } catch {
        // Process group already exited.
      }
    }
    parent.stdin.destroy();
    parent.stdout.destroy();
    parent.stderr.destroy();
    (readyStream as { destroy?: () => void }).destroy?.();
  }
});

test('navigation CLI fails promptly with exit 74 on broken stdout pipe', opts, async () => {
  const binary = resolveCollectorBinary();

  // Broken stdout pipe (reader closed before collector writes receipt).
  // Full non-blocking stdout pipe is covered via raw POSIX pipe(2) in `SourceNavigationNegativeCLITests.swift`.
  const child = spawn(binary, ['--navigate-source'], { stdio: ['pipe', 'pipe', 'pipe'] });
  child.stdin.on('error', () => {
    // Child may exit before stdin flush completes if stdout breaks early.
  });
  const stderrPromise = collectStream(child.stderr);
  try {
    const stdoutClosed = new Promise<void>((resolve) => child.stdout.once('close', resolve));
    child.stdout.destroy();
    await stdoutClosed;
    const started = performance.now();
    child.stdin.end('{}');
    const exit = await waitForExit(child, 6_000);
    const stderr = await stderrPromise;
    assert.equal(exit.code, 74);
    assert.equal(stderr.length, 0, stderr.toString('utf8'));
    assert.ok(performance.now() - started < 3_000, 'broken stdout did not stop promptly');
  } finally {
    if (child.exitCode === null && child.signalCode === null) {
      child.kill('SIGKILL');
    }
    child.stdin.destroy();
    child.stderr.destroy();
  }
});
