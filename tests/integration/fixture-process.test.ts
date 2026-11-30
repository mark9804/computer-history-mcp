import assert from 'node:assert/strict';
import { execFileSync, spawn, type ChildProcessByStdio } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { realpathSync } from 'node:fs';
import type { Readable, Writable } from 'node:stream';
import test, { type TestContext } from 'node:test';
import { performance } from 'node:perf_hooks';

// Synthetic subprocess checks. Never launches --serve or reads live AX/TCC.
// Includes an inert session-worker retirement before any read ticket or listener.

const rawHelperPath = process.env.COMPUTER_HISTORY_TEST_FIXTURE_HELPER ?? process.env.DSH_TEST_FIXTURE_HELPER;
const opts = { skip: process.platform !== 'darwin' || !rawHelperPath, timeout: 60_000 };

type WireFrame = Record<string, any>;

function resolveCollectorBinary(): string {
  assert.ok(rawHelperPath, 'set COMPUTER_HISTORY_TEST_FIXTURE_HELPER to run synthetic fixture process tests');
  return realpathSync(rawHelperPath);
}

function listChildren(pid: number): number[] {
  const output = execFileSync('/bin/ps', ['-axo', 'pid=,ppid='], { encoding: 'utf8' });
  const result: number[] = [];
  for (const line of output.split('\n')) {
    const parts = line.trim().split(/\s+/);
    if (parts.length === 2 && Number(parts[1]) === pid) {
      result.push(Number(parts[0]));
    }
  }
  return result;
}

function isProcessGone(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return false;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'ESRCH';
  }
}

async function sleep(ms: number): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitForWorkerStart(parentPid: number, timeoutMs = 2_000): Promise<number> {
  const deadline = performance.now() + timeoutMs;
  while (performance.now() < deadline) {
    const found = listChildren(parentPid);
    if (found.length > 0) return found[0]!;
    await sleep(10);
  }
  throw new Error('synthetic child was not started');
}

async function waitForProcessGone(pid: number, timeoutMs = 2_000): Promise<void> {
  const deadline = performance.now() + timeoutMs;
  while (performance.now() < deadline) {
    if (isProcessGone(pid)) return;
    await sleep(10);
  }
  assert.ok(isProcessGone(pid), `process ${pid} survived timeout`);
}

class SyntheticFixture {
  readonly owner = randomUUID();
  readonly instance = randomUUID();
  readonly frames: WireFrame[] = [];
  readonly proc: ChildProcessByStdio<Writable, Readable, Readable>;

  private buffer = Buffer.alloc(0);
  private queued: WireFrame[] = [];
  private waiters: Array<{ resolve: (frame: WireFrame) => void; reject: (err: Error) => void }> = [];
  private stderrChunks: Buffer[] = [];
  private exited = false;
  private stdoutEnded = false;
  private streamError: Error | null = null;
  private exitPromise: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;
  private stderrDone: Promise<Buffer>;

