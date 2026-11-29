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
        writerQueue.asyncAfter(deadline: .now() + .milliseconds(1_200)) {
            _ = stopFrame.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
        }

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
}
