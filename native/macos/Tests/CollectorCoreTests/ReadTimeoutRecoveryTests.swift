import XCTest
import HistoryContract
@testable import CollectorCore

// The cleanup result is the transport's claim about the exact aborted child.
// Readiness is deliberately independent: empty pipes are not proof of reap.
private final class TimeoutRecoveryEnvironment: CollectorEnvironment {
    var desktop: DesktopStatus = .unlocked
    var desktopReason = "desktop-unavailable"
    var accessibility = true
    var secureInputBlocked = false
    var inputPermission = true
    var coarseHealthy = true
    var disabledGraceDeadlineMs: Int64?
    var onGraceCheck: (() -> Void)?
    var ready = true
    var abortResult: ReadTimeoutCleanup = .reaped
    var cleanupResult: ReadTimeoutCleanup = .reaped
    var duringValidation: (() -> Void)?
    var duringPreAbort: (() -> Void)?
    var duringAbort: (() -> Void)?
    var aborted: [ReadTicket] = []
    var launched: [ReadTicket] = []
    private var owned: ReadTicket?
    var beginCalls = 0
    var validationCalls = 0
    var coarseBegins = 0
    var coarseEnds = 0
    var coarseActive = false
    var clearCalls = 0

    var inputActivityHealthy: Bool { coarseActive && coarseHealthy }
    func inputActivityDisabledGraceDeadlineMs() -> Int64? {
        onGraceCheck?()
        return coarseActive && !coarseHealthy ? disabledGraceDeadlineMs : nil
    }
    func inputMonitoringGranted() -> Bool { inputPermission }
    func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) {
        beginCalls += 1
        return (desktop, accessibility)
    }
    func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
        validationCalls += 1
        duringValidation?()
        return (desktop, accessibility)
    }
    func endMonitoring() {}
    func beginInputActivity(policy: CapturePolicy) -> Bool {
        coarseBegins += 1; coarseActive = true
        return true
    }
    func endInputActivity() { coarseEnds += 1; coarseActive = false }
    func clearInputActivity() { clearCalls += 1; duringPreAbort?() }
    func validateInputActivity(application: ApplicationIdentity) -> Bool { inputActivityHealthy }
    func readyForRead() -> Bool { ready }
    func launch(_ ticket: ReadTicket) { launched.append(ticket); owned = ticket }
    func cancelRead() { owned = nil }
    func retireRead() {}
    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup {
        aborted.append(ticket)
        guard owned == ticket else { return .ineligible }
        owned = nil // Once sealed, this fake transport cannot issue it again.
        duringAbort?()
        return abortResult
    }
    func timedOutReadCleanup() -> ReadTimeoutCleanup { cleanupResult }
}

private final class TimeoutRecoveryHarness {
    let clock = FakeClock()
    let env = TimeoutRecoveryEnvironment()
    let engine: CollectorEngine
    let app = ApplicationIdentity(applicationId: "test.allowed", processId: 42, processStartTime: "synthetic-birth")
    var frames: [JSONValue] = []
    var queued: [JSONValue] = []

    init(inputActivity: Bool = false, sampleIntervalMs: Int = 1_000, lease: Int = 30_000) throws {
        engine = CollectorEngine(ownerId: "owner", instanceId: "instance", deviceId: "device", osSessionId: "session",
                                 desktopId: "desktop", fixture: true, environment: env, clock: clock)
        engine.emit = { [weak self] frame in
            self?.frames.append(frame)
            if frame["type"] == .string("observation") { self?.queued.append(frame) }
        }
        engine.discardQueuedObservations = { [weak self] in self?.queued.removeAll() }
        try configure(CapturePolicy(inputActivity: inputActivity, sampleIntervalMs: sampleIntervalMs,
                                    readTimeoutMs: 1_500, inputText: true), revision: 1)
        control("start", lease: lease)
        tick(after: 50)
    }

    func configure(_ policy: CapturePolicy, revision: Int64) throws {
        engine.receive(.object(["protocolVersion": j(1), "type": .string("configure"), "requestId": .string("configure"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(revision),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy))]))
    }
    func control(_ command: String, lease: Int = 30_000) {
        engine.receive(.object(["protocolVersion": j(1), "type": .string("control"), "requestId": .string(command),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(engine.policyRevision),
            "command": .string(command), "leaseDurationMs": j(lease)]))
    }
    func tick(after delay: Int64 = 0) {
        clock.advance(delay); engine.tick()
    }
    func expire(_ ticket: ReadTicket) {
        tick(after: ticket.deadlineMonotonicMs - clock.monotonicMs)
    }
    func observations(_ kind: String) -> [JSONValue] {
        frames.filter { $0["payload"]?["kind"] == .string(kind) }
    }
    var stateFrames: [JSONValue] { frames.filter { $0["type"] == .string("state") } }
    var reason: JSONValue? { stateFrames.last?["reason"] }

    func reply(_ ticket: ReadTicket, text: String = "synthetic field", session: String = "synthetic-worker") -> ReadResult {
        var result = ReadResult(token: ticket.token, application: app,
            text: TextRead(text: text, source: "ax.range", totalLength: text.utf16.count, complete: true, missingReasons: []),
            captureStartMs: clock.unixMs, captureEndMs: clock.unixMs)
        result.sessionIdentity = .init(sessionId: session, windowId: "synthetic-window", nodeId: "synthetic-node",
                                       surfaceId: "synthetic-field", windowGeneration: 1, focusGeneration: 1)
        return result
    }
    func input(_ ticket: ReadTicket, text: String, epoch: Int64? = nil) throws -> InputTextEmission {
        // Used only alongside the first result from a new synthetic worker, when
        // the engine advances both generations for its newly resolved identity.
        let context = InputTextContext(target: .init(application: app, deviceId: "device", osSessionId: "session",
            desktopId: "desktop", windowId: "synthetic-window", windowGeneration: 1), surfaceId: "synthetic-field",
            captureEpoch: epoch ?? ticket.captureEpoch, foregroundGeneration: engine.foregroundGeneration + 1,
            focusGeneration: engine.focusGeneration + 1, policyRevision: ticket.policyRevision, privateState: .normal)
        var accumulator = InputTextAccumulator()
        accumulator.add(.init(context: context, eventKind: .text, text: text, modifiers: [], callbackTimeMs: clock.unixMs), source: .fixture)
        return try XCTUnwrap(accumulator.takeSegment(approvedContext: context))
    }
    func coarseSample() {
        engine.inputActivity(.init(application: app, category: .pointerRelease, callbackTimeMs: clock.unixMs))
    }
}

