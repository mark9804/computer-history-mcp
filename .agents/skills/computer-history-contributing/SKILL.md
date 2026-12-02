---
name: computer-history-contributing
description: >-
  Project-specific contributor runbook and pitfall catalog for computer-history-mcp.
  Use when developing, refactoring, debugging, or reviewing changes in this repository,
  especially macOS Swift 6 collector runtime/core, CGEventTap and CFRunLoop mechanics,
  policy/protocol SSOT generation, privacy gates, adapters, MCP server hardening,
  and live --debug-trace diagnostics.
---

# Contributing to computer-history-mcp

This skill captures hard-won engineering lessons from building and hardening `computer-history-mcp` (especially the macOS Swift 6 v1 collector, event-driven runtime, privacy gates, and live troubleshooting). It complements [AGENTS.md](../../../AGENTS.md) without repeating the directory map or top-level build commands.

## Core Engineering Discipline

1. **Clarify data and epochs before writing code**: Every capture-side state machine depends on explicit monotonic epochs (`captureEpoch`, `foregroundGeneration`, `focusGeneration`, `policyRevision`, `monitoringGeneration`, `negativeBoundaryEpoch`, `positiveValidationEpoch`). When a race appears, fix the state representation instead of layering ad-hoc boolean flags.
2. **Preserve fail-closed privacy priority**: Never cache an "unlocked / safe" permit across time, never weaken pre-read gates, and preserve boundary precedence (`locked > desktop/AX > secure-input`).
3. **Edit SSOT, never generated artifacts**: Policy definitions live in `src/shared/policy/policy-catalog.json` and wire contracts in `src/shared/protocol/`. Always regenerate and verify with `pnpm schema:check` and `pnpm test:cross`.
4. **Never overwrite a live running native binary**: Check whether `serve` is currently running from `native-bin/computer-history-collector` before running `pnpm build:native` or `scripts/test-acceptance.mjs`.
5. **Keep tests hermetic and warning-free**: Zero `python3`, zero `/bin/sh` wrappers in Swift tests (use `posix_spawn` directly), LF line endings everywhere, deterministic semaphores/fake clocks instead of wall-clock sleeps, zero new Swift 6 or `cargo clippy -D warnings` diagnostics.

## Standard Contribution Workflow

1. **Scope and data model**: Identify which process boundary owns the change (Node Host/Server, native Collector daemon, or isolated AX/UIA session worker) and state the state transitions and invariants up front.
2. **Implement directly**: Avoid speculative abstractions. Keep platform-free state machines in `CollectorCore` (Swift) / `src/shared` (TS) so every subtle branch is unit-testable without live OS permissions.
3. **Run targeted + cross-boundary verification**: Follow [verification-and-debugging.md](./references/verification-and-debugging.md) to run Swift tests, release builds, TS/Node suites, and cross-language fixture parity without disrupting any live daemon.
4. **Run cold-eyes adversarial review before PR**: For non-trivial state-machine, concurrency, RunLoop, IPC, or security changes, run independent review passes auditing for P0/P1/P2 bugs across privacy gates, RunLoop/thread safety, busy-spins, and test determinism until the diff reaches a clean PASS.
5. **Branch and CI hygiene**: Branch from `main`, stage only intended files (watch for untracked local files such as `pnpm-workspace.yaml`), and open a PR targeting `main` (GitHub CI and CodeQL workflows trigger on `main`).

## Progressive Reference Map

Load only the reference file relevant to your task:

| Reference | Load When |
| :--- | :--- |
| [macos-runtime-pitfalls.md](./references/macos-runtime-pitfalls.md) | Editing `CollectorRuntime`, `CollectorEngine`, `CGEventTap`, `CFRunLoop`, `DesktopAssessment`, `AXFieldProvider`, `WorkerManager`, or `SessionTransport`. |
| [policy-and-privacy-gates.md](./references/policy-and-privacy-gates.md) | Editing `policy-catalog.json`, wire schema, browser/private-window gates, Secure Input handling, adapters, `layout-guides/`, or `src/server/`. |
| [verification-and-debugging.md](./references/verification-and-debugging.md) | Building, running test suites, protecting a live daemon, running live AX smoke tests, diagnosing `debug-log/trace-*.jsonl`, or running adversarial reviews. |

## High-Cost Pitfalls at a Glance

| Do Not | Do Instead |
| :--- | :--- |
| Run periodic SkyLight/IOKit `desktopAssessment()` synchronously on `CFRunLoopGetMain` | Run periodic patrol on serial `desktopProbeQueue` and reconcile with `monitoringGeneration` + split negative/positive epochs |
| Fault a `CFMachPort`-valid disabled `CGEventTap` on the first `poll()` tick | Fence events immediately and defer via `TapDisabledGraceWindow` + `RunLoopTurnObserver` so `CFRunLoop` delivers `.tapDisabledByTimeout` vs `.tapDisabledByUserInput` |
| Use `CFRunLoopPerformBlock` to prove `Source1` (`CGEventTap`) had a turn | Observe `kCFRunLoopBeforeWaiting` + `kCFRunLoopAfterWaiting` (`RunLoopTurnObserver`); in worker loops, drain one non-blocking `CFRunLoopRunInMode(.defaultMode, 0, false)` cycle |
| Cast `CFArray` from AX with Swift `as? [AXUIElement]` | Validate `CFGetTypeID(item) == AXUIElementGetTypeID()` via `AXValueCodec.elements` |
| Leave `DispatchSourceRead` active on retired worker stdout after retirement ACK | Cancel/close the read source immediately after ACK so `EV_EOF` cannot spin at 100% CPU |
| Emit premature `secureInputEvent()` before `desktopAssessment()` + `AXIsProcessTrusted()` complete | Resolve desktop/AX first so lock/permission loss is never misattributed or falsely latched as Secure Input |
| Clear `privateWindowActivitySuppressed` on unverified clicks or skip `boundary()` on `application-excluded` | Advance `captureEpoch` through `boundary(..., retireInput: true)` and only clear suppression on `isVerifiedNonPrivateResult` |
| Run `pnpm build:native` while `serve` is executing `native-bin/computer-history-collector` | Build with `swift build -c release --package-path native/macos` and pass `COMPUTER_HISTORY_TEST_FIXTURE_HELPER` to integration tests |