  private constructor(binary: string, scenario: string, lock?: string) {
    const args = [
      '--fixture',
      '--owner-id',
      this.owner,
      '--instance-id',
      this.instance,
      '--device-id',
      'fixture-device',
      '--fixture-scenario',
      scenario,
    ];
    if (lock) {
      args.push('--fixture-lock-id', lock);
    }
    this.proc = spawn(binary, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    this.proc.stdin.on('error', () => {
      // Backpressure/exit tests may observe EPIPE when child exits first.
    });
    this.exitPromise = new Promise((resolve, reject) => {
      this.proc.once('error', (err) => {
        this.failStream(err);
        reject(err);
      });
      this.proc.once('exit', (code, signal) => {
        this.exited = true;
        resolve({ code, signal });
      });
    });
    // Prevent unhandled rejection when a startup spawn error surfaces through wait().
    this.exitPromise.catch(() => {});
    this.stderrDone = new Promise((resolve) => {
      this.proc.stderr.on('data', (chunk: Buffer) => this.stderrChunks.push(chunk));
      this.proc.stderr.once('error', () => resolve(Buffer.concat(this.stderrChunks)));
      this.proc.stderr.once('end', () => resolve(Buffer.concat(this.stderrChunks)));
    });
    this.proc.stdout.once('error', (err) => {
      this.failStream(err);
    });
    this.proc.stdout.once('end', () => {
      this.stdoutEnded = true;
      if (this.queued.length === 0) {
        const err = this.streamError ?? new Error('fixture stdout ended before expected frame');
        while (this.waiters.length > 0) {
          this.waiters.shift()!.reject(err);
        }
      }
    });
    this.proc.stdout.on('data', (chunk: Buffer) => {
      if (this.streamError) return;
      try {
        this.buffer = Buffer.concat([this.buffer, chunk]);
        assert.ok(this.buffer.length <= 524_288, `stdout buffer overflow: ${this.buffer.length}`);
        while (true) {
          const nl = this.buffer.indexOf(0x0a);
          if (nl < 0) break;
          const line = this.buffer.subarray(0, nl);
          this.buffer = this.buffer.subarray(nl + 1);
          assert.ok(line.length + 1 <= 65_536, `wire frame too large: ${line.length + 1}`);
          const frame = JSON.parse(line.toString('utf8')) as WireFrame;
          assert.ok(['hello', 'configured', 'state', 'observation', 'error'].includes(frame.type), `unexpected type: ${frame.type}`);
          if (frame.type === 'observation') {
            assert.equal(frame.eventId, `${this.instance}:${frame.seq}`);
            assert.equal(frame.actor, 'unknown');
          }
          if (this.waiters.length > 0) {
            this.waiters.shift()!.resolve(frame);
          } else {
            this.queued.push(frame);
          }
        }
      } catch (err) {
        this.failStream(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  private failStream(err: Error): void {
    if (!this.streamError) {
      this.streamError = err;
    }
    while (this.waiters.length > 0) {
      this.waiters.shift()!.reject(this.streamError);
    }
  }

  static async start(t: TestContext, binary: string, scenario = 'allowed', lock?: string): Promise<SyntheticFixture> {
    const fixture = new SyntheticFixture(binary, scenario, lock);
    t.after(() => fixture.forceClose());
    await fixture.wait((frame) => frame.type === 'hello');
    return fixture;
  }

  forceClose(): void {
    if (!this.exited && this.proc.exitCode === null && this.proc.signalCode === null) {
      try {
        this.proc.kill('SIGKILL');
      } catch {
        // Process already exited.
      }
    }
    this.proc.stdin.destroy();
    this.proc.stdout.destroy();
    this.proc.stderr.destroy();
  }

  send(kind: string, fields: Record<string, unknown> = {}): string {
    const requestId = randomUUID();
    const body = {
      protocolVersion: 1,
      type: kind,
      requestId,
      ownerId: this.owner,
      instanceId: this.instance,
      policyRevision: 1,
      ...fields,
    };
    this.proc.stdin.write(`${JSON.stringify(body)}\n`);
    return requestId;
  }

  async configure(options: { allowed?: boolean; enabled?: boolean; timeout?: number } = {}): Promise<void> {
    const { allowed = true, enabled = true, timeout = 500 } = options;
    const requestId = this.send('configure', {
      policy: {
        enabled,
        allowedApplicationIds: allowed ? ['test.allowed'] : ['other.app'],
        maxTextCodeUnits: 128,
        maxPending: 8,
        debounceMs: 10,
        maxWaitMs: 50,
        readTimeoutMs: timeout,
      },
    });
    await this.wait((frame) => frame.type === 'configured' && frame.requestId === requestId);
  }

  async control(command: string, lease = 3_000): Promise<WireFrame> {
    const requestId = this.send('control', { command, leaseDurationMs: lease });
    return await this.wait((frame) => frame.requestId === requestId && (frame.type === 'state' || frame.type === 'error'));
  }

  private async readOne(timeoutMs: number): Promise<WireFrame> {
    if (this.queued.length > 0) {
      const frame = this.queued.shift()!;
      this.frames.push(frame);
      return frame;
    }
    if (this.streamError) {
      throw this.streamError;
    }
    if (this.stdoutEnded) {
      throw new Error('fixture stdout ended');
    }
    const frame = await new Promise<WireFrame>((resolve, reject) => {
      const waiter = {
        resolve: (value: WireFrame) => {
          clearTimeout(timer);
          resolve(value);
        },
        reject: (err: Error) => {
          clearTimeout(timer);
          reject(err);
        },
      };
      const timer = setTimeout(() => {
        const idx = this.waiters.indexOf(waiter);
        if (idx >= 0) this.waiters.splice(idx, 1);
        reject(new Error('synthetic fixture timeout'));
      }, Math.max(1, timeoutMs));
      this.waiters.push(waiter);
    });
    this.frames.push(frame);
    return frame;
  }

  async wait(predicate: (frame: WireFrame) => boolean, timeoutMs = 3_000): Promise<WireFrame> {
    const deadline = performance.now() + timeoutMs;
    while (true) {
      const frame = await this.readOne(deadline - performance.now());
      if (predicate(frame)) return frame;
    }
  }

  async text(): Promise<WireFrame> {
    return await this.wait((frame) => frame.payload?.kind === 'text.snapshot');
  }

  async waitExit(timeoutMs = 2_000): Promise<{ code: number | null; signal: NodeJS.Signals | null }> {
    let timer: NodeJS.Timeout | undefined;
    try {
      return await Promise.race([
        this.exitPromise,
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error('fixture waitExit timeout')), timeoutMs);
        }),
      ]);
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  async finish(options: { eof?: boolean; expectEmptyStderr?: boolean } = {}): Promise<void> {
    const { eof = false, expectEmptyStderr = true } = options;
    try {
      if (!this.exited) {
        if (eof) {
          this.proc.stdin.end();
        } else {
          await this.control('stop');
        }
        const exit = await this.waitExit(2_000);
        assert.equal(exit.code, 0);
      } else {
        await this.exitPromise;
      }
      // Resume stdout in case a test paused it for backpressure so process pipes drain cleanly.
      this.proc.stdout.resume();
      const stderr = await this.stderrDone;
      if (expectEmptyStderr) {
        assert.equal(stderr.length, 0, `unexpected stderr: ${stderr.toString('utf8')}`);
      }
    } finally {
      this.forceClose();
    }
  }
}

test('synthetic fixture scenarios cover text, context, gaps, locked/unknown, empty, partial/value, pause/resume, and policy gates', opts, async (t) => {
  const binary = resolveCollectorBinary();

  // 1. Allowed text + context.changed ordering + heartbeat stamp parity.
  {
    const f = await SyntheticFixture.start(t, binary, 'allowed');
    assert.equal(f.frames[0]?.type, 'hello');
    await f.configure();
    assert.equal((await f.control('start')).state, 'running');
    const text = await f.text();
    assert.equal(text.payload.text, 'Synthetic \u{1f9ea} text');
    assert.equal(text.payload.range.length, 17);
    assert.equal(text.target.identity.deviceId, 'fixture-device');
    const previous = f.frames[f.frames.length - 2];
    assert.equal(previous?.payload?.kind, 'context.changed');
    assert.deepEqual(previous?.stamp, text.stamp);
    assert.deepEqual(previous?.target, text.target);
    assert.deepEqual((await f.control('heartbeat')).stamp, text.stamp);
    await f.finish();
  }

  // 2-6. Gap scenarios emit gap and never emit text.snapshot.
  for (const [scenario, allowed] of [
    ['allowed', false],
    ['sensitive', true],
    ['browser', true],
    ['focus-loss', true],
    ['readerror', true],
  ] as const) {
    const f = await SyntheticFixture.start(t, binary, scenario);
    await f.configure({ allowed });
    await f.control('start');
    await f.wait((frame) => frame.payload?.kind === 'gap');
    assert.equal(f.frames.some((frame) => frame.payload?.kind === 'text.snapshot'), false);
    await f.finish();
  }

  // 7-8. Locked & unknown desktop states pause immediately with zero children.
  for (const scenario of ['locked', 'unknown']) {
    const f = await SyntheticFixture.start(t, binary, scenario);
    await f.configure();
    assert.equal((await f.control('start')).state, 'paused');
    assert.deepEqual(listChildren(f.proc.pid!), []);
    await f.finish();
  }

  // 9. Successful initial empty read emits context.changed without blank text.snapshot or gap.
  {
    const f = await SyntheticFixture.start(t, binary, 'empty');
    await f.configure();
    await f.control('start');
    await f.wait((frame) => frame.payload?.kind === 'context.changed');
    assert.equal((await f.control('heartbeat')).state, 'running');
    assert.equal(
      f.frames.some((frame) => frame.payload?.kind === 'text.snapshot' || frame.payload?.kind === 'gap'),
      false,
    );
    await f.finish();
  }

  // 10-11. Partial and value scenarios.
  for (const scenario of ['partial', 'value']) {
    const f = await SyntheticFixture.start(t, binary, scenario);
    await f.configure();
    await f.control('start');
    const payload = (await f.text()).payload;
    if (scenario === 'partial') {
      assert.equal(payload.scope, 'accessible-range');
      assert.equal(payload.coverage.status, 'partial');
    }
    await f.finish();
  }

  // 12. Pause fences heartbeats/workers/start until explicit resume.
  {
    const f = await SyntheticFixture.start(t, binary, 'allowed');
    await f.configure();
    await f.control('start');
    await f.text();
    await f.control('pause');
    const before = f.frames.length;
    for (let i = 0; i < 3; i++) {
      assert.equal((await f.control('heartbeat')).state, 'paused');
    }
    assert.equal(
      f.frames.slice(before).some((frame) => frame.payload?.kind === 'text.snapshot'),
      false,
    );
    assert.deepEqual(listChildren(f.proc.pid!), []);
    assert.equal((await f.control('start')).state, 'paused');
    assert.equal((await f.control('resume')).state, 'running');
    await f.text();
    await f.finish();
  }

  // 13. Disabled policy refuses start with permission-denied and zero children.
  {
    const f = await SyntheticFixture.start(t, binary, 'allowed');
    await f.configure({ enabled: false });
    assert.equal((await f.control('start')).code, 'permission-denied');
    assert.deepEqual(listChildren(f.proc.pid!), []);
    await f.finish();
  }
});

test('synthetic workerhang boundaries, timeout, invalid control, orphan watchdog, backpressure, lock contention, and inert session retirement', opts, async (t) => {
  const binary = resolveCollectorBinary();

  // 14-17. Hung worker reaped on EOF, stop, pause, and lease expiry.
  for (const boundary of ['eof', 'stop', 'pause', 'lease'] as const) {
    const f = await SyntheticFixture.start(t, binary, 'workerhang');
    await f.configure({ timeout: 5_000 });
    await f.control('start', boundary === 'lease' ? 300 : 3_000);
    const childPid = await waitForWorkerStart(f.proc.pid!);
    const started = performance.now();
    if (boundary === 'eof') {
      await f.finish({ eof: true });
    } else if (boundary === 'lease') {
      await f.wait((frame) => frame.state === 'stopped');
      assert.equal((await f.waitExit(2_000)).code, 0);
      await f.finish();
    } else if (boundary === 'pause') {
      assert.equal((await f.control('pause')).state, 'paused');
      assert.ok(isProcessGone(childPid), 'worker survived pause');
      await f.finish();
    } else {
      await f.finish();
    }
    assert.ok(performance.now() - started < 2_000, `boundary ${boundary} took too long`);
    assert.ok(isProcessGone(childPid), `worker survived boundary ${boundary}`);
  }

  // 18. Hung worker hits readTimeoutMs and emits timeout gap while reaping child.
  {
    const f = await SyntheticFixture.start(t, binary, 'workerhang');
    await f.configure({ timeout: 200 });
    await f.control('start');
    const childPid = await waitForWorkerStart(f.proc.pid!);
    await f.wait((frame) => frame.payload?.reason === 'timeout');
    assert.ok(isProcessGone(childPid), 'worker survived timeout');
    await f.finish();
  }

  // 19. Owner swap, invalid lease duration, and unsupported protocolVersion are rejected cleanly.
  {
    const f = await SyntheticFixture.start(t, binary, 'allowed');
    await f.configure();
    const ownerSwapReq = f.send('control', { command: 'start', leaseDurationMs: 1_000, ownerId: 'other-owner' });
    assert.equal((await f.wait((frame) => frame.requestId === ownerSwapReq)).code, 'permission-denied');
    f.send('control', { command: 'start', leaseDurationMs: 30_001 });
    assert.equal((await f.wait((frame) => frame.type === 'error')).code, 'invalid-message');
    f.proc.stdin.write('{"protocolVersion":999,"type":"control"}\n');
    assert.equal((await f.wait((frame) => frame.type === 'error')).code, 'unsupported-version');
    assert.deepEqual(listChildren(f.proc.pid!), []);
    await f.finish();
  }

  // 20. SIGKILL parent triggers orphan watchdog in hung child worker.
  {
    const f = await SyntheticFixture.start(t, binary, 'workerhang');
    await f.configure({ timeout: 5_000 });
    await f.control('start');
    const childPid = await waitForWorkerStart(f.proc.pid!);
    f.proc.kill('SIGKILL');
    await f.waitExit(2_000);
    await waitForProcessGone(childPid, 2_000);
    await f.finish();
  }

  // 21. Unread stdout backpressure exits collector cleanly with code 74.
  {
    const f = await SyntheticFixture.start(t, binary, 'allowed');
    await f.configure();
    // Stop reading stdout so collector outbound pipe fills up.
    f.proc.stdout.pause();
    const frame = `${JSON.stringify({
      protocolVersion: 1,
      type: 'control',
      requestId: 'pressure',
      ownerId: f.owner,
      instanceId: f.instance,
      policyRevision: 1,
      command: 'heartbeat',
      leaseDurationMs: 1_000,
    })}\n`;
    const batch = Buffer.from(frame.repeat(32));
    let exited = false;
    const exitPromise = f.waitExit(4_000).then((res) => {
      exited = true;
      return res;
    });
    const exitSettled = exitPromise.then(() => undefined, () => undefined);
    const deadline = performance.now() + 2_500;
    while (!exited && performance.now() < deadline) {
      if (!f.proc.stdin.writable) break;
      const ok = f.proc.stdin.write(batch);
      if (!ok) {
        let onDrain: (() => void) | undefined;
        try {
          await Promise.race([
            new Promise<void>((resolve) => {
              onDrain = resolve;
              f.proc.stdin.once('drain', resolve);
            }),
            exitSettled,
            sleep(20),
          ]);
        } finally {
          if (onDrain) f.proc.stdin.off('drain', onDrain);
        }
      } else {
        await sleep(1);
      }
    }
    const exit = await exitPromise;
    assert.equal(exit.code, 74);
    assert.deepEqual(listChildren(f.proc.pid!), []);
    await f.finish();
  }

  // 22. Duplicate --fixture-lock-id emits hello then fails fast with exit 73.
  {
    const lock = `process-test-${randomUUID()}`;
    const first = await SyntheticFixture.start(t, binary, 'allowed', lock);
    const second = await SyntheticFixture.start(t, binary, 'allowed', lock);
    const secondExit = await second.waitExit(2_000);
    assert.equal(secondExit.code, 73);
    await second.finish();
    await first.finish({ eof: true });
  }

  // 23. Inert --session-worker retirement ACK + debug stages + _exit(0) without read ticket or input tap.
  {
    const sessionToken = randomUUID();
    const retireToken = randomUUID();
    const worker = spawn(
      binary,
      [
        '--ax-worker',
        '--parent-pid',
        String(process.pid),
        '--worker-token',
        sessionToken,
        '--session-worker',
        'yes',
      ],
      {
        stdio: ['pipe', 'pipe', 'pipe'],
        env: {
          PATH: '/usr/bin:/bin',
          COMPUTER_HISTORY_WORKER_TOKEN: sessionToken,
          COMPUTER_HISTORY_DEBUG: '1',
        },
      },
    );
    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];
    worker.stdin.on('error', () => {
      // Child may exit before stdin flush completes if startup fails.
    });
    worker.stdout.on('data', (chunk: Buffer) => stdoutChunks.push(chunk));
    worker.stderr.on('data', (chunk: Buffer) => stderrChunks.push(chunk));
    const stdoutDone = new Promise<Buffer>((resolve) => worker.stdout.once('end', () => resolve(Buffer.concat(stdoutChunks))));
    const stderrDone = new Promise<Buffer>((resolve) => worker.stderr.once('end', () => resolve(Buffer.concat(stderrChunks))));
    try {
      // Keep stdin open until worker drains ACK and exits; EOF is a distinct boundary.
      worker.stdin.write(`${JSON.stringify({ retire: retireToken, sessionToken })}\n`);
      const exit = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolve, reject) => {
        const timer = setTimeout(() => {
          worker.kill('SIGKILL');
          reject(new Error('inert session worker retire timeout'));
        }, 3_000);
        worker.once('error', (err) => {
          clearTimeout(timer);
          reject(err);
        });
        worker.once('exit', (code, signal) => {
          clearTimeout(timer);
          resolve({ code, signal });
        });
      });
      const [stdout, stderr] = await Promise.all([stdoutDone, stderrDone]);
      assert.equal(exit.code, 0);
      assert.deepEqual(JSON.parse(stdout.toString('utf8')), {
        retired: retireToken,
        sessionToken,
        inputHealthy: true,
      });
      const stages = new Set(
        stderr
          .toString('utf8')
          .split('\n')
          .filter(Boolean)
          .map((line) => (JSON.parse(line) as { code: string }).code),
      );
      for (const expected of [
        'session-retire-received',
        'session-retire-input-ended',
        'session-retire-observer-detached',
        'session-retire-written',
      ]) {
        assert.ok(stages.has(expected), `missing debug stage ${expected}: ${JSON.stringify([...stages])}`);
      }
      for (const stage of stages) {
        assert.equal(stage.includes('input-text-tap') || stage === 'session-read-end', false, `unexpected stage: ${stage}`);
      }
    } finally {
      if (worker.exitCode === null && worker.signalCode === null) {
        worker.kill('SIGKILL');
      }
      worker.stdin.destroy();
      worker.stdout.destroy();
      worker.stderr.destroy();
    }
  }
});