final class ReadTimeoutRecoveryTests: XCTestCase {
    func testExactReapStartsFreshEpochWithoutReplayingOldObservationsOrRestartingCoarseTap() throws {
        let h = try TimeoutRecoveryHarness(inputActivity: true)
        let first = try XCTUnwrap(h.engine.outstanding)
        let previousInput = try h.input(first, text: "prior input")
        var prior = h.reply(first)
        prior.inputRecords = [previousInput]
        h.engine.complete(prior)
        XCTAssertEqual(h.observations("text.snapshot").count, 1)
        XCTAssertEqual(h.observations("input.text").count, 1)
        XCTAssertFalse(h.queued.isEmpty)

        h.tick(after: 1_000)
        let expired = try XCTUnwrap(h.engine.outstanding)
        var lateReply = h.reply(expired, text: "expired material")
        lateReply.inputRecords = [previousInput]
        h.coarseSample() // An old bucket could complete on the deadline tick.
        let clears = h.env.clearCalls, tapEnds = h.env.coarseEnds, tapBegins = h.env.coarseBegins
        h.env.duringAbort = { [weak h] in
            guard let h else { return }
            XCTAssertNil(h.engine.outstanding)
            XCTAssertFalse(h.queued.contains { $0["payload"]?["kind"] != .string("gap") })
            let frameCount = h.frames.count
            h.engine.complete(lateReply)
            XCTAssertEqual(h.frames.count, frameCount, "Ingress closes before the transport handles abort")
        }
        h.expire(expired)
        h.env.duringAbort = nil
        XCTAssertEqual(h.env.aborted, [expired])
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.stateFrames.last?["requestId"], .string("read-recovery"))
        XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
        XCTAssertGreaterThan(h.engine.captureEpoch, expired.captureEpoch)
        XCTAssertNil(h.engine.outstanding)
        XCTAssertGreaterThan(h.env.clearCalls, clears)
        XCTAssertEqual(h.env.coarseEnds, tapEnds)
        XCTAssertFalse(h.queued.contains { $0["payload"]?["kind"] != .string("gap") })
        XCTAssertTrue(h.observations("input.activity").isEmpty)

