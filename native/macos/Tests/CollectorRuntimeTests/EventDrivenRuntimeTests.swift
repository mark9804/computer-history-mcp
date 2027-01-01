import XCTest
import Foundation
import Darwin
import ApplicationServices
import Synchronization
import HistoryContract
@testable import CollectorCore
@testable import CollectorRuntime

final class EventDrivenRuntimeTests: XCTestCase {
    private func makeOptions(fixture: Bool = true, scenario: String = "allowed") -> CLIOptions {
        var args = [
            fixture ? "--fixture" : "--serve",
            "--owner-id", "test-owner",
            "--instance-id", "test-instance",
            "--device-id", "test-device",
        ]
        if fixture {
            args.append(contentsOf: ["--fixture-scenario", scenario])
        }
        return CLIOptions.parse(args)!
    }

    func testCollectorDaemonDeallocatesCleanlyWithoutRetainCycles() throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer {
            for fd in inPipe + outPipe where fd >= 0 { close(fd) }
        }
        let validator = try ContractValidator()
        weak var weakDaemon: CollectorDaemon?
        weak var weakEngine: CollectorEngine?
        weak var weakEnv: NativeEnvironment?
        weak var weakWorker: WorkerManager?
        weak var weakOutput: BoundedOutput?

        autoreleasepool {
            let daemon = CollectorDaemon(
                options: makeOptions(),
                executable: "/usr/bin/true",
                osSessionId: "test-session",
                validator: validator,
                inputFD: inPipe[0],
                outputFD: outPipe[1],
                eventQueue: nil,
                installSignalSources: false
            )
            weakDaemon = daemon
            weakEngine = daemon.engine
            weakEnv = daemon.environment
            weakWorker = daemon.worker
            weakOutput = daemon.output

            daemon.output.enqueue(CollectorEngine.helloMessage(instanceId: "test-instance", fixture: true))
            daemon.engine.stop("stopped")
            daemon.output.flush()
        }

