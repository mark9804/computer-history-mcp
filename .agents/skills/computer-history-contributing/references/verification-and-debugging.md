# Verification, Live Debugging & Adversarial Review Runbook

Practical commands and operational safeguards for developing and troubleshooting `computer-history-mcp`.

## 1. Live Daemon Protection (Critical Before Building)

Before running `pnpm build:native`, `pnpm build:storage-lock`, `pnpm build`, or `node scripts/test-acceptance.mjs`, check whether a live daemon is running from the repository:

```bash
ps -axo pid,ppid,command | grep -E "computer-history|dsh-computer-access" | grep -v grep
```

If `native-bin/computer-history-collector` or `dist/server/cli.js` is actively running:
- **Do NOT overwrite `native-bin/` or `dist/` in place**. Overwriting an executing Mach-O binary on Apple Silicon can crash the live collector (`SIGBUS` / `SIGKILL` code-signature invalidation) or break worker spawns.
- **Safe workflow while live daemon runs**:
  1. Run unit tests and release builds inside SwiftPM's isolated `.build/` directory:
     ```bash
     swift test --package-path native/macos
     swift build -c release --package-path native/macos
     ```
  2. Run native-fixture integration tests against the `.build/release/` binary directly via `COMPUTER_HISTORY_TEST_FIXTURE_HELPER`:
     ```bash
     HELPER="$(swift build -c release --package-path native/macos --show-bin-path)/computer-history-collector"
     COMPUTER_HISTORY_TEST_FIXTURE_HELPER="$HELPER" node --test \
       tests/integration/source-navigation-negative.test.ts \
       tests/integration/fixture-process.test.ts \
       tests/integration/native-p1.test.ts
     ```
  3. Run read-only checks safely: `pnpm schema:check`, `pnpm typecheck`, `pnpm test:cross`, `pnpm test`.
  4. Only run `pnpm build:native` / `pnpm build` after stopping the live `serve` process (or in a separate worktree).

## 2. Verification Matrix

Run the tiers matching your change:

| Scope | Commands |
| :--- | :--- |
| Fast Swift Core/Runtime loop | `swift test --package-path native/macos` (or `--filter EventDrivenRuntimeTests`) |
| macOS fixture app tests | `swift test --package-path fixtures/macos/app` |
| Protocol / policy SSOT / locales | `pnpm schema:check && node scripts/sync-client-locales.mjs --check` |
| TypeScript & Node regression | `pnpm typecheck && pnpm test && pnpm test:cross` |
| Full offline acceptance (15 stages, overwrites `dist/` & `native-bin/`) | `node scripts/test-acceptance.mjs` |
| Windows Rust workspace | `cargo test --manifest-path native/windows/Cargo.toml --workspace && cargo clippy --manifest-path native/windows/Cargo.toml --workspace --all-targets -- -D warnings` |

### Authorized Live macOS AX Smoke Tests

