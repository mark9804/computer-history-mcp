import XCTest
import Foundation
import Darwin
import HistoryContract
@testable import CollectorCore
@testable import CollectorRuntime

final class DualWorkerRuntimeTests: XCTestCase {
    private final class MutableClock: CollectorClock {
        var monotonicMs: Int64
        var unixMs: Int64
        init() {
            let sys = SystemCollectorClock()
            monotonicMs = sys.monotonicMs
            unixMs = sys.unixMs
        }
        func advance(_ deltaMs: Int64) {
            monotonicMs += deltaMs
            unixMs += deltaMs
        }
    }

    private func locateCollectorBinary() -> String? {
        let bundleURL = Bundle(for: Self.self).bundleURL
        let candidates = [
            bundleURL.deletingLastPathComponent().appendingPathComponent("computer-history-collector"),
            bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("computer-history-collector"),
        ]
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        return nil
    }

    private func makeSurfaceTicket(
        policy: CapturePolicy,
        app: ApplicationIdentity,
        serial: Int64 = 1,
        policyRevision: Int64 = 1,
        captureEpoch: Int64 = 1,
        deadlineMs: Int64
    ) -> SurfaceReadTicket {
        let id = WorkerSurfaceIdentity(
            sessionId: "s\(serial)",
            windowId: "w\(serial)",
            nodeId: "n\(serial)",
            surfaceId: "sf\(serial)",
            windowGeneration: serial,
            focusGeneration: serial
        )
        let anchor = SurfaceReadAnchor(
            application: app,
            sessionIdentity: id,
            privateState: "normal",
            focusAbsent: false,
            focusRole: "AXTextArea",
            windowBounds: QuantizedBounds(x: 0, y: 0, width: 800, height: 600)
        )
        return SurfaceReadTicket(
            token: UUID().uuidString,
            policyRevision: policyRevision,
            captureEpoch: captureEpoch,
            policy: policy,
            anchor: anchor,
            deadlineMonotonicMs: deadlineMs,
            maxNodes: 32,
            maxTextUnits: 128
        )
    }

    private func waitForCondition(timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
        return predicate()
    }

    func testCLIOptionsSurfaceWorkerValidationAndMutualExclusion() {
        let token = UUID().uuidString
        setenv("COMPUTER_HISTORY_WORKER_TOKEN", token, 1)
        defer { unsetenv("COMPUTER_HISTORY_WORKER_TOKEN") }

        let ppid = getppid()
        // Invalid flag values and illegal worker flag combinations must ALWAYS fail closed,
        // regardless of TTY state.
        XCTAssertNil(CLIOptions.parse([
            "--ax-worker",
            "--parent-pid", String(ppid),
            "--worker-token", token,
            "--surface-worker", "bogus",
        ]))
        XCTAssertNil(CLIOptions.parse([
            "--ax-worker",
            "--parent-pid", String(ppid),
            "--worker-token", token,
            "--session-worker", "bogus",
        ]))
        XCTAssertNil(CLIOptions.parse([
            "--ax-worker",
            "--parent-pid", String(ppid),
            "--worker-token", token,
            "--synthetic", "bogus",
        ]))
        XCTAssertNil(CLIOptions.parse([
            "--ax-worker",
            "--parent-pid", String(ppid),
            "--worker-token", token,
            "--session-worker", "yes",
            "--surface-worker", "yes",
        ]))
        XCTAssertNil(CLIOptions.parse([
            "--ax-worker",
            "--parent-pid", String(ppid),
            "--worker-token", token,
            "--surface-worker", "yes",
            "--synthetic", "yes",
        ]))

        if isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0 && ppid > 1 {
            let parsed = CLIOptions.parse([
                "--ax-worker",
                "--parent-pid", String(ppid),
                "--worker-token", token,
                "--surface-worker", "yes",
            ])
            XCTAssertNotNil(parsed)
            XCTAssertEqual(parsed?.worker, true)
            XCTAssertEqual(parsed?.surfaceWorker, true)
            XCTAssertEqual(parsed?.sessionWorker, false)
            XCTAssertEqual(parsed?.parentPid, ppid)
        }

        // Daemon modes must reject --surface-worker.
        XCTAssertNil(CLIOptions.parse([
            "--serve",
            "--owner-id", "o", "--instance-id", "i", "--device-id", "d",
            "--surface-worker", "yes",
        ]))
        XCTAssertNil(CLIOptions.parse([
            "--fixture",
            "--owner-id", "o", "--instance-id", "i", "--device-id", "d",
            "--surface-worker", "yes",
        ]))
    }