        XCTAssertNil(weakDaemon, "CollectorDaemon leaked via retain cycle")
        XCTAssertNil(weakEngine, "CollectorEngine leaked via callback cycle")
        XCTAssertNil(weakEnv, "NativeEnvironment leaked via callback cycle")
        XCTAssertNil(weakWorker, "WorkerManager leaked via callback cycle")
        XCTAssertNil(weakOutput, "BoundedOutput leaked via callback cycle")
    }

    func testParentDeathShortCircuitsStdinDrainWithoutAppendingErrorFrame() throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer {
            for fd in inPipe + outPipe where fd >= 0 { close(fd) }
        }

        // Write malformed JSON onto stdin before parent-death is observed.
        // Parent death must stop immediately without draining stdin or emitting an error frame.
        let malformed = Data("not-valid-json\n".utf8)
        _ = malformed.withUnsafeBytes { Darwin.write(inPipe[1], $0.baseAddress, $0.count) }

        let validator = try ContractValidator()
        let daemon = CollectorDaemon(
            options: makeOptions(),
            executable: "/usr/bin/true",
            osSessionId: "test-session",
            validator: validator,
            inputFD: inPipe[0],
            outputFD: outPipe[1],
            eventQueue: nil,
            installSignalSources: false
        )
        daemon.handleParentExitAndDrain(parentAlive: false)
        XCTAssertTrue(daemon.engine.shouldExit)
        XCTAssertEqual(daemon.engine.state, "stopped")

        close(outPipe[1]); outPipe[1] = -1
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(outPipe[0], &chunk, chunk.count)
            if n <= 0 { break }
            collected.append(contentsOf: chunk.prefix(n))
        }
        let lines = collected.split(separator: 10).map { Data($0) }
        let frames = try lines.map { try JSONValue.parse($0) }
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?["type"], .string("state"))
        XCTAssertEqual(frames.first?["state"], .string("stopped"))
        XCTAssertEqual(frames.first?["reason"], .string("parent-death"))
        XCTAssertFalse(frames.contains { $0["type"] == .string("error") },
                       "Parent death must short-circuit stdin drain and never append an error frame")
    }

    func testIdleFixtureDaemonUsesEventDrivenWakeupsNot100HzPolling() throws {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer {
            for fd in inPipe + outPipe where fd >= 0 { close(fd) }
        }
        let validator = try ContractValidator()
        let daemon = CollectorDaemon(
            options: makeOptions(fixture: true, scenario: "allowed"),
            executable: "/usr/bin/true",
            osSessionId: "test-session",
            validator: validator,
            inputFD: inPipe[0],
            outputFD: outPipe[1],
            eventQueue: .main,
            installSignalSources: false
        )

        // Schedule a configure (disabled) then stop after 1.2s on a background
        // queue so the main run loop sits idle between owner messages.
        let writerQueue = DispatchQueue(label: "test-idle-daemon-writer")
        let configureFrame = try validator.encodeFrame(.object([
            "protocolVersion": .number(1),
            "type": .string("configure"),
            "requestId": .string("cfg-1"),
            "ownerId": .string("test-owner"),
            "instanceId": .string("test-instance"),
            "policyRevision": .number(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(CapturePolicy(enabled: false))),
        ]))
        let stopFrame = try validator.encodeFrame(.object([
            "protocolVersion": .number(1),
            "type": .string("control"),
            "requestId": .string("stop-1"),
            "ownerId": .string("test-owner"),
            "instanceId": .string("test-instance"),
            "policyRevision": .number(1),
            "command": .string("stop"),
            "leaseDurationMs": .number(10_000),
        ]))
        let writeFD = inPipe[1]
        _ = configureFrame.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
        let stopWorkItem = DispatchWorkItem {
            _ = stopFrame.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
        }
        defer {
            // Cancel and drain the writer queue before the outer defer closes `inPipe[1]`
            // so an early exit can never write into a closed/reused FD.
            stopWorkItem.cancel()
            writerQueue.sync {}
        }
        writerQueue.asyncAfter(deadline: .now() + .milliseconds(1_200), execute: stopWorkItem)

        let exitCode = daemon.run()
        XCTAssertEqual(exitCode, 0)
        // Legacy 10ms repeating timer would wake ~120 times over 1.2s;
        // event-driven sources should wake only for initial step + configure + stop.
        XCTAssertLessThan(daemon.wakeCount, 15, "Event-driven idle daemon woke \(daemon.wakeCount) times over 1.2s")
    }

    func testInputActivityCoarseThrottlePreservesSecurityAndCrossPidTransitions() {
        var throttle = InputActivityCoarseThrottle(windowNanoseconds: 40_000_000)
        let t0: UInt64 = 1_000_000_000

        // First scroll event is never dropped.
        XCTAssertFalse(throttle.shouldDrop(category: .scrollSample, targetPid: 42, nowNanoseconds: t0))
        throttle.recordAdmitted(category: .scrollSample, targetPid: 42, nowNanoseconds: t0)

        // Rapid same-PID scroll and drag inside 40ms window are throttled.
        XCTAssertTrue(throttle.shouldDrop(category: .scrollSample, targetPid: 42, nowNanoseconds: t0 + 10_000_000))
        XCTAssertTrue(throttle.shouldDrop(category: .dragSample, targetPid: 42, nowNanoseconds: t0 + 39_999_999))

        // Discrete user actions (pointerRelease, shortcutPress) are never throttled.
        XCTAssertFalse(throttle.shouldDrop(category: .pointerRelease, targetPid: 42, nowNanoseconds: t0 + 1_000_000))
        XCTAssertFalse(throttle.shouldDrop(category: .shortcutPress, targetPid: 42, nowNanoseconds: t0 + 1_000_000))

        // Different PID immediately bypasses throttle so app switches are never delayed.
        XCTAssertFalse(throttle.shouldDrop(category: .scrollSample, targetPid: 99, nowNanoseconds: t0 + 5_000_000))

        // At exact 40ms boundary, same-PID event is admitted again.
        XCTAssertFalse(throttle.shouldDrop(category: .scrollSample, targetPid: 42, nowNanoseconds: t0 + 40_000_000))

        // Epoch reset immediately clears throttle state.
        throttle.reset()
        XCTAssertFalse(throttle.shouldDrop(category: .scrollSample, targetPid: 42, nowNanoseconds: t0 + 1_000_000))
    }

    func testTapTimeoutRecoveryBudgetBoundsRetriesToThreePerSlidingWindow() {
        var budget = TapTimeoutRecoveryBudget(maxRecoveries: 3, windowNanoseconds: 60_000_000_000)
        let sec: UInt64 = 1_000_000_000
        XCTAssertTrue(budget.allowRecovery(nowNanoseconds: 10 * sec))
        XCTAssertTrue(budget.allowRecovery(nowNanoseconds: 20 * sec))
        XCTAssertTrue(budget.allowRecovery(nowNanoseconds: 30 * sec))
        XCTAssertFalse(budget.allowRecovery(nowNanoseconds: 69 * sec), "4th timeout within 60s must fail closed")
        // Once the 1st attempt ages past 60s, one slot opens; the 5th is still blocked until attempt 2 ages out.
        XCTAssertTrue(budget.allowRecovery(nowNanoseconds: 70 * sec))
        XCTAssertFalse(budget.allowRecovery(nowNanoseconds: 75 * sec))
        budget.reset()
        XCTAssertTrue(budget.allowRecovery(nowNanoseconds: 76 * sec))
    }

    func testWorkerPipeFrameSinglePassDecodeAndPOSIXWaitStatus() throws {
        // Control notices require session == true.
        if case .secureInput = WorkerPipeFrame.parse(Data("{\"secureInput\":true}".utf8), session: true) {} else { XCTFail("expected secureInput") }
        if case .malformed = WorkerPipeFrame.parse(Data("{\"secureInput\":true}".utf8), session: false) {} else { XCTFail("non-session must reject secureInput") }
        if case .dirty = WorkerPipeFrame.parse(Data("{\"dirty\":true}".utf8), session: true) {} else { XCTFail("expected dirty") }
        if case .submitDirty = WorkerPipeFrame.parse(Data("{\"submitDirty\":true}".utf8), session: true) {} else { XCTFail("expected submitDirty") }
        if case .menuTracking(true) = WorkerPipeFrame.parse(Data("{\"menuTracking\":true}".utf8), session: true) {} else { XCTFail("expected menuTracking(true)") }
        if case .menuTracking(false) = WorkerPipeFrame.parse(Data("{\"menuTracking\":false}".utf8), session: true) {} else { XCTFail("expected menuTracking(false)") }
        if case .inputDisabled("input-monitoring-required") = WorkerPipeFrame.parse(Data("{\"inputDisabled\":\"input-monitoring-required\"}".utf8), session: true) {} else { XCTFail("expected inputDisabled") }

        // Strict 3-key retirement ACK vs extra-key rejection.
        let validAck = Data("{\"retired\":\"tok\",\"sessionToken\":\"sess\",\"inputHealthy\":true}".utf8)
        if case let .retired(r, s, h) = WorkerPipeFrame.parse(validAck, session: true) {
            XCTAssertEqual(r, "tok"); XCTAssertEqual(s, "sess"); XCTAssertTrue(h)
        } else { XCTFail("expected retired") }
        let extraKeyAck = Data("{\"retired\":\"tok\",\"sessionToken\":\"sess\",\"inputHealthy\":true,\"extra\":1}".utf8)
        if case .malformed = WorkerPipeFrame.parse(extraKeyAck, session: true) {} else { XCTFail("extra key in retired ACK must be malformed") }

        // Malformed ReadResult.
        if case .malformed = WorkerPipeFrame.parse(Data("{\"token\":\"only-token\"}".utf8), session: true) {} else { XCTFail("incomplete ReadResult must be malformed") }

        // POSIXWaitStatus decoding matches Darwin <sys/wait.h>.
        let exitZero = POSIXWaitStatus(raw: 0)
        XCTAssertTrue(exitZero.exited); XCTAssertEqual(exitZero.exitCode, 0); XCTAssertFalse(exitZero.signaled); XCTAssertNil(exitZero.termSignal)

        let exit76 = POSIXWaitStatus(raw: sessionReadDeadlineExit << 8)
        XCTAssertTrue(exit76.exited); XCTAssertEqual(exit76.exitCode, sessionReadDeadlineExit); XCTAssertNil(exit76.termSignal)

        let killed = POSIXWaitStatus(raw: SIGKILL)
        XCTAssertFalse(killed.exited); XCTAssertNil(killed.exitCode); XCTAssertTrue(killed.signaled); XCTAssertEqual(killed.termSignal, SIGKILL)

        let stopped = POSIXWaitStatus(raw: (SIGSTOP << 8) | 0x7f)
        XCTAssertFalse(stopped.exited); XCTAssertFalse(stopped.signaled); XCTAssertNil(stopped.termSignal)
    }

    func testAXMetadataBatchReadLightSharesDecoderAndSuppressesSensitiveMetadata() {
        let element = AXUIElementCreateApplication(getpid())
        let safe = AXMetadataBatch.readLight(element: element, permit: { true }) { _, attrs, _, out in
            XCTAssertEqual(CFArrayGetCount(attrs), AXMetadataBatch.lightAttributeCount)
            out.pointee = ["AXMenuItem", "", false, true, "Save", "Save file"] as CFArray
            return .success
        }
        XCTAssertEqual(safe.status, .success)
        XCTAssertEqual(safe.role, "AXMenuItem")
        XCTAssertEqual(safe.menuEnabled, true)
        XCTAssertEqual(safe.safeTitle, "Save")
        XCTAssertEqual(safe.safeDescription, "Save file")

        let sensitive = AXMetadataBatch.readLight(element: element, permit: { true }) { _, _, _, out in
            out.pointee = ["AXMenuItem", "AXSecureTextField", false, true, "Secret Item", "Secret Desc"] as CFArray
            return .success
        }
        XCTAssertTrue(sensitive.hasSensitiveEvidence)
        XCTAssertNil(sensitive.safeTitle)
        XCTAssertNil(sensitive.safeDescription)

        let malformedEnabled = AXMetadataBatch.readLight(element: element, permit: { true }) { _, _, _, out in
            out.pointee = ["AXMenuItem", "", false, "not-a-bool", "Item", ""] as CFArray
            return .success
        }
        XCTAssertEqual(malformedEnabled.menuEnabled, false, "Malformed enabled attribute must fail closed")

        let wrongCount = AXMetadataBatch.readLight(element: element, permit: { true }) { _, _, _, out in
            out.pointee = ["AXMenuItem"] as CFArray
            return .success
        }
        XCTAssertEqual(wrongCount.status, .malformed)
    }

    func testAXValueCodecRejectsMalformedTypesAndOutOfBoundsRanges() {
        XCTAssertEqual(AXValueCodec.string("hello" as CFString), "hello")
        XCTAssertNil(AXValueCodec.string(NSNumber(value: 42)))
        XCTAssertEqual(AXValueCodec.bool(kCFBooleanTrue), true)
        XCTAssertNil(AXValueCodec.bool(NSNumber(value: 1)))
        XCTAssertEqual(AXValueCodec.safeNonNegativeInt(NSNumber(value: 123)), 123)
        XCTAssertNil(AXValueCodec.safeNonNegativeInt(NSNumber(value: -1)))
        XCTAssertNil(AXValueCodec.safeNonNegativeInt(NSNumber(value: Double.nan)))
        XCTAssertNil(AXValueCodec.safeNonNegativeInt(NSNumber(value: 1.5)))

        var validRange = CFRange(location: 5, length: 10)
        let validRangeValue = AXValueCreate(.cfRange, &validRange)!
        XCTAssertEqual(AXValueCodec.textRange(validRangeValue), TextSelection(start: 5, length: 10))

        var negativeRange = CFRange(location: -1, length: 5)
        let negativeRangeValue = AXValueCreate(.cfRange, &negativeRange)!
        XCTAssertNil(AXValueCodec.textRange(negativeRangeValue))
    }

    func testWorkerDeadlineReschedulesAtomicallyOnEarlierRequestAndTimerFire() {
        let deadline = WorkerDeadline(5_500)
        var scheduled: [Int64] = []
        deadline.attachRescheduler { scheduled.append($0) }
        XCTAssertEqual(scheduled, [5_500])

        // Extending idle later does not churn timer until current fire time.
        deadline.beginIdle(10_000)
        XCTAssertEqual(scheduled, [5_500])

        // Timer fires at 5_500 -> atomically reschedules to 10_000.
        XCTAssertNil(deadline.onTimerFired(now: 5_500))
        XCTAssertEqual(scheduled, [5_500, 10_000])

        // Earlier request deadline immediately pulls timer forward from 10_000 to 6_000.
        deadline.beginRequest(6_000)
        XCTAssertEqual(scheduled, [5_500, 10_000, 6_000])

        // Firing at 6_000 reports request-deadline expiration.
        let expired = deadline.onTimerFired(now: 6_000)
        XCTAssertNotNil(expired)
        XCTAssertEqual(expired?.inRequestDeadline, true)
    }

    func testSessionWorkerRunLoopWaitReturnsNilForAlreadyDueDirtyFrame() {
        // P1-7: An already-due `dirty` flag (nowMono >= nextDirty) must NOT sleep 250ms-1000ms.
        let dueNow = sessionWorkerRunLoopWaitSeconds(
            retireAfterOutput: false,
            secureInputDetected: false,
            initial: false,
            hasPendingMenuFrame: false,
            submitDirty: false,
            dirty: true,
            nextDirtyMs: 1_000,
            hasBufferedInputFrame: false,
            nowMonoMs: 1_000,
            idleUntilMs: 6_000,
            pollIntervalSeconds: 1.0
        )
        XCTAssertNil(dueNow, "Already-due dirty frame must trigger immediate continue without sleeping")

        // Future dirty debounce returns exact remaining seconds capped by poll interval.
        let futureDirty = sessionWorkerRunLoopWaitSeconds(
            retireAfterOutput: false,
            secureInputDetected: false,
            initial: false,
            hasPendingMenuFrame: false,
            submitDirty: false,
            dirty: true,
            nextDirtyMs: 1_040,
            hasBufferedInputFrame: false,
            nowMonoMs: 1_000,
            idleUntilMs: 6_000,
            pollIntervalSeconds: 1.0
        )
        XCTAssertEqual(futureDirty ?? -1, 0.04, accuracy: 0.001)

        // During retirement or Secure Input, dirty must NOT force an immediate spin.
        let retiringWait = sessionWorkerRunLoopWaitSeconds(
            retireAfterOutput: true,
            secureInputDetected: false,
            initial: false,
            hasPendingMenuFrame: false,
            submitDirty: false,
            dirty: true,
            nextDirtyMs: 0,
            hasBufferedInputFrame: false,
            nowMonoMs: 1_000,
            idleUntilMs: 6_000,
            pollIntervalSeconds: 0.25
        )
        XCTAssertEqual(retiringWait ?? -1, 0.25, accuracy: 0.001)
    }

    func testAXValueCodecElementsRejectsNonAXUIElementCFArrayMembers() {
        // P1-8: Swift `as? [AXUIElement]` falsely accepts CFString/CFNull; AXValueCodec.elements must reject them.
        XCTAssertNil(AXValueCodec.elements(["hello" as NSString] as CFArray, maxCount: 8))
        XCTAssertNil(AXValueCodec.elements([kCFNull!] as CFArray, maxCount: 8))
        var pt = CGPoint(x: 1, y: 2)
        let axVal = AXValueCreate(.cgPoint, &pt)!
        XCTAssertNil(AXValueCodec.elements([axVal] as CFArray, maxCount: 8))

        let sysWide = AXUIElementCreateSystemWide()
        let mixed: [AnyObject] = [sysWide, "not-an-element" as NSString]
        XCTAssertNil(AXValueCodec.elements(mixed as CFArray, maxCount: 8))

        let valid = AXValueCodec.elements([sysWide, sysWide] as CFArray, maxCount: 2)
        XCTAssertEqual(valid?.count, 2)
        XCTAssertNil(AXValueCodec.elements([sysWide, sysWide] as CFArray, maxCount: 1), "maxCount overflow must return nil")
    }

    func testReadBudgetExternalCallsAndFinalValidationTransition() {
        // P1-9: Window sampling transitions from optionalDeadline to hardDeadlineMs while preserving cumulative calls.
        var budget = ReadBudget(deadlineMs: 1_500, finalValidationReserveMs: 0, maxCalls: 768, validationReserveCalls: 32, maxTextUnits: 8192)
        XCTAssertTrue(budget.consumeCalls(10, nowMs: 1_000))
        budget.recordExternalCalls(700)
        XCTAssertEqual(budget.calls, 710)

        let hardBudget = budget.transitioningToFinalValidation(hardDeadlineMs: 1_850)
        XCTAssertEqual(hardBudget.activeDeadlineMs, 1_850)
        XCTAssertEqual(hardBudget.calls, 710)
        XCTAssertEqual(hardBudget.remainingCalls, 58)
        // Allowed past optionalDeadline (1_500) using reserved 350ms hard deadline.
        var mutableHard = hardBudget
        XCTAssertTrue(mutableHard.consumeCalls(10, nowMs: 1_600))
        // Still enforces cumulative 768-call ceiling (720 + 50 > 768).
        XCTAssertFalse(mutableHard.consumeCalls(50, nowMs: 1_600))
    }

    func testBoundedOutputBackpressureAndParentDeathMidDrain() throws {
        // P2-7: BoundedOutput backpressure deadline aligns with injected CollectorClock.
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 5_000
            var unixMs: Int64 = 50_000
        }
        var pipeFds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&pipeFds), 0)
        defer { for fd in pipeFds where fd >= 0 { close(fd) } }
        let validator = try ContractValidator()
        let clock = FakeClock()
        let output = BoundedOutput(validator: validator, outputFD: pipeFds[1], clock: clock)
        // Fill pipe buffer until nonblocking write hits EAGAIN.
        let chunk = [UInt8](repeating: 0x20, count: 4096)
        while Darwin.write(pipeFds[1], chunk, chunk.count) > 0 {}
        output.enqueue(CollectorEngine.helloMessage(instanceId: "test-instance", fixture: true))
        XCTAssertFalse(output.failed)
        XCTAssertEqual(output.backpressureDeadlineMs, 5_250)
        clock.monotonicMs = 5_249
        output.flush()
        XCTAssertFalse(output.failed)
        clock.monotonicMs = 5_250
        output.flush()
        XCTAssertTrue(output.failed)

        // P2-8: Parent dying mid-frame before malformed EOF suppresses error frame and exits with parent-death.
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer { for fd in inPipe + outPipe where fd >= 0 { close(fd) } }
        let partial = Data("{\"broken".utf8)
        _ = partial.withUnsafeBytes { Darwin.write(inPipe[1], $0.baseAddress, $0.count) }
        close(inPipe[1]); inPipe[1] = -1

        let daemon = CollectorDaemon(
            options: makeOptions(),
            executable: "/usr/bin/true",
            osSessionId: "test-session",
            validator: validator,
            inputFD: inPipe[0],
            outputFD: outPipe[1],
            eventQueue: nil,
            installSignalSources: false
        )
        var calls = 0
        daemon.handleParentExitAndDrain(isParentAlive: {
            calls += 1
            return calls == 1 // Alive on entry, dead by the time EOF/invalid arrives.
        })
        XCTAssertTrue(daemon.engine.shouldExit)
        close(outPipe[1]); outPipe[1] = -1
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(outPipe[0], &buf, buf.count)
        let text = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
        XCTAssertFalse(text.contains("\"type\":\"error\""), "Mid-drain parent-death must not emit malformed error frame: \(text)")
        XCTAssertTrue(text.contains("\"reason\":\"parent-death\""), "Expected parent-death state frame: \(text)")
    }

    func testEventDrivenWorkerManagerWithMainQueueReapsAndClosesFDsCleanly() throws {
        // Exercises WorkerManager with eventQueue: .main (DispatchSourceRead/Write/Process + cancel-handler FD close).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chmcp-edw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("echo-worker.sh")
        let body = """
        #!/bin/sh
        IFS= read -r line || exit 0
        token="$COMPUTER_HISTORY_WORKER_TOKEN"
        printf '{"token":"%s","reason":"focus-unavailable","captureStartMs":100,"captureEndMs":100}\\n' "$token"
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let worker = WorkerManager(executable: script.path, fixture: false, scenario: "allowed", eventQueue: .main)
        var received: ReadResult?
        worker.onEvent = { [weak worker] in worker?.poll() }
        worker.completed = { result in received = result }

        let now = SystemCollectorClock().monotonicMs
        let ticket = ReadTicket(
            token: UUID().uuidString,
            policyRevision: 1,
            captureEpoch: 1,
            policy: CapturePolicy(enabled: true),
            deadlineMonotonicMs: now + 2_000,
            deviceId: "test-device",
            osSessionId: "test-session",
            desktopId: "test-desktop"
        )
        worker.launch(ticket)
        let deadline = Date().addingTimeInterval(2.0)
        while received == nil && Date() < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        XCTAssertEqual(received?.token, ticket.token)
        XCTAssertEqual(received?.reason, "focus-unavailable")
        worker.cancel()
        // Pump main queue once so setCancelHandler { Darwin.close(fd) } executes cleanly.
        _ = CFRunLoopRunInMode(.defaultMode, 0.02, false)
    }

    func testEventDrivenWorkerRetirementPostACKDoesNotSpinOnStdoutEOF() throws {
        // R2-P1-1: After sending retirement ACK and closing stdout before exit
        // finishes, closing outputReadSource prevents a 100% CPU EV_EOF spin loop.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chmcp-retire-eof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("retire-worker.sh")
        let body = """
        #!/bin/sh
        IFS= read -r req || exit 0
        token="$COMPUTER_HISTORY_WORKER_TOKEN"
        printf '{"token":"%s","reason":"focus-unavailable","captureStartMs":100,"captureEndMs":100}\\n' "$token"
        IFS= read -r retireLine || exit 0
        retireToken=$(printf '%s' "$retireLine" | sed -n 's/.*"retire":"\\([^"]*\\)".*/\\1/p')
        printf '{"retired":"%s","sessionToken":"%s","inputHealthy":true}\\n' "$retireToken" "$token"
        exec 1>&-
        sleep 0.15
        exit 0
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let worker = WorkerManager(executable: script.path, fixture: false, scenario: "allowed", eventQueue: .main)
        var completedCount = 0
        var eventCount = 0
        var postRetireEvents = 0
        var retiring = false
        var faults: [String] = []
        worker.onEvent = { [weak worker] in
            eventCount += 1
            if retiring { postRetireEvents += 1 }
            worker?.poll()
        }
        worker.completed = { _ in completedCount += 1 }
        worker.inputDisabled = { faults.append($0) }

        let now = SystemCollectorClock().monotonicMs
        let ticket = ReadTicket(
            token: UUID().uuidString,
            policyRevision: 1,
            captureEpoch: 1,
            policy: CapturePolicy(enabled: true, inputText: true),
            deadlineMonotonicMs: now + 3_000,
            deviceId: "test-device",
            osSessionId: "test-session",
            desktopId: "test-desktop"
        )
        worker.launch(ticket)
        let replyDeadline = Date().addingTimeInterval(2.0)
        while completedCount == 0 && Date() < replyDeadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        XCTAssertEqual(completedCount, 1)

        retiring = true
        worker.retire()
        let retireDeadline = Date().addingTimeInterval(2.0)
        while !worker.readyForRead && Date() < retireDeadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        XCTAssertTrue(worker.readyForRead, "Retired session worker should reap cleanly")
        XCTAssertTrue(faults.isEmpty, "Clean retirement must not emit inputDisabled faults: \(faults)")
        XCTAssertLessThan(postRetireEvents, 20, "Post-ACK stdout EV_EOF must not spin the main run loop (\(postRetireEvents) events)")
        worker.cancel()
        _ = CFRunLoopRunInMode(.defaultMode, 0.02, false)
    }

    func testCLIOptionsPreservesWorkerParentPidAndRejectedConfigureDoesNotMutateMaxPending() throws {
        // R2-P1-2: Worker CLI parsing preserves the validated `--parent-pid`.
        let token = UUID().uuidString
        setenv("COMPUTER_HISTORY_WORKER_TOKEN", token, 1)
        defer { unsetenv("COMPUTER_HISTORY_WORKER_TOKEN") }
        let ppid = getppid()
        if isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0 && ppid > 1 {
            let parsed = CLIOptions.parse([
                "--ax-worker",
                "--parent-pid", String(ppid),
                "--worker-token", token,
                "--session-worker", "yes",
            ])
            XCTAssertEqual(parsed?.parentPid, ppid)
        }

        // R2-P2-5: A rejected stale configure frame must never mutate `output.maxPending`.
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        defer { for fd in inPipe + outPipe where fd >= 0 { close(fd) } }
        let validator = try ContractValidator()
        let daemon = CollectorDaemon(
            options: makeOptions(),
            executable: "/usr/bin/true",
            osSessionId: "test-session",
            validator: validator,
            inputFD: inPipe[0],
            outputFD: outPipe[1],
            eventQueue: nil,
            installSignalSources: false
        )
        let validCfg = try validator.encodeFrame(.object([
            "protocolVersion": .number(1), "type": .string("configure"), "requestId": .string("cfg-1"),
            "ownerId": .string("test-owner"), "instanceId": .string("test-instance"), "policyRevision": .number(2),
            "policy": try JSONValue.parse(JSONEncoder().encode(CapturePolicy(enabled: false, maxPending: 32))),
        ]))
        let staleCfg = try validator.encodeFrame(.object([
            "protocolVersion": .number(1), "type": .string("configure"), "requestId": .string("cfg-stale"),
            "ownerId": .string("test-owner"), "instanceId": .string("test-instance"), "policyRevision": .number(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(CapturePolicy(enabled: false, maxPending: 1))),
        ]))
        _ = (validCfg + staleCfg).withUnsafeBytes { Darwin.write(inPipe[1], $0.baseAddress, $0.count) }
        daemon.handleParentExitAndDrain(parentAlive: true)
        XCTAssertEqual(daemon.engine.policyRevision, 2)
        XCTAssertEqual(daemon.output.maxPending, 32, "Rejected configure revision must not overwrite output.maxPending")
    }

    func testMenuActionPipelineClearStatePreservesMonitorFaultLatchUntilRetirement() {
        var retiring = false
        let pipeline = MenuActionPipeline(context: .init(
            currentTicket: { nil },
            boundApplication: { nil },
            observer: { nil },
            observerRefcon: { nil },
            isRetiring: { retiring },
            isSecureInputDetected: { false },
            desktopReadable: { true },
            suppressSecureInput: {}
        ))
        let monitor = MenuActionMonitor(
            isMenuOpen: { false },
            onCommit: {},
            onCancel: {},
            onSecureInput: {}
        )
        monitor.disabledByTapFault = true
        pipeline.menuMonitor = monitor

        // Non-retiring clearState (e.g. private browser window) must keep the faulted monitor
        // instance so ensureMenuMonitor cannot recreate a fresh unlatched tap.
        pipeline.clearState(emitStopTracking: true)
        XCTAssertTrue(pipeline.menuMonitor === monitor)
        XCTAssertTrue(monitor.disabledByTapFault)
        let menuTicket = ReadTicket(
            token: UUID().uuidString,
            policyRevision: 1,
            captureEpoch: 1,
            policy: CapturePolicy(menuActions: true),
            hint: nil,
            deadlineMonotonicMs: 10_000,
            deviceId: "d",
            osSessionId: "s",
            desktopId: "dk"
        )
        pipeline.ensureMenuMonitor(menuTicket)
        XCTAssertTrue(pipeline.menuMonitor === monitor, "ensureMenuMonitor must not replace a fault-latched monitor")
        XCTAssertFalse(monitor.isActive)
        XCTAssertFalse(monitor.begin())

        // Retiring clearState releases the monitor cleanly.
        retiring = true
        pipeline.clearState()
        XCTAssertNil(pipeline.menuMonitor)
    }

    func testTapDisabledGraceWindowDefersUntilRunLoopTurnAndHardCeiling() {
        var grace = TapDisabledGraceWindow(graceMs: 50, hardCeilingMs: 500)
        XCTAssertFalse(grace.isPending)
        XCTAssertNil(grace.nextWakeDeadlineMs)

        // First disabled poll opens a 50ms soft window and 500ms hard ceiling.
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_000), .started(nextWakeMs: 1_050))
        XCTAssertTrue(grace.isPending)
        XCTAssertEqual(grace.nextWakeDeadlineMs, 1_050)

        // Single early wake (e.g. competing stdin/main-queue event at 1_001ms) followed by
        // a 60ms burst must NOT prematurely fault; soft deadline advances without 1ms spin.
        grace.noteBeforeWaiting()
        grace.noteAfterWaiting(nowMs: 1_001)
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_060), .waiting(nextWakeMs: 1_110))
        XCTAssertEqual(grace.nextWakeDeadlineMs, 1_110)

        // A second beforeWaiting pass lets Source1 drain; once soft deadline arrives, expire.
        grace.noteBeforeWaiting()
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_109), .waiting(nextWakeMs: 1_110))
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_110), .expired)
        XCTAssertFalse(grace.isPending)
        XCTAssertNil(grace.nextWakeDeadlineMs)

        // Normal idle sleep: one beforeWaiting followed by afterWaiting at >= soft expires cleanly.
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_500), .started(nextWakeMs: 1_550))
        grace.noteBeforeWaiting()
        grace.noteAfterWaiting(nowMs: 1_550)
        XCTAssertEqual(grace.observeDisabled(nowMs: 1_550), .expired)

        // Without any RunLoop waiting cycle, the hard 500ms ceiling always fails closed.
        XCTAssertEqual(grace.observeDisabled(nowMs: 2_000), .started(nextWakeMs: 2_050))
        XCTAssertEqual(grace.observeDisabled(nowMs: 2_499), .waiting(nextWakeMs: 2_500))
        XCTAssertEqual(grace.observeDisabled(nowMs: 2_500), .expired)

        // Reset immediately cancels any pending grace window.
        XCTAssertEqual(grace.observeDisabled(nowMs: 3_000), .started(nextWakeMs: 3_050))
        grace.reset()
        XCTAssertFalse(grace.isPending)
        XCTAssertNil(grace.nextWakeDeadlineMs)
    }

    func testRunLoopTurnObserverTracksRealWaitingCycleInvalidatesAndDeallocatesCleanly() {
        let clock = SystemCollectorClock()
        var grace = TapDisabledGraceWindow(graceMs: 30, hardCeilingMs: 500)
        var beforeCount = 0
        var afterCount = 0
        weak var weakObserver: RunLoopTurnObserver?

        autoreleasepool {
            let startMs = clock.monotonicMs
            XCTAssertEqual(grace.observeDisabled(nowMs: startMs), .started(nextWakeMs: startMs + 30))

            let observer = RunLoopTurnObserver(
                runLoop: CFRunLoopGetCurrent(),
                onBeforeWaiting: {
                    beforeCount += 1
                    grace.noteBeforeWaiting()
                },
                onAfterWaiting: {
                    afterCount += 1
                    grace.noteAfterWaiting(nowMs: clock.monotonicMs)
                }
            )
            XCTAssertNotNil(observer)
            weakObserver = observer

            // Sleep through the 30ms soft window on the real current CFRunLoop.
            _ = CFRunLoopRunInMode(.defaultMode, 0.05, false)
            XCTAssertGreaterThanOrEqual(beforeCount, 1)
            XCTAssertGreaterThanOrEqual(afterCount, 1)
            XCTAssertEqual(grace.observeDisabled(nowMs: clock.monotonicMs), .expired)

            // Invalidating stops further callbacks immediately.
            let beforeAfterInvalidate = beforeCount
            let afterAfterInvalidate = afterCount
            observer?.invalidate()
            _ = CFRunLoopRunInMode(.defaultMode, 0.02, false)
            XCTAssertEqual(beforeCount, beforeAfterInvalidate)
            XCTAssertEqual(afterCount, afterAfterInvalidate)
        }

        XCTAssertNil(weakObserver, "RunLoopTurnObserver must not retain itself through CFRunLoop callbacks")
    }

    func testNativeEnvironmentAsyncDesktopPatrolDoesNotBlockMainThreadAndChecksSecureAfter() {
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 1_000
            var unixMs: Int64 = 10_000
        }
        let unlocked = DesktopValidationSnapshot(
            assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: false),
            accessibilityTrusted: true
        )
        let probeStarted = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        let probeCalls = Mutex(0)
        let clock = FakeClock()
        var secureInputNow = false

        let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
        let env = NativeEnvironment(
            fixture: false,
            scenario: "allowed",
            worker: worker,
            clock: clock,
            desktopProbeRunner: { _ in
                let call = probeCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call >= 2 {
                    probeStarted.signal()
                    _ = probeRelease.wait(timeout: .now() + .seconds(2))
                }
                return unlocked
            },
            secureInputProvider: { secureInputNow }
        )
        defer { env.endMonitoring() }

        var events: [(DesktopStatus, Bool, Bool)] = []
        var wakeups = 0
        env.desktopEvent = { [weak env] status, accessible in
            events.append((status, accessible, env?.secureInputBlocked ?? false))
        }
        env.onWakeup = { wakeups += 1 }

        // beginMonitoring performs synchronous call #1 and arms nextCheck at +250ms.
        let initial = env.beginMonitoring()
        XCTAssertEqual(initial.desktop, .unlocked)
        XCTAssertTrue(initial.accessibility)
        XCTAssertEqual(env.nextWakeDeadlineMs, 1_250)

        // Advance to patrol deadline: poll() must return immediately while probe #2 blocks off-main.
        clock.monotonicMs = 1_250
        let pollStart = DispatchTime.now().uptimeNanoseconds
        env.poll()
        let pollElapsedMs = (DispatchTime.now().uptimeNanoseconds - pollStart) / 1_000_000
        XCTAssertLessThan(pollElapsedMs, 100, "Async desktop patrol must not block main thread")
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

        // While probe #2 is in flight, nextWakeDeadlineMs omits nextCheck (no 1ms spin)
        // and a second poll() must not queue a duplicate probe.
        XCTAssertNil(env.nextWakeDeadlineMs)
        env.poll()
        XCTAssertEqual(probeCalls.withLock { $0 }, 2)

        // Turn Secure Input ON before probe #2 completes; secureAfter on main must catch it.
        secureInputNow = true
        clock.monotonicMs = 1_400
        probeRelease.signal()

        let waitDeadline = Date().addingTimeInterval(2.0)
        while events.isEmpty && Date() < waitDeadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].0, .unlocked)
        XCTAssertTrue(events[0].1)
        XCTAssertTrue(events[0].2, "Secure Input activated mid-probe must be caught on completion")
        XCTAssertEqual(wakeups, 1)
        XCTAssertEqual(env.nextWakeDeadlineMs, 1_650)

        // When Secure Input is already active before patrol dispatch, do NOT emit a
        // premature secureInputEvent before desktop/AX priority resolves; let the
        // completed probe carry secureInputBlocked through desktopEvent cleanly.
        var prematureSecureSignals = 0
        env.secureInputEvent = { prematureSecureSignals += 1 }
        clock.monotonicMs = 1_650
        env.poll()
        XCTAssertEqual(prematureSecureSignals, 0, "Background patrol must preserve lock/AX vs Secure Input priority")
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
        probeRelease.signal()
        let secondDeadline = Date().addingTimeInterval(2.0)
        while events.count < 2 && Date() < secondDeadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events[1].2)
    }

    func testNativeEnvironmentAsyncDesktopPatrolDropsStaleProbesAcrossLatchEpochAndGeneration() {
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 1_000
            var unixMs: Int64 = 10_000
        }
        let unlocked = DesktopValidationSnapshot(
            assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: false),
            accessibilityTrusted: true
        )
        let consoleUnavailable = DesktopValidationSnapshot(
            assessment: DesktopAssessment(sessionAvailable: true, onConsole: false, loginDone: true, screenLocked: false),
            accessibilityTrusted: false
        )
        let locked = DesktopValidationSnapshot(
            assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: true),
            accessibilityTrusted: false
        )

        // Case 1: Lock boundary latched while an earlier unlocked probe is in flight.
        do {
            let probeStarted = DispatchSemaphore(value: 0)
            let probeRelease = DispatchSemaphore(value: 0)
            let nextSnapshot = Mutex(unlocked)
            let blockNextAsync = Mutex(false)
            let clock = FakeClock()
            let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
            let env = NativeEnvironment(
                fixture: false,
                scenario: "allowed",
                worker: worker,
                clock: clock,
                desktopProbeRunner: { _ in
                    let shouldBlock = blockNextAsync.withLock { flag -> Bool in
                        let current = flag
                        flag = false
                        return current
                    }
                    if shouldBlock {
                        probeStarted.signal()
                        _ = probeRelease.wait(timeout: .now() + .seconds(2))
                        return unlocked
                    }
                    return nextSnapshot.withLock { $0 }
                },
                secureInputProvider: { false }
            )
            defer { env.endMonitoring() }

            var events: [(DesktopStatus, Bool)] = []
            var wakeups = 0
            env.desktopEvent = { events.append(($0, $1)) }
            env.onWakeup = { wakeups += 1 }

            _ = env.beginMonitoring()
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 1_250
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

            // Synchronous lock observation on main latches boundary before async probe completes.
            nextSnapshot.withLock { $0 = locked }
            let syncCheck = env.validateBeforeAccept()
            XCTAssertEqual(syncCheck.desktop, .locked)
            XCTAssertEqual(env.desktopReason, "screen-locked")

            // Release stale unlocked probe; it must NOT clear latch, overwrite reason, or emit unlocked.
            probeRelease.signal()
            let deadline = Date().addingTimeInterval(2.0)
            while wakeups == 0 && Date() < deadline {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 1)
            XCTAssertEqual(env.desktopReason, "screen-locked")
            XCTAssertTrue(events.isEmpty, "Stale unlocked probe must not emit desktopEvent after lock latch")
            XCTAssertNil(env.nextWakeDeadlineMs, "Latched desktop boundary must stop background patrol wakeups")
        }

        // Case 2 (P1-1): Newer non-latched synchronous failure (console-unavailable / AX revocation)
        // or external Secure Input boundary must NOT be overwritten by a stale async unlocked probe,
        // while a hard-latching async lock probe still wins.
        do {
            let probeStarted = DispatchSemaphore(value: 0)
            let probeRelease = DispatchSemaphore(value: 0)
            let syncSnapshot = Mutex(unlocked)
            let asyncSnapshot = Mutex(unlocked)
            let blockNextAsync = Mutex(false)
            let clock = FakeClock()
            var secureInputNow = false
            let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
            let env = NativeEnvironment(
                fixture: false,
                scenario: "allowed",
                worker: worker,
                clock: clock,
                desktopProbeRunner: { _ in
                    let shouldBlock = blockNextAsync.withLock { flag -> Bool in
                        let current = flag
                        flag = false
                        return current
                    }
                    if shouldBlock {
                        probeStarted.signal()
                        _ = probeRelease.wait(timeout: .now() + .seconds(2))
                        return asyncSnapshot.withLock { $0 }
                    }
                    return syncSnapshot.withLock { $0 }
                },
                secureInputProvider: { secureInputNow }
            )
            defer { env.endMonitoring() }

            var events: [(DesktopStatus, Bool)] = []
            var secureSignals = 0
            var wakeups = 0
            env.desktopEvent = { events.append(($0, $1)) }
            env.secureInputEvent = { secureSignals += 1 }
            env.onWakeup = { wakeups += 1 }

            _ = env.beginMonitoring()
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 1_250
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

            // Non-latched synchronous failure occurs after probe #1 launched.
            syncSnapshot.withLock { $0 = consoleUnavailable }
            let syncFailure = env.validateBeforeAccept()
            XCTAssertEqual(syncFailure.desktop, .unknown)
            XCTAssertFalse(syncFailure.accessibility)
            XCTAssertEqual(env.desktopReason, "console-unavailable")

            // Stale async unlocked probe finishes -> must be dropped without overwriting reason or emitting unlocked.
            probeRelease.signal()
            let deadline1 = Date().addingTimeInterval(2.0)
            while wakeups < 1 && Date() < deadline1 {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 1)
            XCTAssertTrue(events.isEmpty, "Stale unlocked probe must not override newer non-latched sync failure")
            XCTAssertEqual(env.desktopReason, "console-unavailable")

            // External Secure Input boundary also fences a stale unlocked probe.
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 1_500
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            env.noteExternalDesktopBoundary()
            probeRelease.signal()
            let deadline2 = Date().addingTimeInterval(2.0)
            while wakeups < 2 && Date() < deadline2 {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 2)
            XCTAssertTrue(events.isEmpty, "Stale unlocked probe must not clear an intervening Secure Input boundary")

            // R2 P1-1: Clean positive synchronous validateBeforeAccept() (e.g. InputActivity
            // callbacks after Secure Input clears) must NOT starve an in-flight positive
            // patrol delivery, while STILL dropping a stale non-latched transient negative.
            syncSnapshot.withLock { $0 = unlocked }
            asyncSnapshot.withLock { $0 = unlocked }
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 1_750
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            let cleanSync = env.validateBeforeAccept()
            XCTAssertEqual(cleanSync.desktop, .unlocked)
            XCTAssertTrue(cleanSync.accessibility)
            probeRelease.signal()
            let deadlinePositive = Date().addingTimeInterval(2.0)
            while wakeups < 3 && Date() < deadlinePositive {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 3)
            XCTAssertEqual(events.count, 1, "Clean positive sync check must not starve positive patrol recovery")
            XCTAssertEqual(events[0].0, .unlocked)
            XCTAssertTrue(events[0].1)

            // Mirror: stale non-latched transient negative IS dropped after a newer clean positive sync check.
            asyncSnapshot.withLock { $0 = consoleUnavailable }
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 2_000
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            _ = env.validateBeforeAccept()
            probeRelease.signal()
            let deadlineNegativeDrop = Date().addingTimeInterval(2.0)
            while wakeups < 4 && Date() < deadlineNegativeDrop {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 4)
            XCTAssertEqual(events.count, 1, "Stale non-latched transient negative must not override newer clean positive sync check")
            XCTAssertEqual(env.desktopReason, "ready")

            // R3 P1 Path A (secureBefore == true, secureAfter == false): stale non-latched
            // negative started during Secure Input must NOT override a newer clean sync check
            // after Secure Input cleared (which would latch capture instead of allowing resume).
            secureInputNow = true
            asyncSnapshot.withLock { $0 = consoleUnavailable }
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 2_250
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            secureInputNow = false
            _ = env.validateBeforeAccept()
            probeRelease.signal()
            let deadlinePathA = Date().addingTimeInterval(2.0)
            while wakeups < 5 && Date() < deadlinePathA {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 5)
            XCTAssertEqual(events.count, 1, "Path A stale non-latched negative must be dropped")
            XCTAssertEqual(secureSignals, 0)
            XCTAssertEqual(env.desktopReason, "ready")

            // R3 P1 Path B (secureBefore == false, secureAfter == true): stale non-latched
            // negative followed by clean sync check and then live Secure Input must signal
            // secureInputEvent directly instead of latching on the stale desktop/AX failure.
            asyncSnapshot.withLock { $0 = consoleUnavailable }
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 2_500
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            _ = env.validateBeforeAccept()
            secureInputNow = true
            probeRelease.signal()
            let deadlinePathB = Date().addingTimeInterval(2.0)
            while wakeups < 6 && Date() < deadlinePathB {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 6)
            XCTAssertEqual(events.count, 1, "Path B must not emit stale non-latched desktopEvent")
            XCTAssertEqual(secureSignals, 1, "Path B must fail closed via live secureInputEvent")
            XCTAssertEqual(env.desktopReason, "ready")
            secureInputNow = false

            // A hard-latching async lock probe MUST still latch even if an intervening sync check ran.
            asyncSnapshot.withLock { $0 = locked }
            blockNextAsync.withLock { $0 = true }
            clock.monotonicMs = 2_750
            env.poll()
            XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)
            _ = env.validateBeforeAccept()
            probeRelease.signal()
            let deadline3 = Date().addingTimeInterval(2.0)
            while wakeups < 7 && Date() < deadline3 {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertEqual(wakeups, 7)
            XCTAssertEqual(events.count, 2)
            XCTAssertEqual(events[1].0, .locked)
            XCTAssertEqual(env.desktopReason, "screen-locked")
            XCTAssertNil(env.nextWakeDeadlineMs)
        }

        // Case 3: Monitoring generation change (endMonitoring + beginMonitoring) drops older probe
        // deterministically verified via a subsequent probe on the same serial queue.
        do {
            let probeStarted = DispatchSemaphore(value: 0)
            let probeRelease = DispatchSemaphore(value: 0)
            let blockNextAsync = Mutex(false)
            let clock = FakeClock()
            weak var weakEnv: NativeEnvironment?

            var events: [(DesktopStatus, Bool)] = []
            autoreleasepool {
                let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
                let env = NativeEnvironment(
                    fixture: false,
                    scenario: "allowed",
                    worker: worker,
                    clock: clock,
                    desktopProbeRunner: { _ in
                        let shouldBlock = blockNextAsync.withLock { flag -> Bool in
                            let current = flag
                            flag = false
                            return current
                        }
                        if shouldBlock {
                            probeStarted.signal()
                            _ = probeRelease.wait(timeout: .now() + .seconds(2))
                            return locked
                        }
                        return unlocked
                    },
                    secureInputProvider: { false }
                )
                weakEnv = env
                env.desktopEvent = { events.append(($0, $1)) }

                _ = env.beginMonitoring()
                blockNextAsync.withLock { $0 = true }
                clock.monotonicMs = 1_250
                env.poll()
                XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

                // Restart monitoring while the old probe (returning .locked) is still in flight.
                env.endMonitoring()
                let resumed = env.beginMonitoring()
                XCTAssertEqual(resumed.desktop, .unlocked)
                XCTAssertTrue(resumed.accessibility)

                // Enqueue a fresh generation-2 probe behind generation-1 on the serial queue,
                // then release generation-1. Once generation-2 completes on main, generation-1's
                // main-queue callback is guaranteed to have already run and been dropped.
                clock.monotonicMs = 1_500
                env.poll()
                probeRelease.signal()

                let deadline = Date().addingTimeInterval(2.0)
                while events.isEmpty && Date() < deadline {
                    _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
                }
                XCTAssertEqual(events.count, 1, "Only generation-2 probe must deliver desktopEvent")
                XCTAssertEqual(events[0].0, .unlocked)
                XCTAssertTrue(events[0].1)
                XCTAssertEqual(env.desktopReason, "ready")
                env.endMonitoring()
            }
            // Pump main queue once so any final weak dispatch block releases cleanly.
            _ = CFRunLoopRunInMode(.defaultMode, 0.02, false)
            XCTAssertNil(weakEnv, "NativeEnvironment must deallocate cleanly after async desktop patrol")
        }
    }

    func testInputActivityMonitorDisabledDuringSecureInputSuppressesInsteadOfLatchingFailure() throws {
        final class FakeTap: EventTapControlling {
            var status: PassiveEventTap.Status = .active
            var reenableCalls = 0
            var reenableResult = true
            var onReenable: (() -> Void)?
            var invalidateCalls = 0
            func reenable() -> Bool {
                reenableCalls += 1
                onReenable?()
                if reenableResult { status = .active }
                return reenableResult
            }
            func invalidate() {
                invalidateCalls += 1
                status = .invalid
            }
        }
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 1_000
            var unixMs: Int64 = 10_000
        }

        let policy = CapturePolicy(enabled: true, inputActivity: true)
        let dummyEvent = try XCTUnwrap(CGEvent(source: nil))

        // Case 1: poll() observes .disabled while IsSecureEventInputEnabled() == true -> suppress cleanly.
        do {
            var secure = false
            let fakeTap = FakeTap()
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { true },
                secureInputProvider: { secure },
                tapFactory: { _, _, _ in .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            secure = true
            fakeTap.status = .disabled
            monitor.poll()
            XCTAssertEqual(secureCalls, 1)
            XCTAssertTrue(disabledReasons.isEmpty)
            XCTAssertEqual(fakeTap.invalidateCalls, 1)
            XCTAssertFalse(monitor.isHealthy)
            XCTAssertEqual(monitor.reason, "secure-input-active")
        }

        // Case 2: .tapDisabledByTimeout arrives while IsSecureEventInputEnabled() == true -> suppress, no reenable.
        do {
            var secure = false
            let fakeTap = FakeTap()
            var handler: ((CGEventType, CGEvent) -> Void)?
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { true },
                secureInputProvider: { secure },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            secure = true
            fakeTap.status = .disabled
            handler?(.tapDisabledByTimeout, dummyEvent)
            XCTAssertEqual(secureCalls, 1)
            XCTAssertTrue(disabledReasons.isEmpty)
            XCTAssertEqual(fakeTap.reenableCalls, 0)
            XCTAssertEqual(fakeTap.invalidateCalls, 1)
        }

        // Case 3: TCC revoked takes precedence over Secure Input on .tapDisabledByTimeout and .tapDisabledByUserInput.
        for eventType in [CGEventType.tapDisabledByTimeout, CGEventType.tapDisabledByUserInput] {
            var tcc = true
            var secure = false
            let fakeTap = FakeTap()
            var handler: ((CGEventType, CGEvent) -> Void)?
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { tcc },
                secureInputProvider: { secure },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            tcc = false
            secure = true
            fakeTap.status = .disabled
            handler?(eventType, dummyEvent)
            XCTAssertEqual(secureCalls, 0)
            XCTAssertEqual(disabledReasons, ["input-monitoring-required"])
        }

        // Case 4: .tapDisabledByUserInput with TCC granted stays fail-closed even during Secure Input.
        do {
            var secure = false
            let fakeTap = FakeTap()
            var handler: ((CGEventType, CGEvent) -> Void)?
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { true },
                secureInputProvider: { secure },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            secure = true
            handler?(.tapDisabledByUserInput, dummyEvent)
            XCTAssertEqual(secureCalls, 0)
            XCTAssertEqual(disabledReasons, ["input-monitoring-disabled"])
        }

        // Case 5: Secure Input flips true mid-reenable during .tapDisabledByTimeout -> suppress cleanly.
        do {
            var secure = false
            let fakeTap = FakeTap()
            fakeTap.onReenable = { secure = true }
            var handler: ((CGEventType, CGEvent) -> Void)?
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { true },
                secureInputProvider: { secure },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            fakeTap.status = .disabled
            handler?(.tapDisabledByTimeout, dummyEvent)
            XCTAssertEqual(secureCalls, 1)
            XCTAssertTrue(disabledReasons.isEmpty)
            XCTAssertEqual(fakeTap.reenableCalls, 1)
            XCTAssertEqual(fakeTap.invalidateCalls, 1)
        }

        // Case 6: .tapDisabledByTimeout with reenable() == false handles Secure Input, TCC loss, and hard disable cleanly.
        for mode in ["secure", "tcc", "hard"] {
            var tcc = true
            var secure = false
            let fakeTap = FakeTap()
            fakeTap.reenableResult = false
            fakeTap.onReenable = {
                if mode == "secure" { secure = true }
                if mode == "tcc" { tcc = false }
            }
            var handler: ((CGEventType, CGEvent) -> Void)?
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { tcc },
                secureInputProvider: { secure },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin(), mode)

            fakeTap.status = .disabled
            handler?(.tapDisabledByTimeout, dummyEvent)
            if mode == "secure" {
                XCTAssertEqual(secureCalls, 1, mode)
                XCTAssertTrue(disabledReasons.isEmpty, mode)
            } else if mode == "tcc" {
                XCTAssertEqual(secureCalls, 0, mode)
                XCTAssertEqual(disabledReasons, ["input-monitoring-required"], mode)
            } else {
                XCTAssertEqual(secureCalls, 0, mode)
                XCTAssertEqual(disabledReasons, ["input-monitoring-disabled"], mode)
            }
        }

        // Case 7: Active disabledGrace window cleared cleanly when Secure Input activates on next poll().
        do {
            var secure = false
            let fakeTap = FakeTap()
            let clock = FakeClock()
            var secureCalls = 0
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: clock,
                tccGranted: { true },
                secureInputProvider: { secure },
                tapFactory: { _, _, _ in .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.secureInput = { secureCalls += 1 }
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())

            fakeTap.status = .disabled
            monitor.poll()
            XCTAssertNotNil(monitor.pendingDisabledDeadlineMs)
            secure = true
            clock.monotonicMs += 10
            monitor.poll()
            XCTAssertNil(monitor.pendingDisabledDeadlineMs)
            XCTAssertEqual(secureCalls, 1)
            XCTAssertTrue(disabledReasons.isEmpty)
        }

        // Case 8: receive() on invalid tap checks TCC first; begin() post-create & failure paths classify TCC/Secure Input.
        do {
            var tcc = true
            let fakeTap = FakeTap()
            var handler: ((CGEventType, CGEvent) -> Void)?
            var disabledReasons: [String] = []
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { tcc },
                secureInputProvider: { false },
                tapFactory: { _, _, h in handler = h; return .success(fakeTap) },
                desktopUnlocked: { true }
            )
            monitor.disabled = { disabledReasons.append($0) }
            XCTAssertTrue(monitor.begin())
            tcc = false
            fakeTap.status = .invalid
            handler?(.leftMouseUp, dummyEvent)
            XCTAssertEqual(disabledReasons, ["input-monitoring-required"])
        }
        for mode in ["success-secure", "success-tcc", "fail-secure", "fail-tcc"] {
            var tcc = true
            var secure = false
            let fakeTap = FakeTap()
            let monitor = InputActivityMonitor(
                policy: policy,
                clock: FakeClock(),
                tccGranted: { tcc },
                secureInputProvider: { secure },
                tapFactory: { _, _, _ in
                    if mode.hasSuffix("secure") { secure = true }
                    if mode.hasSuffix("tcc") { tcc = false }
                    return mode.hasPrefix("success") ? .success(fakeTap) : .failure(.tapNotEnabled)
                },
                desktopUnlocked: { true }
            )
            XCTAssertFalse(monitor.begin(), mode)
            XCTAssertEqual(monitor.reason, mode.hasSuffix("secure") ? "secure-input-active" : "input-monitoring-required", mode)
            if mode.hasPrefix("success") {
                XCTAssertEqual(fakeTap.invalidateCalls, 1, mode)
            }
        }

        // Case 9 (P1-1 & P2-1): Desktop lock / AX revocation outranks Secure Input in both
        // suppressForSecureInput() (including during .readRecovery) and NativeEnvironment.beginInputActivity().
        do {
            let unlocked = DesktopValidationSnapshot(
                assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: false),
                accessibilityTrusted: true
            )
            let locked = DesktopValidationSnapshot(
                assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: true),
                accessibilityTrusted: false
            )
            let axRevoked = DesktopValidationSnapshot(
                assessment: DesktopAssessment(sessionAvailable: true, onConsole: true, loginDone: true, screenLocked: false),
                accessibilityTrusted: false
            )
            let currentSnapshot = Mutex(unlocked)
            var secureNow = false
            let fakeTap = FakeTap()
            var handler: ((CGEventType, CGEvent) -> Void)?
            let clock = FakeClock()
            let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
            let env = NativeEnvironment(
                fixture: false,
                scenario: "allowed",
                worker: worker,
                clock: clock,
                desktopProbeRunner: { _ in currentSnapshot.withLock { $0 } },
                secureInputProvider: { secureNow },
                tccGrantedProvider: { true },
                inputTapFactory: { _, _, h in handler = h; return .success(fakeTap) }
            )
            defer { env.endMonitoring() }

            var desktopEvents: [(DesktopStatus, Bool, String)] = []
            var secureSignals = 0
            env.desktopEvent = { [weak env] status, accessible in
                desktopEvents.append((status, accessible, env?.desktopReason ?? ""))
                env?.endInputActivity()
            }
            env.secureInputEvent = { secureSignals += 1 }

            _ = env.beginMonitoring()
            XCTAssertTrue(env.beginInputActivity(policy: policy))

            // Lock screen activates Secure Input AND disables tap simultaneously:
            // suppressForSecureInput() resolves desktopUnlocked() first so screen-locked wins!
            currentSnapshot.withLock { $0 = locked }
            secureNow = true
            fakeTap.status = .disabled
            handler?(.tapDisabledByTimeout, dummyEvent)
            XCTAssertEqual(secureSignals, 0, "Lock boundary must outrank Secure Input without firing premature secureInputEvent")
            XCTAssertEqual(desktopEvents.last?.0, .locked)
            XCTAssertEqual(desktopEvents.last?.2, "screen-locked")

            // P2-1: AX revocation + Secure Input during beginInputActivity reports permission-denied, NOT secure-input-active.
            env.endMonitoring()
            currentSnapshot.withLock { $0 = unlocked }
            secureNow = false
            _ = env.beginMonitoring()
            currentSnapshot.withLock { $0 = axRevoked }
            secureNow = true
            XCTAssertFalse(env.beginInputActivity(policy: policy))
            XCTAssertEqual(env.inputActivityReason, "permission-denied")

            // Screen lock + Secure Input during beginInputActivity reports desktop-unavailable (screen-locked).
            currentSnapshot.withLock { $0 = locked }
            XCTAssertFalse(env.beginInputActivity(policy: policy))
            XCTAssertEqual(env.inputActivityReason, "desktop-unavailable")
            XCTAssertEqual(env.desktopReason, "screen-locked")

            // SkyLight/IOKit kCGSSessionSecureInputPID (`secureInputMarker: true`) on an
            // unlocked desktop reports `desktop == .unknown` (`markerOnly`): with AX trusted
            // it must classify as `secure-input-active` (auto-recoverable), and with AX
            // revoked it must classify as `desktop-unavailable` (latched), never secure-input.
            let secureMarkerTrusted = DesktopValidationSnapshot(
                assessment: DesktopAssessment(
                    sessionAvailable: true,
                    onConsole: true,
                    loginDone: true,
                    screenLocked: false,
                    secureInputMarker: true
                ),
                accessibilityTrusted: true
            )
            let secureMarkerUntrusted = DesktopValidationSnapshot(
                assessment: DesktopAssessment(
                    sessionAvailable: true,
                    onConsole: true,
                    loginDone: true,
                    screenLocked: false,
                    secureInputMarker: true
                ),
                accessibilityTrusted: false
            )
            env.endMonitoring()
            currentSnapshot.withLock { $0 = unlocked }
            secureNow = false
            _ = env.beginMonitoring()
            currentSnapshot.withLock { $0 = secureMarkerTrusted }
            secureNow = true
            XCTAssertFalse(env.beginInputActivity(policy: policy))
            XCTAssertEqual(env.inputActivityReason, "secure-input-active")

            currentSnapshot.withLock { $0 = secureMarkerUntrusted }
            XCTAssertFalse(env.beginInputActivity(policy: policy))
            XCTAssertEqual(env.inputActivityReason, "desktop-unavailable")
        }
    }

    func testLatchedDesktopLockStaysIdleDuringDarkWakeAndAutoRecoversOnVerifiedUnlock() {
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 1_000
            var unixMs: Int64 = 10_000
        }
        let unlocked = DesktopValidationSnapshot(
            assessment: DesktopAssessment(
                sessionAvailable: true,
                onConsole: true,
                loginDone: true,
                screenLocked: false
            ),
            accessibilityTrusted: true
        )
        let locked = DesktopValidationSnapshot(
            assessment: DesktopAssessment(
                sessionAvailable: true,
                onConsole: true,
                loginDone: true,
                screenLocked: true
            ),
            accessibilityTrusted: false
        )

        let nextSnapshot = Mutex(unlocked)
        let probeStarted = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        let blockNextProbe = Mutex(false)
        let clock = FakeClock()
        let worker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: clock)
        let env = NativeEnvironment(
            fixture: false,
            scenario: "allowed",
            worker: worker,
            clock: clock,
            desktopProbeRunner: { _ in
                let shouldBlock = blockNextProbe.withLock { flag -> Bool in
                    let current = flag
                    flag = false
                    return current
                }
                if shouldBlock {
                    probeStarted.signal()
                    _ = probeRelease.wait(timeout: .now() + .seconds(2))
                }
                return nextSnapshot.withLock { $0 }
            },
            secureInputProvider: { false }
        )
        defer { env.endMonitoring() }

        var events: [(DesktopStatus, Bool, String)] = []
        var wakeups = 0
        env.desktopEvent = { [weak env] status, ax in events.append((status, ax, env?.desktopReason ?? "")) }
        env.onWakeup = { wakeups += 1 }

        func drainUntilWakeups(_ target: Int) {
            let deadline = Date().addingTimeInterval(2.0)
            while wakeups < target && Date() < deadline {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertGreaterThanOrEqual(wakeups, target)
        }

        _ = env.beginMonitoring()

        // 1. Lock signal latches boundary and halts periodic patrol to 0 Hz.
        nextSnapshot.withLock { $0 = locked }
        clock.monotonicMs = 1_000
        env.noteDesktopLockBoundary(reason: "screen-locked", status: .locked, phase: 4)
        XCTAssertEqual(events.last?.0, .locked)
        XCTAssertEqual(events.last?.2, "screen-locked")
        XCTAssertNil(env.nextWakeDeadlineMs, "Latched screen lock must halt periodic patrol")

        // 2. DarkWake signal while still locked OR non-latching `.unknown` (console-unavailable /
        //    lock-state-unavailable) runs bounded verification without unlatching and returns to 0 Hz.
        let consoleUnavailable = DesktopValidationSnapshot(
            assessment: DesktopAssessment(
                sessionAvailable: true,
                onConsole: false,
                loginDone: true,
                screenLocked: false
            ),
            accessibilityTrusted: false
        )
        let lockStateUnavailable = DesktopValidationSnapshot(
            assessment: DesktopAssessment(
                sessionAvailable: true,
                onConsole: true,
                loginDone: true,
                screenLocked: nil
            ),
            accessibilityTrusted: false
        )
        for (idx, darkSnapshot) in [locked, consoleUnavailable, lockStateUnavailable].enumerated() {
            let baseMs = Int64(1_000 + idx * 10_000)
            nextSnapshot.withLock { $0 = darkSnapshot }
            clock.monotonicMs = baseMs
            let wakeupsBeforeDarkWake = wakeups
            env.noteDesktopWakeOrUnlockSignal(phase: 10)
            XCTAssertEqual(env.nextWakeDeadlineMs, baseMs)
            let eventsBeforeDarkWake = events.count
            env.poll()
            drainUntilWakeups(wakeupsBeforeDarkWake + 2)
            XCTAssertEqual(events.count, eventsBeforeDarkWake, "DarkWake non-unlocked probe must not unlatch or spam desktopEvent")
            // Advance past the 5s verification window so bounded probing terminates back to 0 Hz.
            clock.monotonicMs = baseMs + NativeEnvironment.unlockVerificationWindowMs
            env.poll()
            XCTAssertNil(env.nextWakeDeadlineMs, "Expired DarkWake verification window must return to 0 Hz")
        }

        // 3. Re-lock arriving while an unlock-verification probe is in flight drops the stale unlocked completion.
        nextSnapshot.withLock { $0 = unlocked }
        blockNextProbe.withLock { $0 = true }
        clock.monotonicMs = 40_000
        env.noteDesktopWakeOrUnlockSignal(phase: 13)
        env.poll()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

        let wakeupsBeforeRelock = wakeups
        let eventsBeforeRelock = events.count
        env.noteDesktopLockBoundary(reason: "screen-locked", status: .locked, phase: 4)
        XCTAssertEqual(events.count, eventsBeforeRelock + 1)
        XCTAssertEqual(events.last?.0, .locked)
        probeRelease.signal()
        drainUntilWakeups(wakeupsBeforeRelock + 2)
        XCTAssertEqual(events.count, eventsBeforeRelock + 1, "Stale unlocked probe must never override a newer lock boundary")
        XCTAssertNil(env.nextWakeDeadlineMs)

        // 4. In-flight unlock probe launched before the 5s cutoff is preserved even if an
        //    intervening `poll()` runs at `>= deadline` before the probe completes.
        nextSnapshot.withLock { $0 = unlocked }
        blockNextProbe.withLock { $0 = true }
        clock.monotonicMs = 50_000
        env.noteDesktopWakeOrUnlockSignal(phase: 13)
        XCTAssertEqual(env.nextWakeDeadlineMs, 50_000)
        clock.monotonicMs = 50_000 + NativeEnvironment.unlockVerificationWindowMs - 50
        env.poll()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

        // Intervening heartbeat/step poll past deadline must NOT drop the in-flight probe.
        clock.monotonicMs = 50_000 + NativeEnvironment.unlockVerificationWindowMs + 10
        env.poll()
        let wakeupsBeforeUnlock = wakeups
        probeRelease.signal()
        drainUntilWakeups(wakeupsBeforeUnlock + 1)
        XCTAssertEqual(events.last?.0, .unlocked)
        XCTAssertEqual(events.last?.1, true)
        XCTAssertEqual(env.nextWakeDeadlineMs, clock.monotonicMs + 250, "Verified unlock must restore normal 250ms desktop patrol")

        // 5. Fast lock->unlock where Probe #1 started while unlatched, observed screen-locked
        //    on the background queue, and `noteDesktopWakeOrUnlockSignal` arrived on main before
        //    Probe #1 completed must still fail-closed on Probe #1 AND arm bounded unlock verification
        //    so Probe #2 auto-recovers instead of stranding at 0 Hz.
        let probe1Snapshot = Mutex(locked)
        var probeCalls = 0
        let probeCallsLock = Mutex(0)
        let probe1Started = DispatchSemaphore(value: 0)
        let probe1Release = DispatchSemaphore(value: 0)
        let fastClock = FakeClock()
        fastClock.monotonicMs = 10_000
        let fastWorker = WorkerManager(executable: "/usr/bin/true", fixture: false, scenario: "allowed", eventQueue: nil, clock: fastClock)
        let fastEnv = NativeEnvironment(
            fixture: false,
            scenario: "allowed",
            worker: fastWorker,
            clock: fastClock,
            desktopProbeRunner: { _ in
                let call = probeCallsLock.withLock { c -> Int in
                    c += 1
                    return c
                }
                if call == 1 {
                    return unlocked
                }
                if call == 2 {
                    // Background Probe #1 captures `.locked`, then waits while main receives unlock.
                    let snap = probe1Snapshot.withLock { $0 }
                    probe1Started.signal()
                    _ = probe1Release.wait(timeout: .now() + .seconds(2))
                    return snap
                }
                return unlocked
            },
            secureInputProvider: { false }
        )
        defer { fastEnv.endMonitoring() }

        var fastEvents: [(DesktopStatus, Bool, String)] = []
        var fastWakeups = 0
        fastEnv.desktopEvent = { [weak fastEnv] status, ax in
            fastEvents.append((status, ax, fastEnv?.desktopReason ?? ""))
        }
        fastEnv.onWakeup = { fastWakeups += 1 }

        func drainFastWakeups(_ target: Int) {
            let deadline = Date().addingTimeInterval(2.0)
            while fastWakeups < target && Date() < deadline {
                _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
            XCTAssertGreaterThanOrEqual(fastWakeups, target)
        }

        let initial = fastEnv.beginMonitoring()
        XCTAssertEqual(initial.desktop, .unlocked)
        XCTAssertTrue(initial.accessibility)

        // Launch Probe #1 while unlatched; it reads `.locked` on background queue and blocks.
        fastClock.monotonicMs = 10_250
        fastEnv.poll()
        XCTAssertEqual(probe1Started.wait(timeout: .now() + .seconds(2)), .success)

        // User unlocks quickly before Probe #1 returns to main (`boundary.isLatched` is still false).
        fastClock.monotonicMs = 10_350
        fastEnv.noteDesktopWakeOrUnlockSignal(phase: 13)

        // Release Probe #1: must fail-closed with `.locked`, AND immediately arm unlock verification.
        let wakeupsBeforeProbe1Done = fastWakeups
        fastClock.monotonicMs = 10_450
        probe1Release.signal()
        drainFastWakeups(wakeupsBeforeProbe1Done + 1)
        XCTAssertEqual(fastEvents.last?.0, .locked)
        XCTAssertEqual(fastEvents.last?.2, "screen-locked")
        XCTAssertEqual(fastEnv.nextWakeDeadlineMs, 10_450, "Pending wake signal during in-flight lock probe must arm immediate verification")

        // Next poll runs Probe #2, verifies `.unlocked`, clears latch, and restores 250ms patrol.
        let wakeupsBeforeProbe2 = fastWakeups
        fastEnv.poll()
        drainFastWakeups(wakeupsBeforeProbe2 + 1)
        probeCalls = probeCallsLock.withLock { $0 }
        XCTAssertGreaterThanOrEqual(probeCalls, 3)
        XCTAssertEqual(fastEvents.last?.0, .unlocked)
        XCTAssertEqual(fastEvents.last?.1, true)
        XCTAssertEqual(fastEnv.nextWakeDeadlineMs, 10_450 + 250)

        // 6. Scenario A (slow wake probe spans screenIsUnlocked near/past 5s deadline) and
        //    Scenario B (pre-lock patrol probe completes after lock + screenIsUnlocked near/past 5s):
        //    neither stale in-flight probe may swallow the newer unlock signal or strand capture at 0 Hz.
        // Scenario A:
        nextSnapshot.withLock { $0 = locked }
        clock.monotonicMs = 70_000
        env.noteDesktopLockBoundary(reason: "screen-locked", status: .locked, phase: 4)
        XCTAssertNil(env.nextWakeDeadlineMs)

        blockNextProbe.withLock { $0 = true }
        env.noteDesktopWakeOrUnlockSignal(phase: 10) // didWake arms window [70_000, 75_000)
        env.poll()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

        // User unlocks via Touch ID while the slow didWake probe is still blocked holding `.locked`.
        clock.monotonicMs = 70_200
        env.noteDesktopWakeOrUnlockSignal(phase: 13) // screenIsUnlocked (seq advances past Probe #1)

        // Slow Probe #1 finally finishes near the deadline with stale `.locked`;
        // nextCheck must arm immediately at `now` instead of clearing the verification window.
        clock.monotonicMs = 75_000
        let wakeupsBeforeSlowWakeDone = wakeups
        let eventsBeforeSlowWakeDone = events.count
        probeRelease.signal()
        drainUntilWakeups(wakeupsBeforeSlowWakeDone + 1)
        XCTAssertEqual(events.count, eventsBeforeSlowWakeDone, "Stale locked wake probe must not unlatch")
        XCTAssertEqual(env.nextWakeDeadlineMs, 75_000, "Newer screenIsUnlocked must refresh verification immediately")

        nextSnapshot.withLock { $0 = unlocked }
        let wakeupsBeforeScenarioARecover = wakeups
        env.poll()
        drainUntilWakeups(wakeupsBeforeScenarioARecover + 1)
        XCTAssertEqual(events.last?.0, .unlocked)
        XCTAssertEqual(events.last?.1, true)
        XCTAssertEqual(env.nextWakeDeadlineMs, 75_000 + 250)

        // Scenario B: unlatched patrol probe starts, then lock + fast unlock arrive while it is in flight,
        // and the stale pre-lock probe completes past the initial 5s cutoff.
        nextSnapshot.withLock { $0 = unlocked }
        blockNextProbe.withLock { $0 = true }
        clock.monotonicMs = 90_000
        env.poll()
        XCTAssertEqual(probeStarted.wait(timeout: .now() + .seconds(2)), .success)

        clock.monotonicMs = 90_050
        env.noteDesktopLockBoundary(reason: "screen-locked", status: .locked, phase: 4)
        clock.monotonicMs = 90_100
        env.noteDesktopWakeOrUnlockSignal(phase: 13) // arms [90_100, 95_100)

        // Pre-lock stale probe completes past 95_100 (`observationNegativeEpoch != negativeBoundaryEpoch`).
        clock.monotonicMs = 95_150
        let wakeupsBeforeStalePatrolDone = wakeups
        let eventsBeforeStalePatrolDone = events.count
        probeRelease.signal()
        drainUntilWakeups(wakeupsBeforeStalePatrolDone + 1)
        XCTAssertEqual(events.count, eventsBeforeStalePatrolDone, "Stale pre-lock probe must be dropped without unlatching")
        XCTAssertEqual(env.nextWakeDeadlineMs, 95_150, "Stale pre-lock probe must preserve newer unlock signal immediately")

        let wakeupsBeforeScenarioBRecover = wakeups
        env.poll()
        drainUntilWakeups(wakeupsBeforeScenarioBRecover + 1)
        XCTAssertEqual(events.last?.0, .unlocked)
        XCTAssertEqual(events.last?.1, true)
        XCTAssertEqual(env.nextWakeDeadlineMs, 95_150 + 250)
    }
}
