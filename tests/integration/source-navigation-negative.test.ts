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

  // 1 closed fd 0 case: exec 0<&- genuinely closes stdin before exec'ing collector.
  const closedInput = spawnSync('/bin/sh', ['-c', 'exec 0<&- ; exec "$1" --navigate-source', '_', binary], {
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout: 6_000,
    killSignal: 'SIGKILL',
  });
  assert.equal(closedInput.status, 74);
  assert.equal(closedInput.stderr.length, 0, closedInput.stderr.toString('utf8'));
  assertRefusalReceipt(closedInput.stdout, 'input-unavailable');
});

test('navigation CLI enforces stdin timeout and SIGTERM cancellation', opts, async () => {
  const binary = resolveCollectorBinary();

  for (const cancel of [false, true]) {
    const child = spawn(binary, ['--navigate-source'], { stdio: ['pipe', 'pipe', 'pipe'] });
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

    const [stdout, stderr] = await Promise.all([stdoutPromise, stderrPromise]);
    assert.equal(stderr.length, 0, stderr.toString('utf8'));
    assertRefusalReceipt(stdout, 'parent-unavailable');
  } catch (error) {
    if (parent.pid) {
      try {
        process.kill(-parent.pid, 'SIGKILL');
      } catch {
        // Group already exited.
      }
    }
    throw error;
  } finally {
    parent.stdin.destroy();
  }
});

test('navigation CLI fails promptly with exit 74 on broken or full stdout pipes', opts, async () => {
  const binary = resolveCollectorBinary();

  // Case 1: Broken stdout pipe (reader closed before collector writes receipt).
  {
    const child = spawn(binary, ['--navigate-source'], { stdio: ['pipe', 'pipe', 'pipe'] });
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
    }
  }

  // Case 2: Full non-blocking stdout pipe with unread buffer (exit 74 without blocking).
  // Pipe the filler into `/bin/sleep 30` (which never reads fd 0) so no libuv stream
  // ever drains a byte from the kernel pipe buffer before `binary` writes its receipt.
  {
    const fillerScript = [
      'const { spawnSync } = require("node:child_process");',
      'const fs = require("node:fs");',
      'const { performance } = require("node:perf_hooks");',
      '// Accessing process.stdout configures fd 1 with O_NONBLOCK via libuv.',
      'void process.stdout.writable;',
      'const big = Buffer.alloc(4096, 0x78);',
      'const one = Buffer.alloc(1, 0x78);',
      'for (const chunk of [big, one]) {',
      '  while (true) {',
      '    try {',
      '      fs.writeSync(1, chunk);',
      '    } catch (err) {',
      '      if (err && (err.code === "EAGAIN" || err.code === "EWOULDBLOCK")) break;',
      '      throw err;',
      '    }',
      '  }',
      '}',
      'const started = performance.now();',
      'const res = spawnSync(process.argv[1], ["--navigate-source"], {',
      '  input: "{}",',
      '  stdio: ["pipe", 1, "pipe"],',
      '  timeout: 6000,',
      '  killSignal: "SIGKILL",',
      '});',
      'const payload = JSON.stringify({',
      '  status: res.status,',
      '  stderr: res.stderr ? res.stderr.toString("utf8") : "",',
      '  elapsedMs: performance.now() - started,',
      '});',
      'fs.writeSync(3, payload + "\\n");',
      'fs.closeSync(3);',
    ].join('\n');

    const holder = spawn(
      '/bin/sh',
      ['-c', '"$1" -e "$2" "$3" 3>&4 4>&- | { exec 4>&-; exec /bin/sleep 30; }', '_', process.execPath, fillerScript, binary],
      { stdio: ['ignore', 'ignore', 'pipe', 'ignore', 'pipe'], detached: true },
    );
    const holderStderr = holder.stderr;
    const reportStream = holder.stdio[4] as NodeJS.ReadableStream | null;
    assert.ok(holderStderr && reportStream);
    const holderStderrPromise = collectStream(holderStderr);
    try {
      const reportLine = await new Promise<string>((resolve, reject) => {
        const chunks: Buffer[] = [];
        const timer = setTimeout(() => reject(new Error('full-stdout filler timeout')), 10_000);
        const onData = (chunk: Buffer | string) => {
          chunks.push(typeof chunk === 'string' ? Buffer.from(chunk) : chunk);
          const merged = Buffer.concat(chunks);
          const nl = merged.indexOf(0x0a);
          if (nl >= 0) {
            clearTimeout(timer);
            reportStream.off('data', onData);
            resolve(merged.subarray(0, nl).toString('utf8'));
          }
        };
        reportStream.on('data', onData);
        reportStream.once('error', (err) => {
          clearTimeout(timer);
          reject(err);
        });
        reportStream.once('end', () => {
          clearTimeout(timer);
          resolve(Buffer.concat(chunks).toString('utf8').trim());
        });
      });
      if (holder.pid) {
        try {
          process.kill(-holder.pid, 'SIGKILL');
        } catch {
          // Process group already exited.
        }
      }
      await waitForExit(holder, 5_000);
      const holderStderrBuf = await holderStderrPromise;
      assert.ok(reportLine.length > 0, `filler produced no report; stderr=${holderStderrBuf.toString('utf8')}`);
      const report = JSON.parse(reportLine) as {
        status: number | null;
        stderr: string;
        elapsedMs: number;
      };
      assert.equal(report.status, 74);
      assert.equal(report.stderr, '');
      assert.ok(report.elapsedMs < 3_000, `blocked stdout did not stop promptly (${report.elapsedMs}ms)`);
    } finally {
      if (holder.pid && holder.exitCode === null && holder.signalCode === null) {
        try {
          process.kill(-holder.pid, 'SIGKILL');
        } catch {
          // Already exited.
        }
      }
    }
  }
});