    func testSurfaceAnchorMatcherBoundsToleranceHMACRoleSubroleAndFailClosedProofs() {
        let key = AnchorTitleHMAC.generateRandomHexKey()
        let app = ApplicationIdentity(applicationId: "test.allowed", processId: 42, processStartTime: "birth")
        let identity = WorkerSurfaceIdentity(
            sessionId: "s", windowId: "w", nodeId: "n", surfaceId: "sf", windowGeneration: 1, focusGeneration: 1
        )
        let titleHmac = AnchorTitleHMAC.digest(title: "Project - Main Window", hexKey: key)

        let focusedAnchor = SurfaceReadAnchor(
            application: app,
            sessionIdentity: identity,
            privateState: "normal",
            focusAbsent: false,
            focusRole: "AXTextArea",
            focusSubrole: "AXStandardTextArea",
            windowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            focusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            windowTitleHmac: titleHmac
        )

        XCTAssertTrue(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 108, y: 96, width: 804, height: 596),
            observedFocusedBounds: QuantizedBounds(x: 124, y: 404, width: 496, height: 104),
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: "AXTextArea",
            observedFocusSubrole: "AXStandardTextArea",
            anchorKeyHex: key
        ))

        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 112, y: 100, width: 800, height: 600),
            observedFocusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: "AXTextArea",
            observedFocusSubrole: "AXStandardTextArea",
            anchorKeyHex: key
        ))

        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            observedWindowTitle: "Other Window",
            observedFocusRole: "AXTextArea",
            observedFocusSubrole: "AXStandardTextArea",
            anchorKeyHex: key
        ))

        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: "AXTextField",
            observedFocusSubrole: "AXStandardTextArea",
            anchorKeyHex: key
        ))
        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: "AXTextArea",
            observedFocusSubrole: nil,
            anchorKeyHex: key
        ))

        let emptyWindowAnchor = SurfaceReadAnchor(
            application: app,
            sessionIdentity: identity,
            privateState: "normal",
            focusAbsent: true,
            windowBounds: nil,
            windowTitleHmac: nil
        )
        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: emptyWindowAnchor,
            observedWindowBounds: nil,
            observedFocusedBounds: nil,
            observedWindowTitle: nil,
            observedFocusRole: nil,
            observedFocusSubrole: nil,
            anchorKeyHex: key
        ))

        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: focusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: QuantizedBounds(x: 120, y: 400, width: 500, height: 100),
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: "AXTextArea",
            observedFocusSubrole: "AXStandardTextArea",
            anchorKeyHex: "invalid-key"
        ))

        let noRoleAnchor = SurfaceReadAnchor(
            application: app,
            sessionIdentity: identity,
            privateState: "normal",
            focusAbsent: false,
            focusRole: nil,
            windowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            windowTitleHmac: titleHmac
        )
        XCTAssertFalse(SurfaceAnchorMatcher.matches(
            expected: noRoleAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: nil,
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: nil,
            observedFocusSubrole: nil,
            anchorKeyHex: key
        ))

        let unfocusedAnchor = SurfaceReadAnchor(
            application: app,
            sessionIdentity: identity,
            privateState: "normal",
            focusAbsent: true,
            windowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            windowTitleHmac: titleHmac
        )
        XCTAssertTrue(SurfaceAnchorMatcher.matches(
            expected: unfocusedAnchor,
            observedWindowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
            observedFocusedBounds: nil,
            observedWindowTitle: "Project - Main Window",
            observedFocusRole: nil,
            observedFocusSubrole: nil,
            anchorKeyHex: key
        ))
    }

    func testRealSurfaceWorkerProcessLaunchResetReusePolicyFenceAndAsyncSIGKILLReap() throws {
        guard let binary = locateCollectorBinary() else {
            throw XCTSkip("computer-history-collector binary not adjacent to test bundle")
        }
        let clock = SystemCollectorClock()
        let key = AnchorTitleHMAC.generateRandomHexKey()
        let manager = SurfaceWorkerManager(executable: binary, anchorKeyHex: key, eventQueue: .main, clock: clock)

        var responses: [SurfaceReadResponse] = []
        manager.onEvent = { [weak manager] in manager?.poll() }
        manager.completed = { responses.append($0) }

        let policy = CapturePolicy(enabled: true, readTimeoutMs: 2_000, captureScope: "window")
        let app = ApplicationIdentity(applicationId: "test.nonexistent.surface", processId: 999_999, processStartTime: "birth-none")
        let ticket1 = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: clock.monotonicMs + 2_000)

        XCTAssertEqual(manager.launch(ticket1), .launched)
        XCTAssertTrue(responses.isEmpty, "launch() must never synchronously invoke completed")
        let pid1 = manager.currentPid
        XCTAssertGreaterThan(pid1, 0)

        XCTAssertTrue(waitForCondition { responses.count == 1 })
        XCTAssertEqual(responses[0].token, ticket1.token)

        // Intra-app idle reset with matching policyRevision keeps pid1 alive (zero posix_spawn churn).
        manager.resetIfIdle(for: app, policy: policy, policyRevision: 1, captureEpoch: 1)
        XCTAssertEqual(manager.currentPid, pid1, "Idle reset must reuse the existing SurfaceReadWorker process")

        // Second request on same app/policy/revision/epoch reuses pid1 and delivers a valid response.
        let ticket2 = makeSurfaceTicket(policy: policy, app: app, serial: 2, deadlineMs: clock.monotonicMs + 2_000)
        XCTAssertEqual(manager.launch(ticket2), .launched)
        XCTAssertEqual(manager.currentPid, pid1, "Second read after idle reset must reuse pid1 without spawning")

        XCTAssertTrue(waitForCondition { responses.count == 2 })
        XCTAssertEqual(responses[1].token, ticket2.token)

        // Policy revision change forces teardown instead of reusing the prior child.
        manager.resetIfIdle(for: app, policy: policy, policyRevision: 2, captureEpoch: 1)
        XCTAssertTrue(waitForCondition(timeout: 2.0) {
            manager.pollReapOnly()
            return manager.readyForRead
        })
        XCTAssertEqual(manager.currentPid, 0)
        errno = 0
        XCTAssertNotEqual(kill(pid1, 0), 0)
        XCTAssertEqual(errno, ESRCH, "Reaped SurfaceReadWorker pid must no longer exist in process table")
    }

    func testSurfaceWorkerManagerDeinitSynchronouslyReapsLiveChildWithoutZombie() throws {
        guard let binary = locateCollectorBinary() else {
            throw XCTSkip("computer-history-collector binary not adjacent to test bundle")
        }
        let clock = SystemCollectorClock()
        let key = AnchorTitleHMAC.generateRandomHexKey()
        let policy = CapturePolicy(enabled: true, readTimeoutMs: 2_000, captureScope: "window")
        let app = ApplicationIdentity(applicationId: "test.nonexistent.surface", processId: 999_999, processStartTime: "birth-none")

        var spawnedPid: pid_t = 0
        autoreleasepool {
            let manager = SurfaceWorkerManager(executable: binary, anchorKeyHex: key, eventQueue: nil, clock: clock)
            let ticket = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: clock.monotonicMs + 2_000)
            XCTAssertEqual(manager.launch(ticket), .launched)
            spawnedPid = manager.currentPid
            XCTAssertGreaterThan(spawnedPid, 0)
            // Wait until the child finishes its first response and sits idle (alive for 65s).
            XCTAssertTrue(waitForCondition { manager.hasReadableOutputForTesting })
            manager.poll()
            XCTAssertEqual(manager.currentPid, spawnedPid, "Child must still be alive & idle before deinit")
        }

        // Immediately upon leaving autoreleasepool, deinit MUST have killed AND synchronously reaped the child.
        errno = 0
        XCTAssertNotEqual(kill(spawnedPid, 0), 0)
        XCTAssertEqual(errno, ESRCH, "SurfaceWorkerManager.deinit must never leave a zombie process")
    }

    func testSurfaceWorkerManagerPollReentrantReplacementWithEOFPreservesNewChild() throws {
        guard let binary = locateCollectorBinary() else {
            throw XCTSkip("computer-history-collector binary not adjacent to test bundle")
        }
        let clock = SystemCollectorClock()
        let key = AnchorTitleHMAC.generateRandomHexKey()
        let manager = SurfaceWorkerManager(executable: binary, anchorKeyHex: key, eventQueue: nil, clock: clock)
        let policy = CapturePolicy(enabled: true, readTimeoutMs: 2_000, captureScope: "window")
        let app = ApplicationIdentity(applicationId: "test.nonexistent.surface", processId: 999_999, processStartTime: "birth-none")

        let ticket1 = makeSurfaceTicket(policy: policy, app: app, serial: 1, policyRevision: 1, captureEpoch: 1, deadlineMs: clock.monotonicMs + 2_000)
        let ticket2 = makeSurfaceTicket(policy: policy, app: app, serial: 2, policyRevision: 1, captureEpoch: 2, deadlineMs: clock.monotonicMs + 2_000)

        var responses: [SurfaceReadResponse] = []
        var pid2: pid_t = 0
        var launch2Outcome: SurfaceLaunchOutcome?

        XCTAssertEqual(manager.launch(ticket1), .launched)
        let pid1 = manager.currentPid
        XCTAssertGreaterThan(pid1, 0)
        // Close child1 stdin so child1 writes response1 AND immediately _exit(0)s (delivering response1 + EOF together).
        manager.closeInputForTesting()
        XCTAssertTrue(waitForCondition { manager.hasReadableOutputForTesting })
        // Wait until child1 actually exits so stdout read sees both response1\n and EOF in the same poll().
        XCTAssertTrue(waitForCondition(timeout: 2.0) {
            // Peek without reaping via waitid(WNOWAIT) so poll() still observes EOF cleanly.
            var siginfo = siginfo_t()
            return waitid(P_PID, id_t(pid1), &siginfo, WEXITED | WNOHANG | WNOWAIT) == 0 && siginfo.si_pid == pid1
        })

        manager.completed = { response in
            responses.append(response)
            if response.token == ticket1.token {
                // Re-entrantly cancel exited pid1 (reaped immediately) and launch pid2.
                manager.cancel()
                launch2Outcome = manager.launch(ticket2)
                pid2 = manager.currentPid
            }
        }

        manager.poll()
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(launch2Outcome, .launched)
        XCTAssertGreaterThan(pid2, 0)
        XCTAssertNotEqual(pid2, pid1)
        XCTAssertEqual(manager.currentPid, pid2, "Old pid1 EOF must never cancel newly launched pid2")

        // pid2 must remain alive and deliver response2 cleanly.
        XCTAssertTrue(waitForCondition { manager.hasReadableOutputForTesting })
        manager.poll()
        XCTAssertEqual(responses.count, 2)
        XCTAssertEqual(responses[1].token, ticket2.token)
        XCTAssertNotEqual(responses[1].surfaceFailure, .providerUnavailable)

        manager.cancel()
        XCTAssertTrue(waitForCondition(timeout: 2.0) {
            manager.pollReapOnly()
            return manager.readyForRead
        })
    }

    func testSurfaceWorkerManagerInvalidKeyImmediateExitAndIdleExpiryDoNotReuseOrLoop() throws {
        guard let binary = locateCollectorBinary() else {
            throw XCTSkip("computer-history-collector binary not adjacent to test bundle")
        }
        let policy = CapturePolicy(enabled: true, readTimeoutMs: 2_000, captureScope: "window")
        let app = ApplicationIdentity(applicationId: "test.nonexistent.surface", processId: 999_999, processStartTime: "birth-none")

        // Subcase 1: Invalid anchorKeyHex fails closed immediately without posix_spawn.
        do {
            let clock = MutableClock()
            let manager = SurfaceWorkerManager(executable: binary, anchorKeyHex: "not-a-valid-hex-key", eventQueue: nil, clock: clock)
            let ticket = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: clock.monotonicMs + 2_000)
            XCTAssertEqual(manager.launch(ticket), .failed)
            XCTAssertEqual(manager.currentPid, 0)
        }

        // Subcase 2: Newly spawned process that exits immediately never returns `.deferredReaping`.
        do {
            let clock = MutableClock()
            let key = AnchorTitleHMAC.generateRandomHexKey()
            let manager = SurfaceWorkerManager(executable: "/usr/bin/true", anchorKeyHex: key, eventQueue: nil, clock: clock)
            var failures: [SurfaceReadResponse] = []
            manager.completed = { failures.append($0) }
            let ticket = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: clock.monotonicMs + 2_000)
            let outcome = manager.launch(ticket)
            XCTAssertNotEqual(outcome, .deferredReaping, "Newly spawned child write failure must return .failed, never .deferredReaping")
            if outcome == .launched {
                XCTAssertTrue(waitForCondition(timeout: 2.0) {
                    manager.poll()
                    return !failures.isEmpty
                })
                XCTAssertEqual(failures.last?.surfaceFailure, .providerUnavailable)
            }
            XCTAssertTrue(waitForCondition(timeout: 2.0) {
                manager.pollReapOnly()
                return manager.readyForRead
            })
        }

        // Subcase 3: Expired 55s idle worker is never reused by resetIfIdle() or launch().
        do {
            let clock = MutableClock()
            let key = AnchorTitleHMAC.generateRandomHexKey()
            let manager = SurfaceWorkerManager(executable: binary, anchorKeyHex: key, eventQueue: nil, clock: clock)
            var responses: [SurfaceReadResponse] = []
            manager.completed = { responses.append($0) }

            let realClock = SystemCollectorClock()
            let ticket1 = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: realClock.monotonicMs + 2_000)
            XCTAssertEqual(manager.launch(ticket1), .launched)
            let pid1 = manager.currentPid
            XCTAssertTrue(waitForCondition { manager.hasReadableOutputForTesting })
            manager.poll()
            XCTAssertEqual(responses.count, 1)
            XCTAssertEqual(manager.currentPid, pid1)

            // Advance parent monotonic clock past the 55s idle cutoff before poll() runs.
            clock.advance(55_000)
            manager.resetIfIdle(for: app, policy: policy, policyRevision: 1, captureEpoch: 1)
            XCTAssertEqual(manager.currentPid, 0, "resetIfIdle must cancel an idle-expired child instead of renewing it")
            XCTAssertTrue(waitForCondition(timeout: 2.0) {
                manager.pollReapOnly()
                return manager.readyForRead
            })

            // Launch again after idle expiry (on a fresh child) and verify launch() also refuses reuse past 55s.
            let ticket2 = makeSurfaceTicket(policy: policy, app: app, serial: 2, deadlineMs: realClock.monotonicMs + 2_000)
            XCTAssertEqual(manager.launch(ticket2), .launched)
            let pid2 = manager.currentPid
            XCTAssertTrue(waitForCondition { manager.hasReadableOutputForTesting })
            manager.poll()
            XCTAssertEqual(responses.count, 2)

            clock.advance(55_000)
            let ticket3 = makeSurfaceTicket(policy: policy, app: app, serial: 3, deadlineMs: realClock.monotonicMs + 2_000)
            let outcome3 = manager.launch(ticket3)
            if outcome3 == .deferredReaping {
                XCTAssertTrue(waitForCondition(timeout: 2.0) {
                    manager.pollReapOnly()
                    return manager.readyForRead
                })
                XCTAssertEqual(manager.launch(ticket3), .launched)
            } else {
                XCTAssertEqual(outcome3, .launched)
            }
            XCTAssertNotEqual(manager.currentPid, pid2, "launch() must not reuse an idle-expired child past 55s")
            manager.cancel()
            XCTAssertTrue(waitForCondition(timeout: 2.0) {
                manager.pollReapOnly()
                return manager.readyForRead
            })
        }
    }

    func testNativeEnvironmentP02SkipsSurfacePollWhenEngineNotRunning() throws {
        guard let binary = locateCollectorBinary() else {
            throw XCTSkip("computer-history-collector binary not adjacent to test bundle")
        }
        let clock = SystemCollectorClock()
        let key = AnchorTitleHMAC.generateRandomHexKey()
        let worker = WorkerManager(executable: binary, fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
        let surfaceWorker = SurfaceWorkerManager(executable: binary, anchorKeyHex: key, eventQueue: nil, clock: clock)
        let env = NativeEnvironment(
            fixture: false,
            scenario: "allowed",
            worker: worker,
            surfaceWorker: surfaceWorker,
            clock: clock,
            desktopProbeRunner: { _ in
                DesktopValidationSnapshot(
                    assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: false),
                    accessibilityTrusted: true
                )
            },
            secureInputProvider: { false }
        )
        defer { env.endMonitoring() }

        var surfaceCallbacks = 0
        surfaceWorker.completed = { _ in surfaceCallbacks += 1 }
        var engineRunning = false
        env.isEngineRunning = { engineRunning }
        _ = env.beginMonitoring()

        let policy = CapturePolicy(enabled: true, readTimeoutMs: 2_000, captureScope: "window")
        let app = ApplicationIdentity(applicationId: "test.nonexistent.surface", processId: 999_999, processStartTime: "birth-none")
        let ticket = makeSurfaceTicket(policy: policy, app: app, serial: 1, deadlineMs: clock.monotonicMs + 2_000)
        XCTAssertEqual(env.launchSurface(ticket), .launched)

        // Wait deterministically until Pipe B actually has readable response bytes queued.
        XCTAssertTrue(waitForCondition { surfaceWorker.hasReadableOutputForTesting })

        // While engineRunning == false, repeated env.poll() calls must NOT drain ready Pipe B bytes.
        for _ in 0..<3 {
            env.poll()
        }
        XCTAssertEqual(surfaceCallbacks, 0, "Pipe B must not deliver ready bytes while engine is paused/not running")

        // Flipping engineRunning = true allows the very next env.poll() to drain Pipe B immediately.
        engineRunning = true
        env.poll()
        XCTAssertEqual(surfaceCallbacks, 1)
        surfaceWorker.cancel()
        XCTAssertTrue(waitForCondition(timeout: 2.0) {
            surfaceWorker.pollReapOnly()
            return surfaceWorker.readyForRead
        })
    }

    func testCollectorDaemonWithSurfaceWorkerDeallocatesCleanlyWithoutRetainCycles() throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer { for fd in inPipe + outPipe where fd >= 0 { close(fd) } }

        let validator = try ContractValidator()
        weak var weakDaemon: CollectorDaemon?
        weak var weakSurfaceWorker: SurfaceWorkerManager?
        weak var weakEnv: NativeEnvironment?

        autoreleasepool {
            let options = CLIOptions.parse([
                "--serve",
                "--owner-id", "test-owner",
                "--instance-id", "test-instance",
                "--device-id", "test-device",
            ])!
            let daemon = CollectorDaemon(
                options: options,
                executable: "/usr/bin/true",
                osSessionId: "test-session",
                validator: validator,
                inputFD: inPipe[0],
                outputFD: outPipe[1],
                eventQueue: nil,
                installSignalSources: false
            )
            weakDaemon = daemon
            weakSurfaceWorker = daemon.surfaceWorker
            weakEnv = daemon.environment
            XCTAssertNotNil(daemon.surfaceWorker)
            XCTAssertTrue(daemon.environment.supportsDualSurfaceWorker)
            daemon.engine.stop("stopped")
        }

        XCTAssertNil(weakDaemon, "CollectorDaemon leaked via retain cycle")
        XCTAssertNil(weakSurfaceWorker, "SurfaceWorkerManager leaked via callback cycle")
        XCTAssertNil(weakEnv, "NativeEnvironment leaked via callback cycle")
    }
}