Live smoke modes (`--authorized-synthetic-ax`, `--authorized-synthetic-multisource`, `--authorized-synthetic-field-policy`, `--authorized-synthetic-layout`) launch `FixtureApp` and read real AX trees:
- Do **not** click, switch apps, or type while they run — losing foreground focus from `FixtureApp` causes false failures.
- In `test-multisource-ax-smoke.mjs` `mode='diff'`, ensure an in-place async fixture mutation occurs after the initial full baseline so unchanged-surface deduplication exercises a real `full -> diff` transition (PR #17).

### Hermetic Test Standards

- Keep tests free of `python3` and avoid `/bin/sh` wrappers in Swift negative tests (`posix_spawn` directly).
- Never use fixed `sleep` durations to assert async drops; synchronize with `DispatchSemaphore` / `Mutex` / `FakeClock`, or enqueue a second probe on the same serial queue so FIFO completion proves the earlier callback already ran.
- Avoid strong `[self]` / `env` captures inside test callbacks so deallocation / retain-cycle assertions remain honest.
- Enforce LF line endings on all source and generated TS output (`.gitattributes`, `tsconfig.build.json`).

## 3. Diagnosing Live Issues with `serve --debug-trace`

Live debug traces write rotating JSONL files (metadata/timings only, never captured text) to:
- macOS: `~/Library/Application Support/computer-history-mcp/debug-log/trace-*.jsonl`

Each line has shape:
```json
{"timeMs":1796165996956,"event":"collector-pause","runId":"...","detail":{"file":"CollectorEngine.swift","line":143,"monotonicMs":3114773701,"pid":53244,"reason":"input-monitoring-disabled","primary":true}}
```

### Quick Triage Script (Read-Only)

```bash
node -e '
const fs = require("fs");
const path = require("path");
const os = require("os");
const dir = path.join(os.homedir(), "Library/Application Support/computer-history-mcp/debug-log");
const files = fs.readdirSync(dir).filter(f => /^trace-\d+\.jsonl$/.test(f)).sort();
const events = [];
for (const f of files) {
  const lines = fs.readFileSync(path.join(dir, f), "utf8").split("\n").filter(Boolean);
  lines.forEach((l, i) => { try { events.push({ f, line: i + 1, ...JSON.parse(l) }); } catch {} });
}
events.sort((a, b) => (a.timeMs || 0) - (b.timeMs || 0));
for (const e of events) {
  if (/pause|fail|reenable|grace|patrol-slow|boundary|timeout|disabled|start|exit/i.test(e.event)) {
    console.log(e.f + ":" + e.line, new Date(e.timeMs).toISOString(), e.event, JSON.stringify(e.detail || {}));
  }
}
const slow = events.filter(e => e.event === "collector-poll-summary").sort((a, b) => (b.detail?.elapsedMs || 0) - (a.detail?.elapsedMs || 0)).slice(0, 10);
console.log("--- Top 10 slow main-loop polls ---");
for (const e of slow) console.log(e.f + ":" + e.line, new Date(e.timeMs).toISOString(), JSON.stringify(e.detail));
'
```

### Key Events to Correlate

- `collector-pause` (`primary: true`, `reason`): Distinguishes `user-paused` from unexpected faults (`input-monitoring-disabled`, `input-monitoring-required`, `read-timeout-exhausted`, `worker-exit-unconfirmed`).
- `collector-poll-summary` (`elapsedMs`, `workerMs`, `activityMs`, `desktopMs`): Measures **main-thread** `NativeEnvironment.poll()` latency (`>= 50ms`). If `elapsedMs` covers the exact `monotonicMs` of `input-activity-failed`, the failure originated inside `poll()` rather than a `CFRunLoop` callback.
- `desktop-patrol-slow` (`elapsedMs`) & `desktop-validation-phase` (`stage`: `session-before`, `registry-before`, `session-after`, `registry-after`, `audit`, `accessibility`): Pinpoints slow WindowServer/IOKit/TCC calls off-main vs on-main.
- `input-activity-tap-disabled-grace` -> `input-activity-tap-reenabled` vs `input-activity-failed`: Confirms whether a WindowServer tap timeout entered the grace window and recovered cleanly via `TapTimeoutRecoveryBudget`.
- `worker-retire-begin` -> `worker-retire-ack` (`healthy: true`) -> `worker-reaped` (`acknowledged: true`, `forced: false`): Confirms clean session-worker retirement on app/private-browser boundaries (1s cadence in an Incognito browser window is expected and fast, ~1-3ms).

## 4. Cold-Eyes Adversarial Review Checklist

Before merging non-trivial changes, run independent read-only review passes (fresh context, no author assumptions) grading findings as **P0** (security/privacy leak, UAF, crash), **P1** (state-machine bug, race, bypass, spin loop), or **P2** (priority edge case, test gap, diagnostic inaccuracy):

1. **Privacy & Epoch Fencing**: Can any stale async probe, pre-queued HID event, missed `NSWorkspace` activation, or synchronous re-entrancy cross a lock, Secure Input, private-browser, or policy boundary?
2. **Concurrency & RunLoop Order**: Is every background-queue call genuinely thread-safe? Can `deinit` ever execute off-main? Does any `CFRunLoop` observer/block/Source1 ordering allow a timer or burst to preempt a queued Mach port?
3. **Liveness & Wakeups**: Can any state leave `nextWakeDeadlineMs <= now` (1ms spin), drop `onWakeup()`, starve `secure-input-cleared`, or leave a suspended `DispatchSource` uncanceled?
4. **Error Precedence**: Does a secondary fault (e.g., 4th-timeout exhaustion, TCC revocation, or Secure Input during lock screen) ever overwrite the true primary pause reason?
5. **Test Faithfulness**: Do tests exercise real production paths (not mocked-away bypasses) without sleeps or retain cycles?
