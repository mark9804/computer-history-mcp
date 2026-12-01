import XCTest
import Foundation
import Darwin
import ApplicationServices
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
}