        let validationCalls = h.env.validationCalls
        let beforeLate = h.frames.count
        h.engine.complete(lateReply)
        XCTAssertEqual(h.frames.count, beforeLate)
        h.engine.workerDirty()
        h.tick(after: 999)
        XCTAssertEqual(h.env.launched.count, 2)
        h.tick(after: 1)
        let retry = try XCTUnwrap(h.engine.outstanding)
        XCTAssertEqual(h.env.launched.count, 3)
        XCTAssertEqual(h.engine.state, "running")
        XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
        XCTAssertGreaterThan(h.env.validationCalls, validationCalls)
        XCTAssertEqual(h.env.beginCalls, 1, "Recovery is not a new user start/resume")
        XCTAssertEqual(h.env.coarseBegins, tapBegins)
        XCTAssertNotEqual(retry.token, expired.token)
        XCTAssertGreaterThan(retry.captureEpoch, expired.captureEpoch)
        XCTAssertNil(retry.hint)
        XCTAssertEqual(retry.policy, expired.policy)
        XCTAssertEqual(retry.policyRevision, expired.policyRevision)
        XCTAssertEqual(retry.deadlineMonotonicMs, h.clock.monotonicMs + 1_500)
        let gaps = h.observations("gap")
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?["payload"]?["reason"], .string("timeout"))
        XCTAssertEqual(gaps.first?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
        XCTAssertEqual(gaps.first?["target"]?["kind"], .string("unresolved"))
        XCTAssertNil(gaps.first?["payload"]?["providerApplicationId"])
        XCTAssertEqual(gaps.first?["stamp"]?["captureEpoch"], j(retry.captureEpoch))
        let reopenedAt = try XCTUnwrap(h.frames.lastIndex { $0["reason"] == .string("read-timeout-recovered") })
        let gapAt = try XCTUnwrap(h.frames.firstIndex { $0["payload"]?["kind"] == .string("gap") })
        XCTAssertLessThan(reopenedAt, gapAt, "The Host must see the new running epoch before the gap")

        let beforeReplay = h.frames.count
        h.engine.complete(lateReply)
        h.engine.complete(ReadResult(token: expired.token, reason: "input-monitoring-disabled",
            captureStartMs: h.clock.unixMs, captureEndMs: h.clock.unixMs))
        h.engine.workerReadDeadlineReached(expired)
        XCTAssertEqual(h.frames.count, beforeReplay)
        XCTAssertEqual(h.engine.outstanding, retry)
        var fresh = h.reply(retry, session: "replacement-worker")
        // Match every other current stamp/identity field so the old epoch is
        // what rejects this input nested inside an otherwise fresh reply.
        fresh.inputRecords = [try h.input(retry, text: "old epoch", epoch: expired.captureEpoch),
                              try h.input(retry, text: "fresh input")]
        h.engine.complete(fresh)
        XCTAssertEqual(h.observations("text.snapshot").compactMap { $0["payload"]?["text"]?.stringValue },
                       ["synthetic field", "synthetic field"])
        XCTAssertEqual(h.observations("input.text").compactMap { $0["payload"]?["text"]?.stringValue },
                       ["prior input", "fresh input"])
        XCTAssertTrue(h.observations("input.activity").isEmpty)
        h.coarseSample()
        h.tick(after: 1_000)
        XCTAssertEqual(h.observations("input.activity").count, 1)
        let validator = try ContractValidator()
        for frame in h.frames { XCTAssertNoThrow(try validator.encodeFrame(frame)) }
    }

    func testDeadlineNotificationRequiresLiveCurrentTicketAndBoundedExactReap() throws {
        let h = try TimeoutRecoveryHarness()
        let ticket = try XCTUnwrap(h.engine.outstanding)
        h.env.abortResult = .awaitingExit
        h.env.cleanupResult = .awaitingExit
        h.engine.workerReadDeadlineReached(ticket)
        XCTAssertTrue(h.env.aborted.isEmpty, "An early callback is not a hard timeout")
        XCTAssertEqual(h.engine.outstanding, ticket)
        h.clock.advance(ticket.deadlineMonotonicMs - h.clock.monotonicMs)
        var wrongEpoch = ticket
        wrongEpoch.captureEpoch -= 1
        h.engine.workerReadDeadlineReached(wrongEpoch)
        XCTAssertTrue(h.env.aborted.isEmpty)
        h.engine.workerReadDeadlineReached(ticket)
        XCTAssertEqual(h.env.aborted, [ticket])
        XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
        h.tick(after: 999)
        XCTAssertEqual(h.env.launched.count, 1, "Ready, but exact exit is still unproved")
        h.env.cleanupResult = .reaped
        h.tick()
        XCTAssertEqual(h.env.launched.count, 1, "Exact reap does not shorten the backoff")
        h.control("heartbeat")
        XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
        h.tick(after: 1)
        XCTAssertEqual(h.env.launched.count, 2, "Reap wait and backoff overlap from timeout detection")
        XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
    }

    func testUnconfirmedOrIneligibleCleanupRequiresManualResumeEvenIfReadinessReturns() throws {
        for (abort, cleanup, reason): (ReadTimeoutCleanup, ReadTimeoutCleanup, String) in [
            (.unconfirmed, .reaped, "worker-exit-unconfirmed"),
            (.awaitingExit, .awaitingExit, "worker-exit-unconfirmed"),
            (.awaitingExit, .ineligible, "read-timeout-unrecoverable"),
            (.ineligible, .reaped, "read-timeout-unrecoverable"),
        ] {
            let h = try TimeoutRecoveryHarness()
            h.env.abortResult = abort; h.env.cleanupResult = cleanup
            let ticket = try XCTUnwrap(h.engine.outstanding)
            h.expire(ticket)
            h.tick(after: 1_000)
            XCTAssertEqual(h.reason, .string(reason))
            h.env.cleanupResult = .reaped
            h.engine.complete(h.reply(ticket))
            h.engine.desktopChanged(.unlocked, accessibility: true)
            h.engine.workerDirty()
            h.control("start")
            h.tick(after: 5_000)
            XCTAssertEqual(h.reason, .string(reason))
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.env.launched.count, 1)
            XCTAssertTrue(h.observations("text.snapshot").isEmpty)
        }
    }

    func testBackoffRespectsSamplingIntervalAndNoReadStartsWhileTransportIsNotReady() throws {
        let h = try TimeoutRecoveryHarness(sampleIntervalMs: 3_000)
        h.expire(try XCTUnwrap(h.engine.outstanding))
        h.engine.workerDirty()
        h.tick(after: 2_999)
        XCTAssertEqual(h.env.launched.count, 1)
        h.env.ready = false
        h.tick(after: 1)
        XCTAssertEqual(h.reason, .string("read-timeout-unrecoverable"))
        h.control("resume")
        h.tick(after: 50)
        XCTAssertEqual(h.engine.state, "paused", "Even owner Resume cannot overlap an unready transport")
        XCTAssertEqual(h.env.launched.count, 1)
        h.env.ready = true
        h.tick(after: 3_000)
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.env.launched.count, 1)
        XCTAssertNil(h.engine.outstanding)
        h.control("resume")
        h.tick(after: 50)
        XCTAssertEqual(h.engine.state, "running", "Only the owner's explicit resume lifts this pause")
        XCTAssertEqual(h.env.launched.count, 2)
    }

    func testThreeRecoveriesPerSlidingWindowDoNotResetOnSuccessOrAppSwitch() throws {
        let h = try TimeoutRecoveryHarness()
        for (attempt, delay): (Int, Int64) in [(1, 1_000), (2, 2_000), (3, 4_000)] {
            let expired = try XCTUnwrap(h.engine.outstanding)
            h.expire(expired)
            let count = h.env.launched.count
            h.engine.workerDirty()
            if attempt == 2 {
                let count = h.frames.count
                h.engine.applicationEvent(.init(application: h.app, eventTimeMs: h.clock.unixMs))
                XCTAssertEqual(h.frames.count, count, "No context is published during the recovery pause")
            }
            h.tick(after: delay - 1)
            XCTAssertEqual(h.env.launched.count, count)
            h.tick(after: 1)
            XCTAssertEqual(h.env.launched.count, count + 1)
            let retry = try XCTUnwrap(h.engine.outstanding)
            if attempt == 1 {
                h.engine.complete(h.reply(retry))
                XCTAssertEqual(h.observations("text.snapshot").count, 1)
                h.engine.applicationEvent(.init(application: .init(applicationId: "test.allowed", processId: 99,
                    processStartTime: "synthetic-other-birth"), eventTimeMs: h.clock.unixMs))
                h.tick(after: 50)
                XCTAssertEqual(h.engine.outstanding?.hint?.application.processId, 99)
            } else if attempt == 2 {
                h.engine.complete(h.reply(retry))
                h.tick(after: 1_000)
            }
        }
        h.expire(try XCTUnwrap(h.engine.outstanding))
        XCTAssertEqual(h.reason, .string("read-timeout-exhausted"))
        let count = h.env.launched.count
        h.engine.desktopChanged(.unlocked, accessibility: true)
        h.engine.workerDirty()
        for _ in 0..<3 { h.control("heartbeat"); h.tick(after: 23_000) }
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.reason, .string("read-timeout-exhausted"), "Aging out must not clear a latched pause")
        XCTAssertEqual(h.env.launched.count, count)
        XCTAssertEqual(h.stateFrames.filter { $0["reason"] == .string("read-timeout-recovered") }.count, 3)
    }

    func testSlidingWindowExpiresOnlyOlderRecoveryAttempts() throws {
        let h = try TimeoutRecoveryHarness()
        for (pause, delay): (Int64, Int64) in [(20_000, 1_000), (20_000, 2_000), (13_000, 4_000)] {
            h.expire(try XCTUnwrap(h.engine.outstanding))
            h.tick(after: delay)
            h.engine.complete(h.reply(try XCTUnwrap(h.engine.outstanding)))
            h.clock.advance(pause)
            h.control("heartbeat")
            h.tick()
        }
        // The first recovery has aged out; the next two have not.
        h.expire(try XCTUnwrap(h.engine.outstanding))
        let count = h.env.launched.count
        h.tick(after: 4_000)
        XCTAssertEqual(h.env.launched.count, count + 1)
        h.expire(try XCTUnwrap(h.engine.outstanding))
        XCTAssertEqual(h.reason, .string("read-timeout-exhausted"), "Expiry must not reset the whole window")
    }

    func testRecoveryUsesFreshDesktopPermissionPrivacyAndListenerGates() throws {
        let denials: [(String, (TimeoutRecoveryEnvironment) -> Void)] = [
            ("screen-locked", { $0.desktop = .locked; $0.desktopReason = "screen-locked" }),
            ("desktop-unavailable", { $0.desktop = .unknown }),
            ("permission-denied", { $0.accessibility = false }),
            ("secure-input-active", { $0.secureInputBlocked = true }),
            ("input-monitoring-required", { $0.inputPermission = false }),
            ("input-monitoring-disabled", { $0.coarseHealthy = false }),
        ]
        for (reason, deny) in denials {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            h.expire(try XCTUnwrap(h.engine.outstanding))
            let tapBegins = h.env.coarseBegins
            deny(h.env) // Without an intervening desktop- or listener-event callback.
            h.tick(after: 1_000)
            XCTAssertEqual(h.engine.state, "paused", reason)
            XCTAssertEqual(h.reason, .string(reason))
            XCTAssertNil(h.engine.outstanding, reason)
            h.env.desktop = .unlocked; h.env.accessibility = true; h.env.secureInputBlocked = false
            h.env.inputPermission = true; h.env.coarseHealthy = true
            h.engine.desktopChanged(.unlocked, accessibility: true)
            h.tick(after: 3_000)
            XCTAssertEqual(h.engine.state, "paused", reason)
            XCTAssertEqual(h.env.launched.count, 1, reason)
            XCTAssertEqual(h.env.coarseBegins, tapBegins, reason)
        }
    }

    func testPendingRecoveryCannotOutliveOwnerOrObservedFaultBoundary() throws {
        for boundary in ["pause", "stop", "configure", "lock", "secure", "AX revoked", "Input Monitoring revoked", "worker-fault", "coarse-fault", "parent", "lease"] {
            // With inputText alone there is no surviving coarse tap to report revocation.
            let h = try TimeoutRecoveryHarness(inputActivity: boundary != "Input Monitoring revoked",
                                               lease: boundary == "lease" ? 2_000 : 30_000)
            let old = try XCTUnwrap(h.engine.outstanding)
            h.expire(old)
            var expected = "paused"
            switch boundary {
            case "pause": h.control("pause")
            case "stop": h.control("stop"); expected = "stopped"
            case "configure": try h.configure(CapturePolicy(enabled: false), revision: 2); expected = "ready"
            case "lock": h.engine.desktopChanged(.locked, accessibility: false)
            case "secure": h.engine.secureInputDetected()
            case "AX revoked": h.engine.desktopChanged(.unlocked, accessibility: false)
            case "Input Monitoring revoked":
                h.env.inputPermission = false
                h.engine.desktopChanged(.unlocked, accessibility: true)
                h.env.inputPermission = true
            case "worker-fault": h.engine.inputSessionUnavailable("input-monitoring-disabled")
            case "coarse-fault": h.engine.inputActivityUnavailable("input-monitoring-disabled")
            case "parent": h.engine.tick(parentAlive: false); expected = "stopped"
            case "lease": expected = "stopped"
            default: XCTFail("Unhandled boundary")
            }
            h.engine.complete(h.reply(old))
            h.engine.desktopChanged(.unlocked, accessibility: true)
            h.tick(after: 5_000)
            XCTAssertEqual(h.engine.state, expected, boundary)
            XCTAssertEqual(h.env.launched.count, 1, boundary)
            XCTAssertTrue(h.observations("text.snapshot").isEmpty, boundary)
            XCTAssertFalse(h.stateFrames.contains { $0["reason"] == .string("read-timeout-recovered") }, boundary)
        }
    }

    func testFreshValidationCannotOverrunLeaseOrReopenReentrantOwnerPause() throws {
        for leaseExpires in [true, false] {
            let h = try TimeoutRecoveryHarness(lease: leaseExpires ? 2_600 : 30_000)
            h.expire(try XCTUnwrap(h.engine.outstanding))
            h.env.duringValidation = { [weak h] in
                if leaseExpires { h?.clock.advance(100) }
                else { h?.control("pause") }
            }
            h.tick(after: 1_000) // Clock is 2,650 before the gate; the short lease expires at 2,700.
            XCTAssertEqual(h.env.launched.count, 1)
            XCTAssertNil(h.engine.outstanding)
            h.tick()
            XCTAssertEqual(h.engine.state, leaseExpires ? "stopped" : "paused")
            XCTAssertEqual(h.reason, .string(leaseExpires ? "lease-expired" : "user-paused"))
        }
    }

    func testGenuineInputFailureNeverEntersTimeoutRecovery() throws {
        for (reason, late): (String, Bool) in [("input-monitoring-disabled", false), ("input-monitoring-required", true)] {
            let h = try TimeoutRecoveryHarness()
            let ticket = try XCTUnwrap(h.engine.outstanding)
            let result = ReadResult(token: ticket.token, reason: reason, captureStartMs: h.clock.unixMs, captureEndMs: h.clock.unixMs)
            if late { h.clock.advance(1_500) }
            h.engine.complete(result)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string(reason))
            h.engine.desktopChanged(.unlocked, accessibility: true)
            h.engine.workerDirty()
            h.tick(after: 5_000)
            XCTAssertTrue(h.env.aborted.isEmpty, "A listener failure is not a read timeout")
            XCTAssertEqual(h.env.launched.count, 1)
            XCTAssertTrue(h.observations("text.snapshot").isEmpty)
        }
    }

    func testLateCompletionEntersBoundedRecoveryAndDropsLateContent() throws {
        let h = try TimeoutRecoveryHarness()
        let ticket = try XCTUnwrap(h.engine.outstanding)
        let lateReply = h.reply(ticket, text: "late content must be dropped")
        h.clock.advance(1_500)
        h.engine.complete(lateReply)
        XCTAssertEqual(h.env.aborted, [ticket])
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
        XCTAssertGreaterThan(h.engine.captureEpoch, ticket.captureEpoch)
        XCTAssertTrue(h.observations("text.snapshot").isEmpty)
        h.tick(after: 1_000)
        XCTAssertEqual(h.engine.state, "running")
        XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
        XCTAssertEqual(h.env.launched.count, 2)
        let retry = try XCTUnwrap(h.engine.outstanding)
        XCTAssertEqual(retry.readOnlyAXEnablement, true)
        h.engine.complete(h.reply(retry, text: "fresh recovered text"))
        XCTAssertEqual(h.observations("text.snapshot").compactMap { $0["payload"]?["text"]?.stringValue }, ["fresh recovered text"])
    }

    func testFourthTimeoutExhaustionDoesNotOverwriteSynchronousInputOrSecureInputBoundary() throws {
        for boundary in ["input", "secure-input"] {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            for delay: Int64 in [1_000, 2_000, 4_000] {
                h.expire(try XCTUnwrap(h.engine.outstanding))
                h.tick(after: delay)
            }
            let fourth = try XCTUnwrap(h.engine.outstanding)
            let launchedBeforeFourth = h.env.launched.count
            let coarseBeginsBeforeFourth = h.env.coarseBegins
            h.env.duringAbort = { [weak h] in
                guard let h else { return }
                if boundary == "input" {
                    h.engine.inputSessionUnavailable("input-monitoring-required")
                } else {
                    h.engine.secureInputDetected()
                }
            }
            h.expire(fourth)
            h.env.duringAbort = nil
            XCTAssertEqual(h.engine.state, "paused", boundary)
            let expectedReason = boundary == "input" ? "input-monitoring-required" : "secure-input-active"
            let expectedRequestId = boundary == "input" ? "input" : "desktop"
            XCTAssertEqual(h.reason, .string(expectedReason), boundary)
            XCTAssertEqual(h.stateFrames.last?["requestId"], .string(expectedRequestId), boundary)
            // Unlocking / polling after Secure Input ends must never auto-resume
            // without a retirement ACK or recreate the destroyed coarse tap.
            h.engine.desktopChanged(.unlocked, accessibility: true)
            h.tick(after: 5_000)
            XCTAssertEqual(h.engine.state, "paused", boundary)
            XCTAssertEqual(h.reason, .string(expectedReason), boundary)
            XCTAssertEqual(h.env.launched.count, launchedBeforeFourth, boundary)
            XCTAssertEqual(h.env.coarseBegins, coarseBeginsBeforeFourth, boundary)
            XCTAssertFalse(h.env.coarseActive, boundary)
        }
    }

    func testReadRecoveryDefersWhileCoarseTapIsInDisabledGraceAndBlocksIfGraceExpires() throws {
        // Subcase 1: Tap temporarily disabled in grace when recovery.due arrives;
        // recovery defers to graceDeadline, extends cleanly on a second grace tick
        // without spinning at 1ms, and succeeds once re-enabled.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let ticket = try XCTUnwrap(h.engine.outstanding)
            h.expire(ticket)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("read-timeout-recovering"))

            h.env.coarseHealthy = false
            h.clock.advance(1_000)
            let graceUntil1 = h.clock.monotonicMs + 50
            h.env.disabledGraceDeadlineMs = graceUntil1
            h.engine.tick()
            // Must remain in read recovery (not permanently blocked) and advance nextWakeDeadlineMs.
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, graceUntil1)
            XCTAssertTrue(h.env.coarseActive)

            // At graceUntil1, an extended grace deadline strictly > now advances due again (no 1ms spin).
            h.clock.advance(50)
            let graceUntil2 = h.clock.monotonicMs + 50
            h.env.disabledGraceDeadlineMs = graceUntil2
            h.engine.tick()
            XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, graceUntil2)

            // Tap recovers via `.tapDisabledByTimeout`; next tick at graceUntil2 resumes cleanly.
            h.env.coarseHealthy = true
            h.env.disabledGraceDeadlineMs = nil
            h.tick(after: 50)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
            XCTAssertEqual(h.env.launched.count, 2)
        }

        // Subcase 2: Grace returns an already-expired deadline (<= now) -> fail closed
        // immediately rather than leaving recovery.due <= now in a 1ms spin loop.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            h.expire(try XCTUnwrap(h.engine.outstanding))
            h.env.coarseHealthy = false
            h.clock.advance(1_000)
            h.env.disabledGraceDeadlineMs = h.clock.monotonicMs
            h.engine.tick()
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("input-monitoring-disabled"))
            XCTAssertFalse(h.env.coarseActive)
        }

        // Subcase 3: Synchronous grace poll faults with TCC revocation -> preserve primary reason.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            h.expire(try XCTUnwrap(h.engine.outstanding))
            h.env.coarseHealthy = false
            h.env.disabledGraceDeadlineMs = nil
            h.env.onGraceCheck = { [weak h] in
                h?.engine.inputActivityUnavailable("input-monitoring-required")
            }
            h.tick(after: 1_000)
            h.env.onGraceCheck = nil
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("input-monitoring-required"))
        }
    }

    func testRetiringReadDeadlineWhileRunningRecoversAndPreservesPrivateWindowSuppression() throws {
        // Subcase 1: Retiring in-flight read after an app switch hits exact exit 76
        // while engine is running -> routes through bounded ReadRecovery and recovers.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.engine.applicationEvent(.init(application: h.app, eventTimeMs: h.clock.unixMs))
            XCTAssertNil(h.engine.outstanding)

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.env.aborted, [retiringTicket])
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("read-timeout-recovering"))

            h.tick(after: 1_000)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
            XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
        }

        // Subcase 2: Timeout recovery while privateWindowActivitySuppressed is active
        // must preserve suppression (never clear it without a verified non-private result).
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let first = try XCTUnwrap(h.engine.outstanding)
            var privateResult = ReadResult(
                token: first.token,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            )
            privateResult.surfaceFailure = .securityExcluded
            h.engine.complete(privateResult)

            h.tick(after: 1_000)
            let second = try XCTUnwrap(h.engine.outstanding)
            h.expire(second)
            XCTAssertEqual(h.reason, .string("read-timeout-recovering"))
            h.tick(after: 1_000)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("read-timeout-recovered"))

            h.coarseSample()
            h.tick(after: 1_000)
            XCTAssertTrue(h.observations("input.activity").isEmpty, "privateWindowActivitySuppressed must survive timeout recovery")
        }

        // Subcase 3: Non-76 (.ineligible) exit on retiring in-flight read reports
        // `requestId: "input"` and `worker-retirement-ack-failed` so Host pauses cleanly.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.abortResult = .ineligible
            h.engine.applicationEvent(.init(application: h.app, eventTimeMs: h.clock.unixMs))
            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.stateFrames.last?["requestId"], .string("input"))
            XCTAssertEqual(h.reason, .string("worker-retirement-ack-failed"))
        }

        // Subcase 4: Stale or duplicate workerRetiringReadDeadlineReached callbacks
        // are ignored once consumed or when a new read is already outstanding.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let firstTicket = try XCTUnwrap(h.engine.outstanding)
            h.engine.applicationEvent(.init(application: h.app, eventTimeMs: h.clock.unixMs))
            h.tick(after: 50)
            let liveTicket = try XCTUnwrap(h.engine.outstanding)
            h.clock.advance(firstTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            let abortedBefore = h.env.aborted.count
            h.engine.workerRetiringReadDeadlineReached(firstTicket)
            XCTAssertEqual(h.env.aborted.count, abortedBefore, "Stale retiring callback must not kill a live read")
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.engine.outstanding, liveTicket)
        }
    }

    func testRetiringReadDeadlineDuringSecureInputPreservesSecureInputPauseAndBoundsBudget() throws {
        // Subcase 1: Exact exit 76 (.reaped) during Secure Input preserves `.paused(.secureInput)`,
        // defers gap emission while Host dispatch is closed, and emits gap AFTER `secure-input-cleared`.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.env.aborted, [retiringTicket])
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"), "Must not overwrite secure-input pause with read-timeout-recovering")
            XCTAssertTrue(h.observations("gap").isEmpty, "Gap must be deferred until secure-input-cleared reopens Host dispatch")

            // Duplicate callback for already-consumed retiring ticket must be ignored.
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.env.aborted.count, 1)
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("secure-input-cleared"))
            XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
            let clearedAt = try XCTUnwrap(h.frames.lastIndex { $0["reason"] == .string("secure-input-cleared") })
            let gapAt = try XCTUnwrap(h.frames.lastIndex { $0["payload"]?["kind"] == .string("gap") })
            XCTAssertLessThan(clearedAt, gapAt, "Host must see secure-input-cleared before the deferred timeout gap")
        }

        // Subcase 2: `.awaitingExit` -> `.reaped` via `tick()` polls on a 25ms cadence while
        // preserving `.paused(.secureInput)`, then emits deferred gap on Secure Input clear.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.abortResult = .awaitingExit
            h.env.cleanupResult = .awaitingExit
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 25)
            XCTAssertTrue(h.observations("gap").isEmpty)

            h.tick(after: 100)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

            h.env.cleanupResult = .reaped
            h.tick(after: 25)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))
            XCTAssertTrue(h.observations("gap").isEmpty)

            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("secure-input-cleared"))
            XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
        }

        // Subcase 3: `.awaitingExit` exceeding the 1s reap cutoff OR `.ineligible` latches
        // `worker-retirement-ack-failed` (`requestId: "input"`) and blocks automatic Secure Input resume.
        for mode in ["reap-timeout", "ineligible"] {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.abortResult = mode == "ineligible" ? .ineligible : .awaitingExit
            h.env.cleanupResult = .awaitingExit
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            if mode == "reap-timeout" {
                h.tick(after: 1_000)
            }
            XCTAssertEqual(h.engine.state, "paused", mode)
            XCTAssertEqual(h.stateFrames.last?["requestId"], .string("input"), mode)
            XCTAssertEqual(h.reason, .string("worker-retirement-ack-failed"), mode)
            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "paused", "\(mode) must remain latched after Secure Input ends")
        }

        // Subcase 4: Exhausting the 3/60s sliding timeout budget during Secure Input latches
        // `read-timeout-exhausted` with `requestId: "input"` so Host transitions cleanly from secure-input-suppressed.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            for delay: Int64 in [1_000, 2_000, 4_000] {
                h.expire(try XCTUnwrap(h.engine.outstanding))
                h.tick(after: delay)
            }
            let fourth = try XCTUnwrap(h.engine.outstanding)
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()
            h.clock.advance(fourth.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(fourth)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.stateFrames.last?["requestId"], .string("input"))
            XCTAssertEqual(h.reason, .string("read-timeout-exhausted"))
            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("read-timeout-exhausted"))
        }

        // Subcase 5: `desktopChanged(.unlocked, accessibility: true)` arriving BEFORE `tick()`
        // while `secureInputTimeoutReapStartedMs != nil` must resolve the pending reap first:
        // a non-76 `.ineligible` exit (even with `readyForRead == true`) must latch, never auto-resume.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.abortResult = .awaitingExit
            h.env.cleanupResult = .ineligible
            h.env.ready = true // Models WorkerManager.poll() clearing timedOutWorker after exit 70.
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

            // Background patrol completes with Secure Input cleared before `tick()` runs.
            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "paused", "Non-76 exit during Secure Input reap must NEVER silently resume")
            XCTAssertEqual(h.stateFrames.last?["requestId"], .string("input"))
            XCTAssertEqual(h.reason, .string("worker-retirement-ack-failed"))
            XCTAssertEqual(h.env.launched.count, 1)
        }

        // Subcase 6: Same race when child actually exited 76 (`.reaped` < 1s):
        // `desktopChanged` before `tick()` resolves the reap, resumes, and emits the deferred gap.
        do {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let retiringTicket = try XCTUnwrap(h.engine.outstanding)
            h.env.abortResult = .awaitingExit
            h.env.cleanupResult = .reaped
            h.env.ready = true
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()

            h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(retiringTicket)
            h.clock.advance(50)
            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "running")
            XCTAssertEqual(h.reason, .string("secure-input-cleared"))
            XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
        }
    }

    func testPreAbortHousekeepingStallDoesNotPoisonConfirmedReap() throws {
        // Reproduces a real macOS stall where pre-abort boundary housekeeping takes ~950ms
        // before abortTimedOutRead starts, then abortTimedOutRead reaps the child in 125ms
        // (< 1000ms from abort start, but > 1000ms from initial timeout detection).
        let h = try TimeoutRecoveryHarness()
        let ticket = try XCTUnwrap(h.engine.outstanding)
        var preAbortStalled = false
        h.env.duringPreAbort = {
            if !preAbortStalled {
                preAbortStalled = true
                h.clock.advance(950)
            }
        }
        h.env.duringAbort = {
            h.clock.advance(125)
        }
        h.env.abortResult = .reaped
        h.env.cleanupResult = .reaped

        h.expire(ticket)
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.reason, .string("read-timeout-recovering"),
                       "Confirmed synchronous reap must not be misclassified as worker-exit-unconfirmed due to pre-abort stall")
        // Backoff (1000ms from timeout detection) already elapsed (1075ms), so next tick recovers cleanly.
        h.tick()
        XCTAssertEqual(h.engine.state, "running")
        XCTAssertEqual(h.reason, .string("read-timeout-recovered"))
        XCTAssertEqual(h.env.launched.count, 2)

        // Conversely, an .awaitingExit worker must still time out 1000ms after reapStarted.
        let h2 = try TimeoutRecoveryHarness()
        let ticket2 = try XCTUnwrap(h2.engine.outstanding)
        var stalled2 = false
        h2.env.duringPreAbort = {
            if !stalled2 {
                stalled2 = true
                h2.clock.advance(950)
            }
        }
        h2.env.abortResult = .awaitingExit
        h2.env.cleanupResult = .awaitingExit
        h2.expire(ticket2)
        XCTAssertEqual(h2.reason, .string("read-timeout-recovering"))
        // Even after crossing started + 1000ms, nextWakeDeadlineMs must remain bounded by reapStarted + 1000ms (25ms poll step, no 1ms spin).
        h2.tick(after: 100)
        XCTAssertEqual(h2.engine.nextWakeDeadlineMs, h2.clock.monotonicMs + 25)
        h2.tick(after: 899)
        XCTAssertEqual(h2.reason, .string("read-timeout-recovering"), "Reap cutoff is measured from abort start, not pre-abort work")
        h2.tick(after: 1)
        XCTAssertEqual(h2.reason, .string("worker-exit-unconfirmed"))
    }

    func testSecureInputSynchronousRetireTimeoutEnforcesReapCutoff() throws {
        for cleanupResult: ReadTimeoutCleanup in [.reaped, .awaitingExit] {
            let h = try TimeoutRecoveryHarness(inputActivity: true)
            let ticket = try XCTUnwrap(h.engine.outstanding)
            h.env.secureInputBlocked = true
            h.engine.secureInputDetected()
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

            h.env.abortResult = cleanupResult
            h.env.duringAbort = { h.clock.advance(1_000) }
            h.clock.advance(ticket.deadlineMonotonicMs - h.clock.monotonicMs)
            h.engine.workerRetiringReadDeadlineReached(ticket)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("worker-retirement-ack-failed"),
                           "Synchronous secure-input retire cleanup exceeding 1000ms must fail closed immediately (\(cleanupResult))")

            h.env.secureInputBlocked = false
            h.engine.desktopChanged(.unlocked, accessibility: true)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.reason, .string("worker-retirement-ack-failed"))
        }
    }

    func testSecureInputDeferredTimeoutGapSurvivesInterveningScreenLockAndEmitsOnUnlock() throws {
        let h = try TimeoutRecoveryHarness(inputActivity: true)
        let retiringTicket = try XCTUnwrap(h.engine.outstanding)
        h.env.abortResult = .reaped
        h.env.ready = true
        h.env.secureInputBlocked = true
        h.engine.secureInputDetected()
        h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
        h.engine.workerRetiringReadDeadlineReached(retiringTicket)
        XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

        // Screen locks before Secure Input clears; worker reap already completed (ready == true).
        h.env.secureInputBlocked = false
        h.env.desktop = .locked
        h.env.desktopReason = "screen-locked"
        h.engine.desktopChanged(.locked, accessibility: false)
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.reason, .string("screen-locked"))

        // Unlocking resumes cleanly and emits the preserved deferred timeout gap.
        h.env.desktop = .unlocked
        h.engine.desktopChanged(.unlocked, accessibility: true)
        XCTAssertEqual(h.engine.state, "running")
        XCTAssertEqual(h.reason, .string("desktop-unlocked"))
        XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
    }

    func testSecureInputIndicatedDuringPendingTimeoutReapDoesNotFalselyLatch() throws {
        let h = try TimeoutRecoveryHarness(inputActivity: true)
        let retiringTicket = try XCTUnwrap(h.engine.outstanding)
        h.env.abortResult = .awaitingExit
        h.env.cleanupResult = .awaitingExit
        h.env.ready = false
        h.env.secureInputBlocked = true
        h.engine.secureInputDetected()
        h.clock.advance(retiringTicket.deadlineMonotonicMs - h.clock.monotonicMs)
        h.engine.workerRetiringReadDeadlineReached(retiringTicket)
        XCTAssertEqual(h.reason, .string("secure-input-suppressed"))

        // macOS kCGSSessionSecureInputPID (`secure-input-indicated`) reports desktop == .unknown
        // with accessibility == true and secureInputBlocked == true while reap is awaiting exit.
        h.env.desktop = .unknown
        h.env.desktopReason = "secure-input-indicated"
        h.engine.desktopChanged(.unknown, accessibility: true)
        XCTAssertEqual(h.engine.state, "paused")
        XCTAssertEqual(h.reason, .string("secure-input-suppressed"),
                       "secure-input-indicated during pending secure-input reap must NOT latch as desktop failure")

        // Once child reaps cleanly (exit 76) and Secure Input clears, recovery succeeds normally.
        h.env.cleanupResult = .reaped
        h.env.ready = true
        h.env.secureInputBlocked = false
        h.env.desktop = .unlocked
        h.env.desktopReason = "ready"
        h.engine.desktopChanged(.unlocked, accessibility: true)
        XCTAssertEqual(h.engine.state, "running")
        XCTAssertEqual(h.reason, .string("secure-input-cleared"))
        XCTAssertEqual(h.observations("gap").last?["payload"]?["diagnostic"]?["code"], .string("read-deadline"))
    }
}
