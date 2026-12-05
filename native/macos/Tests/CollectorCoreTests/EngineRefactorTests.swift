import XCTest
import HistoryContract
@testable import CollectorCore

final class EngineRefactorTests: XCTestCase {
    func testEngineLifecycleTransitionsAndNextWakeDeadlineMs() {
        let h = Harness()
        XCTAssertEqual(h.engine.lifecycle, .unconfigured)
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 30_000, "Unconfigured engine only wakes for lease expiry")

        h.configure(enabled: true)
        XCTAssertEqual(h.engine.lifecycle, .ready)
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 30_000)

        h.control("start", lease: 10_000)
        XCTAssertEqual(h.engine.lifecycle, .running)
        // Next read is scheduled at now + maxWaitMs (50ms), earlier than 10s lease.
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 50)

        h.clock.advance(50); h.engine.tick()
        let ticket = h.env.launched.last!
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, ticket.deadlineMonotonicMs)

        // Secure Input pauses in .secureInput mode without latching user pause.
        h.engine.secureInputDetected()
        XCTAssertEqual(h.engine.lifecycle, .paused(.secureInput))
        XCTAssertFalse(h.engine.lifecycle.isLatchedPause)

        // Owner pause replaces mode with latched pause.
        h.control("pause", lease: 10_000)
        XCTAssertEqual(h.engine.lifecycle, .paused(.latched(primaryReason: "user-paused")))
        XCTAssertTrue(h.engine.lifecycle.isLatchedPause)

        // Stop moves to .stopped and clears wake deadline.
        h.control("stop", lease: 10_000)
        XCTAssertEqual(h.engine.lifecycle, .stopped)
        XCTAssertNil(h.engine.nextWakeDeadlineMs)
    }

    func testReadRecoveryControllerSlidingWindowBackoffAndCleanupDecisions() {
        var controller = ReadRecoveryController()
        XCTAssertFalse(controller.pruneAndCheckExhausted(now: 1_000))

        let first = controller.beginAttempt(now: 1_000, reconciliationSpacing: 500, requestId: 11)
        XCTAssertEqual(first.recovery.attempt, 1)
        XCTAssertEqual(first.delay, 1_000)

        let second = controller.beginAttempt(now: 10_000, reconciliationSpacing: 500, requestId: 12)
        XCTAssertEqual(second.recovery.attempt, 2)
        XCTAssertEqual(second.delay, 2_000)

        let third = controller.beginAttempt(now: 20_000, reconciliationSpacing: 5_000, requestId: 13)
        XCTAssertEqual(third.recovery.attempt, 3)
        XCTAssertEqual(third.delay, 5_000, "Backoff respects reconciliationSpacing floor")

        XCTAssertTrue(controller.pruneAndCheckExhausted(now: 60_999))
        XCTAssertFalse(controller.pruneAndCheckExhausted(now: 61_000), "Oldest attempt aged out at 60s")

        XCTAssertEqual(controller.evaluateCleanup(.awaitingExit, recovery: first.recovery, now: 1_999), .waiting)
        XCTAssertEqual(controller.evaluateCleanup(.reaped, recovery: first.recovery, now: 1_999), .markReaped)
        var reaped = first.recovery
        reaped.reaped = true
        XCTAssertEqual(controller.evaluateCleanup(.reaped, recovery: reaped, now: 1_999), .alreadyReaped)
        XCTAssertEqual(controller.evaluateCleanup(.awaitingExit, recovery: first.recovery, now: 2_000),
                       .block(cause: "worker-exit-unconfirmed", reason: "worker-exit-unconfirmed"))
        XCTAssertEqual(controller.evaluateCleanup(.unconfirmed, recovery: first.recovery, now: 1_100),
                       .block(cause: "worker-exit-unconfirmed", reason: "worker-exit-unconfirmed"))
        XCTAssertEqual(controller.evaluateCleanup(.ineligible, recovery: first.recovery, now: 1_100),
                       .block(cause: "worker-ineligible", reason: "read-timeout-unrecoverable"))
    }

    func testSnapshotDeduplicatorExactUTF16ValidationAndRebaseInvariants() {
        var dedup = SnapshotDeduplicator()
        let app = ApplicationIdentity(applicationId: "test.allowed", processId: 42, processStartTime: "birth")
        let target = WireTarget.resolved(deviceId: "dev", osSessionId: "sess", desktopId: "desk",
                                         application: app, windowId: "win", windowGeneration: 1)
        let stamp = CaptureStamp(captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1)
        let gate = ContentGate(secure: "safe", privateState: "normal", policyRevision: 1)

        // Exact UTF-16 comparison: NFC "é" vs NFD "e\u{301}" must NOT deduplicate.
        let nfc = TextRead(text: "é", source: "ax.range", totalLength: 1, complete: true, missingReasons: [])
        let nfd = TextRead(text: "e\u{301}", source: "ax.range", totalLength: 2, complete: true, missingReasons: [])
        XCTAssertTrue(dedup.shouldEmitText(target: target, stamp: stamp, nodeId: "n1", fixture: false, read: nfc,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 10, gate: gate))
        XCTAssertFalse(dedup.shouldEmitText(target: target, stamp: stamp, nodeId: "n1", fixture: false, read: nfc,
                                            captureStartMs: 200, captureEndMs: 200, monotonicMs: 20, gate: gate))
        XCTAssertTrue(dedup.shouldEmitText(target: target, stamp: stamp, nodeId: "n1", fixture: false, read: nfd,
                                           captureStartMs: 300, captureEndMs: 300, monotonicMs: 30, gate: gate))

        // Surface diff rebase after skipped revision + invalid field pass-through (never hidden or repaired).
        let baseNode = SurfaceNodeRead(id: "n1", role: "editable", text: "hi", observedAtMs: 100,
                                       bounds: .init(x: 0, y: 0, width: 50, height: 20), boundsObservedAtMs: 100,
                                       axRole: "AXTextField", focused: true)
        let geo = SurfaceGeometry(windowSize: .init(width: 400, height: 300), observedAtMs: 100)
        let r1 = SurfaceReadResult(surfaceId: "s1", revision: 1, scope: "window", mode: "full",
                                   nodes: [baseNode], baseRevision: nil, added: [], updated: [], removed: [],
                                   truncated: false, missingReasons: [], complete: true, geometry: geo)
        XCTAssertEqual(dedup.decideSurface(target: target, stamp: stamp, focusAbsent: false, fixture: false, surface: r1,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 10, gate: gate),
                       .emit(rebaseDiffToFull: false))

        let r2Same = SurfaceReadResult(surfaceId: "s1", revision: 2, scope: "window", mode: "diff",
                                       nodes: [baseNode], baseRevision: 1, added: [], updated: [], removed: [],
                                       truncated: false, missingReasons: [], complete: true, geometry: geo)
        XCTAssertEqual(dedup.decideSurface(target: target, stamp: stamp, focusAbsent: false, fixture: false, surface: r2Same,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 20, gate: gate),
                       .skip)

        // r3 diffs against skipped r2 -> must rebase to full.
        var changedNode = baseNode
        changedNode.text = "bye"
        let r3Changed = SurfaceReadResult(surfaceId: "s1", revision: 3, scope: "window", mode: "diff",
                                          nodes: [changedNode], baseRevision: 2, added: [], updated: ["n1"], removed: [],
                                          truncated: false, missingReasons: [], complete: true, geometry: geo)
        XCTAssertEqual(dedup.decideSurface(target: target, stamp: stamp, focusAbsent: false, fixture: false, surface: r3Changed,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 30, gate: gate),
                       .emit(rebaseDiffToFull: true))

        // Invalid diff (missing baseRevision) must emit WITHOUT rebasing or caching.
        let malformedDiff = SurfaceReadResult(surfaceId: "s1", revision: 4, scope: "window", mode: "diff",
                                              nodes: [changedNode], baseRevision: nil, added: [], updated: [], removed: [],
                                              truncated: false, missingReasons: [], complete: true, geometry: geo)
        XCTAssertEqual(dedup.decideSurface(target: target, stamp: stamp, focusAbsent: false, fixture: false, surface: malformedDiff,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 40, gate: gate),
                       .emit(rebaseDiffToFull: false))

        // Invalid axRole (does not match ^AX[A-Za-z0-9]{1,62}$) must also pass through unhidden.
        var badRoleNode = changedNode
        badRoleNode.axRole = "NotAnAXRole!"
        let badRoleSurface = SurfaceReadResult(surfaceId: "s1", revision: 5, scope: "window", mode: "full",
                                               nodes: [badRoleNode], baseRevision: nil, added: [], updated: [], removed: [],
                                               truncated: false, missingReasons: [], complete: true, geometry: geo)
        XCTAssertEqual(dedup.decideSurface(target: target, stamp: stamp, focusAbsent: false, fixture: false, surface: badRoleSurface,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 50, gate: gate),
                       .emit(rebaseDiffToFull: false))
    }

    func testCapturePolicyTypedEnumsStayAlignedWithValidation() {
        let valid = CapturePolicy(textRange: "visible", applicationScope: "denylist", captureScope: "window", fieldSecurity: "denylist")
        XCTAssertEqual(valid.textRangeBasis, .visible)
        XCTAssertEqual(valid.applicationScopeMode, .denylist)
        XCTAssertEqual(valid.captureScopeMode, .window)
        XCTAssertEqual(valid.fieldSecuritySetting, .denylist)
        XCTAssertTrue(valid.hasValidTextSettings)

        var badScope = valid
        badScope.captureScope = "unknown-scope"
        XCTAssertNil(badScope.captureScopeMode)
        XCTAssertFalse(badScope.hasValidTextSettings)
        XCTAssertTrue(badScope.usesSessionWorker)
    }

    func testNextWakeDeadlineMsSkipsNextReadWhenWorkerNotReadyAndPollsUnreapedRecoveryAt25ms() throws {
        // P1-1: While worker is not ready (e.g. retiring), nextWakeDeadlineMs must NOT
        // return an expired `nextRead` (which would cause a 1000Hz timer spin).
        let h = Harness()
        h.configure(enabled: true)
        h.control("start", lease: 10_000)
        h.env.workerReady = false
        h.clock.advance(100) // past nextRead (+50ms)
        h.engine.tick()
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 9_900,
                       "Must not keep returning stale nextRead while workerReady is false")
        h.env.workerReady = true
        XCTAssertLessThanOrEqual(h.engine.nextWakeDeadlineMs ?? Int64.max, h.clock.monotonicMs,
                                 "Once workerReady flips true, due nextRead becomes visible immediately")

        // P1-2: Unreaped `.readRecovery` must wake every 25ms (capped at started + 1_000),
        // never jumping straight to `started + 1_000` where cleanup immediately fails.
        final class RecoveryEnv: CollectorEnvironment {
            var launched: [ReadTicket] = []
            var ready = true
            func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) { (.unlocked, true) }
            func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) { (.unlocked, true) }
            func endMonitoring() {}
            func inputMonitoringGranted() -> Bool { true }
            func launch(_ ticket: ReadTicket) { launched.append(ticket) }
            func cancelRead() {}
            func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup { ready = false; return .awaitingExit }
            func timedOutReadCleanup() -> ReadTimeoutCleanup { .awaitingExit }
            func readyForRead() -> Bool { ready }
        }
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 1_000
            var unixMs: Int64 = 10_000
        }
        let clock = FakeClock()
        let env = RecoveryEnv()
        let validator = try ContractValidator()
        let engine = CollectorEngine(ownerId: "o", instanceId: "i", deviceId: "d", osSessionId: "s",
                                     desktopId: "dk", fixture: false, environment: env, clock: clock, validator: validator)
        engine.receive(.object([
            "protocolVersion": .number(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "policy": .object([
                "enabled": .bool(true), "allowedApplicationIds": .array([.string("test.allowed")]),
                "inputText": .bool(true), "maxTextCodeUnits": .number(128), "maxPending": .number(8),
                "debounceMs": .number(10), "maxWaitMs": .number(50), "readTimeoutMs": .number(200),
            ]),
        ]))
        engine.receive(.object([
            "protocolVersion": .number(1), "type": .string("control"), "requestId": .string("st"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "command": .string("start"), "leaseDurationMs": .number(30_000),
        ]))
        clock.monotonicMs += 50; engine.tick()
        XCTAssertEqual(env.launched.count, 1)
        clock.monotonicMs += 200; engine.tick() // timeout at t=1_250 -> awaitingExit
        XCTAssertNotNil(engine.lifecycle.readRecovery)
        XCTAssertEqual(engine.lifecycle.readRecovery?.reaped, false)
        XCTAssertEqual(engine.nextWakeDeadlineMs, 1_250 + 25, "Unreaped recovery must retry waitpid after 25ms, not 1000ms")

        clock.monotonicMs = 2_240 // 10ms left before 1_000ms reap cutoff at 2_250
        XCTAssertEqual(engine.nextWakeDeadlineMs, 2_250, "25ms poll must still clamp to started + reapTimeoutMs")
    }

    func testSnapshotDeduplicatorEnforcesExactUTF16TargetMaxFrameBytesAndOuterEventId() {
        var dedup = SnapshotDeduplicator()
        let app = ApplicationIdentity(applicationId: "test.allowed", processId: 10, processStartTime: "birth-1")
        let nfcTarget = WireTarget.resolved(deviceId: "d", osSessionId: "s", desktopId: "dk", application: app, windowId: "win-\u{00E9}", windowGeneration: 1)
        let nfdTarget = WireTarget.resolved(deviceId: "d", osSessionId: "s", desktopId: "dk", application: app, windowId: "win-e\u{0301}", windowGeneration: 1)
        XCTAssertNotEqual(nfcTarget, nfdTarget, "WireTarget must compare strings by exact UTF-16 code units")

        let nfcId = WorkerSurfaceIdentity(sessionId: "s", windowId: "win-\u{00E9}", nodeId: "n", surfaceId: "sf", windowGeneration: 1, focusGeneration: 1)
        let nfdId = WorkerSurfaceIdentity(sessionId: "s", windowId: "win-e\u{0301}", nodeId: "n", surfaceId: "sf", windowGeneration: 1, focusGeneration: 1)
        XCTAssertNotEqual(nfcId, nfdId, "WorkerSurfaceIdentity must compare strings by exact UTF-16 code units")

        let stamp = CaptureStamp(captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1)
        let gate = ContentGate(secure: "safe", privateState: "normal", policyRevision: 1)
        let read = TextRead(text: "hello", source: "ax.value", totalLength: 5, selection: nil,
                            rangeStart: 0, rangeBasis: "prefix", complete: true, truncated: false, missingReasons: [])

        XCTAssertTrue(dedup.shouldEmitText(target: nfcTarget, stamp: stamp, nodeId: "n1", fixture: false, read: read,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 10, gate: gate))
        // NFD windowId differs by UTF-16 code units and MUST emit, not skip.
        XCTAssertTrue(dedup.shouldEmitText(target: nfdTarget, stamp: stamp, nodeId: "n1", fixture: false, read: read,
                                           captureStartMs: 100, captureEndMs: 100, monotonicMs: 20, gate: gate))

        // P2-1: instanceId of length 128 causes eventId "\(instanceId):1" length 130 > 128 -> must NOT deduplicate/hide.
        let longInstanceId = String(repeating: "a", count: 128)
        let blankRead = TextRead(text: "", source: "ax.value", totalLength: 0, selection: nil,
                                 rangeStart: 0, rangeBasis: "prefix", complete: true, truncated: false, missingReasons: [])
        XCTAssertTrue(dedup.shouldEmitText(instanceId: longInstanceId, nextSeq: 1, target: nfcTarget, stamp: stamp,
                                           nodeId: "n1", fixture: false, read: blankRead, captureStartMs: 100,
                                           captureEndMs: 100, monotonicMs: 30, gate: gate),
                      "Invalid outer eventId length > 128 must pass through unhidden")

        // P1-3: Oversized surface diff frame (> 65,536 bytes) must NOT be deduplicated/skipped.
        let cjkText = String(repeating: "\u{4E2D}", count: 85) // 85 UTF-16 units = 255 UTF-8 bytes
        let nodes: [SurfaceNodeRead] = (0..<96).map { i in
            let id = String(repeating: "\u{4E2D}", count: 80) + "-\(i)"
            return SurfaceNodeRead(id: id, parentId: nil, role: "text", text: cjkText,
                                   observedAtMs: 100, bounds: SurfaceBounds(x: 0, y: 0, width: 10, height: 10),
                                   boundsObservedAtMs: 100, axRole: "AXStaticText", focused: i == 0)
        }
        let geo = SurfaceGeometry(windowSize: SurfaceWindowSize(width: 800, height: 600), observedAtMs: 100)
        let fullSurface = SurfaceReadResult(surfaceId: "s1", revision: 1, scope: "window", mode: "full",
                                            nodes: nodes, baseRevision: nil, added: [], updated: [], removed: [],
                                            truncated: false, missingReasons: [], complete: true, geometry: geo)
        let buildFull: () -> JSONValue = {
            WireEnvelopeBuilder.observationMessage(
                instanceId: "i", seq: 1, eventTimeMs: 100, monotonicMs: 40,
                target: nfcTarget.json, stamp: stamp.json,
                payload: WireEnvelopeBuilder.surfaceSnapshotPayload(surface: fullSurface, fixture: false, captureStartMs: 100, captureEndMs: 100, gate: gate, rebaseDiffToFull: false)
            )
        }
        XCTAssertEqual(dedup.decideSurface(instanceId: "i", nextSeq: 1, target: nfcTarget, stamp: stamp, focusAbsent: false,
                                           fixture: false, surface: fullSurface, captureStartMs: 100, captureEndMs: 100,
                                           monotonicMs: 40, gate: gate, buildExactMessage: buildFull),
                       .emit(rebaseDiffToFull: false))

        let oversizedDiff = SurfaceReadResult(surfaceId: "s1", revision: 2, scope: "window", mode: "diff",
                                              nodes: nodes, baseRevision: 1, added: [], updated: nodes.map(\.id), removed: [],
                                              truncated: false, missingReasons: [], complete: true, geometry: geo)
        let buildDiff: () -> JSONValue = {
            WireEnvelopeBuilder.observationMessage(
                instanceId: "i", seq: 2, eventTimeMs: 100, monotonicMs: 50,
                target: nfcTarget.json, stamp: stamp.json,
                payload: WireEnvelopeBuilder.surfaceSnapshotPayload(surface: oversizedDiff, fixture: false, captureStartMs: 100, captureEndMs: 100, gate: gate, rebaseDiffToFull: false)
            )
        }
        XCTAssertGreaterThan((try! buildDiff().canonicalData().count) + 1, ContractLimits.maxFrameBytes)
        XCTAssertEqual(dedup.decideSurface(instanceId: "i", nextSeq: 2, target: nfcTarget, stamp: stamp, focusAbsent: false,
                                           fixture: false, surface: oversizedDiff, captureStartMs: 100, captureEndMs: 100,
                                           monotonicMs: 50, gate: gate, buildExactMessage: buildDiff),
                       .emit(rebaseDiffToFull: false),
                       "Oversized >65536 byte diff frame must NOT be deduplicated/skipped")
    }

    func testInputActivityUnavailablePreservesLatchedPrimaryReasonAndReentryStopNeverResurrects() throws {
        // P2-2: inputActivityUnavailable must preserve existing latched primary reason.
        let h = Harness()
        h.configure(enabled: true, inputActivity: true)
        h.control("start", lease: 10_000)
        h.control("pause", lease: 10_000)
        XCTAssertEqual(h.engine.lifecycle, .paused(.latched(primaryReason: "user-paused")))
        h.engine.inputActivityUnavailable("input-monitoring-disabled")
        XCTAssertEqual(h.engine.lifecycle, .paused(.latched(primaryReason: "user-paused")),
                       "Late inputActivityUnavailable must not clobber existing latched primaryReason")

        // P2-3: Synchronous stop() inside validateBeforeAccept() must not let complete() resurrect .stopped.
        final class ReentrantStopEnv: CollectorEnvironment {
            var launched: [ReadTicket] = []
            var onValidate: (() -> Void)?
            var secureInputBlocked = true
            func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) { (.unlocked, true) }
            func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
                onValidate?()
                return (.unlocked, true)
            }
            func endMonitoring() {}
            func inputMonitoringGranted() -> Bool { true }
            func launch(_ ticket: ReadTicket) { launched.append(ticket) }
            func cancelRead() {}
        }
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 100
            var unixMs: Int64 = 1_000
        }
        let clock = FakeClock()
        let env = ReentrantStopEnv()
        env.secureInputBlocked = false
        let engine = CollectorEngine(ownerId: "o", instanceId: "i", deviceId: "d", osSessionId: "s",
                                     desktopId: "dk", fixture: false, environment: env, clock: clock,
                                     validator: try ContractValidator())
        engine.receive(.object([
            "protocolVersion": .number(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "policy": .object([
                "enabled": .bool(true), "allowedApplicationIds": .array([.string("test.allowed")]),
                "inputText": .bool(true), "maxTextCodeUnits": .number(128), "maxPending": .number(8),
                "debounceMs": .number(10), "maxWaitMs": .number(50), "readTimeoutMs": .number(200),
            ]),
        ]))
        engine.receive(.object([
            "protocolVersion": .number(1), "type": .string("control"), "requestId": .string("st"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "command": .string("start"), "leaseDurationMs": .number(10_000),
        ]))
        clock.monotonicMs += 50; engine.tick()
        let ticket = try XCTUnwrap(env.launched.last)
        env.onValidate = {
            env.secureInputBlocked = true
            clock.monotonicMs = ticket.deadlineMonotonicMs + 10
            engine.stop("owner")
        }
        let result = ReadResult(token: ticket.token,
                                application: ApplicationIdentity(applicationId: "test.allowed", processId: 10, processStartTime: "b1"),
                                text: TextRead(text: "hi", source: "ax.value", totalLength: 2, selection: nil,
                                               rangeStart: 0, rangeBasis: "prefix", complete: true, truncated: false, missingReasons: []),
                                captureStartMs: 1_000, captureEndMs: 1_000)
        engine.complete(result)
        XCTAssertEqual(engine.lifecycle, .stopped, "Synchronous stop() during validateBeforeAccept must never be resurrected to .paused")
        XCTAssertTrue(engine.shouldExit)
    }

    func testSnapshotDeduplicatorTight65536ByteTextAndSingleNodeSurfaceBoundariesAndMenuActionReentry() throws {
        // R2-P1-7: Worst-case tight 65,536-byte text.snapshot and 1-node surface.snapshot
        // frames (escaped control chars + maxSafeInt numbers + scientific-notation Doubles)
        // must never underestimate frame size and hide or illegally rebase >65,536-byte frames.
        var dedup = SnapshotDeduplicator()
        let maxSafe: Int64 = 9_007_199_254_740_991
        let maxEsc128 = String(repeating: "\u{0000}", count: 128) // 128 UTF-16 units = 768 JSON bytes
        let maxEsc256 = String(repeating: "\u{0000}", count: 256) // 256 UTF-16 units = 1,536 JSON bytes
        let maxInst = String(repeating: "\u{0000}", count: 110) // eventId <= 127 UTF-16 units
        let app = ApplicationIdentity(applicationId: maxEsc256, processId: Int32.max, processStartTime: maxEsc128)
        let target = WireTarget.resolved(deviceId: maxEsc128, osSessionId: maxEsc128, desktopId: maxEsc128,
                                         application: app, windowId: maxEsc128, windowGeneration: maxSafe)
        let stamp = CaptureStamp(captureEpoch: maxSafe, foregroundGeneration: maxSafe, focusGeneration: maxSafe, policyRevision: maxSafe)
        let gate = ContentGate(secure: "not-declared-sensitive", privateState: "user-authorized", policyRevision: maxSafe)
        let reasons16 = ["visible-range-only"] + (1..<16).map { _ in maxEsc128 }
        // Calibrate exact control-char text count so small volatile ints fit <= 65,536
        // while maxSafeInt volatile ints push the exact same fingerprint just past 65,536.
        let makeTextRead: (Int) -> TextRead = { n in
            TextRead(text: String(repeating: "\u{0000}", count: n), source: "ax.range", totalLength: 10_000,
                     selection: TextSelection(start: 100, length: 50), rangeStart: 100,
                     rangeBasis: "visible", complete: false, truncated: true, missingReasons: reasons16)
        }
        let buildTextFor: (TextRead, Int64, Int64, Int64) -> () -> JSONValue = { read, capMs, monoMs, seqNum in
            return {
                let payload = WireEnvelopeBuilder.textSnapshotPayload(
                    snapshotSerial: seqNum, nodeId: maxEsc128, fixture: false, read: read,
                    captureStartMs: capMs, captureEndMs: capMs, gate: gate
                )
                return WireEnvelopeBuilder.observationMessage(
                    instanceId: maxInst, seq: seqNum, eventTimeMs: capMs, monotonicMs: monoMs,
                    target: target.json, stamp: stamp.json, payload: payload
                )
            }
        }
        let probeTextBytes = (try buildTextFor(makeTextRead(0), 1, 1, 1)().canonicalData().count) + 1
        // Account for `range.length` growing from 1 digit ("0") to 4 digits ("7xxx").
        let textCount = (ContractLimits.maxFrameBytes - probeTextBytes) / 6 - 1
        let textRead = makeTextRead(textCount)
        let smallTextBuilder = buildTextFor(textRead, 1, 1, 1)
        let bigTextBuilder = buildTextFor(textRead, maxSafe, maxSafe, maxSafe)
        let smallTextBytes = (try smallTextBuilder().canonicalData().count) + 1
        let bigTextBytes = (try bigTextBuilder().canonicalData().count) + 1
        XCTAssertLessThanOrEqual(smallTextBytes, ContractLimits.maxFrameBytes)
        XCTAssertGreaterThan(bigTextBytes, ContractLimits.maxFrameBytes)

        XCTAssertTrue(dedup.shouldEmitText(instanceId: maxInst, nextSeq: 1, target: target, stamp: stamp,
                                           nodeId: maxEsc128, fixture: false, read: textRead,
                                           captureStartMs: 1, captureEndMs: 1, monotonicMs: 1,
                                           gate: gate, buildExactMessage: smallTextBuilder))
        // Identical fingerprint except larger volatile timestamps/seq pushes frame > 65,536:
        // must NOT be deduplicated/skipped!
        XCTAssertTrue(dedup.shouldEmitText(instanceId: maxInst, nextSeq: maxSafe, target: target, stamp: stamp,
                                           nodeId: maxEsc128, fixture: false, read: textRead,
                                           captureStartMs: maxSafe, captureEndMs: maxSafe, monotonicMs: maxSafe,
                                           gate: gate, buildExactMessage: bigTextBuilder),
                      "Oversized >65,536-byte text.snapshot must never be hidden by conservative byte estimate")

        // Single-node surface.snapshot tight boundary: oversized diff must neither skip nor rebase to full.
        let sci = 1.2345678901234567e-10
        let sciGeo = SurfaceGeometry(windowSize: SurfaceWindowSize(width: sci, height: sci), observedAtMs: maxSafe)
        let nodeId96 = String(repeating: "\u{0000}", count: 96)
        let reasons12 = (0..<12).map { _ in maxEsc128 }
        let makeSurf: (Int, String, Int64, Int64?, Int64) -> SurfaceReadResult = { n, mode, rev, baseRev, obsMs in
            let node = SurfaceNodeRead(
                id: nodeId96, parentId: nil, role: "text",
                text: String(repeating: "\u{0000}", count: n),
                observedAtMs: obsMs,
                bounds: SurfaceBounds(x: sci, y: sci, width: sci, height: sci),
                boundsObservedAtMs: obsMs,
                axRole: "AX" + String(repeating: "A", count: 62),
                focused: true
            )
            return SurfaceReadResult(
                surfaceId: maxEsc128, revision: rev, scope: "window", mode: mode,
                nodes: [node], baseRevision: baseRev, added: [], updated: [], removed: [],
                truncated: true, missingReasons: reasons12, complete: false,
                geometry: SurfaceGeometry(windowSize: SurfaceWindowSize(width: sci, height: sci), observedAtMs: obsMs)
            )
        }
        let buildSurfFor: (SurfaceReadResult, Int64, Int64) -> () -> JSONValue = { surf, ts, seqNum in
            return {
                WireEnvelopeBuilder.observationMessage(
                    instanceId: maxInst, seq: seqNum, eventTimeMs: ts, monotonicMs: ts,
                    target: target.json, stamp: stamp.json,
                    payload: WireEnvelopeBuilder.surfaceSnapshotPayload(surface: surf, fixture: false, captureStartMs: ts, captureEndMs: ts, gate: gate, rebaseDiffToFull: false)
                )
            }
        }
        let probeSurfBytes = (try buildSurfFor(makeSurf(0, "full", 1, nil, 1), 1, 1)().canonicalData().count) + 1
        let surfTextCount = (ContractLimits.maxFrameBytes - probeSurfBytes) / 6
        let smallFullSurf = makeSurf(surfTextCount, "full", 1, nil, 1)
        let buildFullSurf = buildSurfFor(smallFullSurf, 1, 1)
        XCTAssertLessThanOrEqual((try buildFullSurf().canonicalData().count) + 1, ContractLimits.maxFrameBytes)
        XCTAssertEqual(dedup.decideSurface(instanceId: maxInst, nextSeq: 1, target: target, stamp: stamp,
                                           focusAbsent: false, fixture: false, surface: smallFullSurf,
                                           captureStartMs: 1, captureEndMs: 1, monotonicMs: 1, gate: gate,
                                           buildExactMessage: buildFullSurf),
                       .emit(rebaseDiffToFull: false))

        var oversizedTightDiff = makeSurf(surfTextCount, "diff", maxSafe, maxSafe - 1, maxSafe)
        oversizedTightDiff.geometry = sciGeo
        let buildTightDiff = buildSurfFor(oversizedTightDiff, maxSafe, maxSafe)
        let tightDiffBytes = (try buildTightDiff().canonicalData().count) + 1
        XCTAssertGreaterThan(tightDiffBytes, ContractLimits.maxFrameBytes)
        XCTAssertEqual(dedup.decideSurface(instanceId: maxInst, nextSeq: maxSafe, target: target, stamp: stamp,
                                           focusAbsent: false, fixture: false, surface: oversizedTightDiff,
                                           captureStartMs: maxSafe, captureEndMs: maxSafe, monotonicMs: maxSafe,
                                           gate: gate, buildExactMessage: buildTightDiff),
                       .emit(rebaseDiffToFull: false),
                       "Oversized tight diff (>65,536 bytes) must neither be skipped nor illegally rebased to full")

        // R2-P2-3: menuAction() synchronous stop() inside validateBeforeAccept() must not mutate desktop.
        final class MenuStopEnv: CollectorEnvironment {
            var onValidate: (() -> Void)?
            var secureInputBlocked = true
            func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) { (.unlocked, true) }
            func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
                onValidate?()
                return (.unlocked, true)
            }
            func endMonitoring() {}
            func inputMonitoringGranted() -> Bool { true }
            func launch(_ ticket: ReadTicket) {}
            func cancelRead() {}
        }
        final class FakeClock: CollectorClock {
            var monotonicMs: Int64 = 100
            var unixMs: Int64 = 1_000
        }
        let mClock = FakeClock()
        let mEnv = MenuStopEnv()
        mEnv.secureInputBlocked = false
        let mEngine = CollectorEngine(ownerId: "o", instanceId: "i", deviceId: "d", osSessionId: "s",
                                      desktopId: "dk", fixture: false, environment: mEnv, clock: mClock,
                                      validator: try ContractValidator())
        mEngine.receive(.object([
            "protocolVersion": .number(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "policy": .object([
                "enabled": .bool(true), "allowedApplicationIds": .array([.string("test.allowed")]),
                "menuActions": .bool(true), "maxTextCodeUnits": .number(128), "maxPending": .number(8),
                "debounceMs": .number(10), "maxWaitMs": .number(50), "readTimeoutMs": .number(200),
            ]),
        ]))
        mEngine.receive(.object([
            "protocolVersion": .number(1), "type": .string("control"), "requestId": .string("st"),
            "ownerId": .string("o"), "instanceId": .string("i"), "policyRevision": .number(1),
            "command": .string("start"), "leaseDurationMs": .number(10_000),
        ]))
        var emittedAfterStop = 0
        mEnv.onValidate = {
            mEnv.secureInputBlocked = true
            mEngine.stop("owner")
            emittedAfterStop = 0
        }
        mEngine.emit = { _ in emittedAfterStop += 1 }
        let record = MenuActionRecord(
            application: ApplicationIdentity(applicationId: "test.allowed", processId: 10, processStartTime: "b1"),
            path: ["File", "Save"],
            truncated: false,
            observedAtMs: 1_000,
            privateState: "normal",
            captureEpoch: mEngine.captureEpoch,
            foregroundGeneration: 0,
            focusGeneration: 0,
            policyRevision: 1,
            fieldSecurity: "strict"
        )
        mEngine.menuAction(record)
        XCTAssertEqual(mEngine.lifecycle, .stopped)
        XCTAssertEqual(mEngine.desktop, .unknown, "menuAction() must not mutate desktop back to .unlocked after synchronous stop()")
        XCTAssertEqual(emittedAfterStop, 0)
    }

    func testPolicyBoundaryClearsWorkerIdentitySoSameHandleRecoveryEmitsFocusContext() throws {
        let h = Harness(fixture: false)
        let policy = CapturePolicy(
            enabled: true,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window"
        )
        h.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        h.control("start", lease: 10_000)
        h.clock.advance(51); h.engine.tick()

        let chrome = ApplicationIdentity(applicationId: "com.google.Chrome", processId: 101, processStartTime: "birth-chrome")
        let stableId = WorkerSurfaceIdentity(sessionId: "s1", windowId: "win-1", nodeId: "node-1",
                                             surfaceId: "surf-1", windowGeneration: 1, focusGeneration: 1)

        // 1. Initial normal browser read establishes resolved target and workerIdentity.
        let t1 = try XCTUnwrap(h.env.launched.last)
        var r1 = ReadResult(
            token: t1.token,
            application: chrome,
            text: TextRead(text: "hello", source: "ax.range", totalLength: 5, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        r1.sessionIdentity = stableId
        r1.privateState = "user-authorized"
        h.engine.complete(r1)
        XCTAssertEqual(h.textFrames.count, 1)

        // 2. Transient browser private/inconclusive probe transitions target to unresolved.
        h.clock.advance(1_001); h.engine.tick()
        let t2 = try XCTUnwrap(h.env.launched.last)
        let r2 = ReadResult(
            token: t2.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        h.engine.complete(r2)
        let afterUnresolvedCount = h.frames.count
        let lastContextBeforeRecovery = h.frames.last { $0["payload"]?["kind"] == .string("context.changed") }
        XCTAssertEqual(lastContextBeforeRecovery?["target"]?["kind"], .string("unresolved"))

        // 3. Recovery read in the same window/field (even if reusing stableId) MUST emit
        // context.changed("focus") with resolved target BEFORE the recovered text.snapshot.
        h.clock.advance(1_001); h.engine.tick()
        let t3 = try XCTUnwrap(h.env.launched.last)
        var r3 = ReadResult(
            token: t3.token,
            application: chrome,
            text: TextRead(text: "hello again", source: "ax.range", totalLength: 11, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        r3.sessionIdentity = stableId
        r3.privateState = "user-authorized"
        h.engine.complete(r3)

        let recoveredFrames = Array(h.frames.dropFirst(afterUnresolvedCount))
        let focusIdx = recoveredFrames.firstIndex {
            $0["payload"]?["kind"] == .string("context.changed") &&
            $0["payload"]?["reason"] == .string("focus") &&
            $0["target"]?["kind"] == .string("resolved")
        }
        let textIdx = recoveredFrames.firstIndex { $0["payload"]?["kind"] == .string("text.snapshot") }
        XCTAssertNotNil(focusIdx, "Recovery after policy-boundary unresolved target must re-emit resolved focus context")
        XCTAssertNotNil(textIdx)
        if let focusIdx, let textIdx {
            XCTAssertLessThan(focusIdx, textIdx, "Resolved context.changed must precede recovered text.snapshot")
        }
    }

    func testApplicationExcludedReadAdvancesCaptureEpochForSubsequentDifferentApp() throws {
        let h = Harness(fixture: false)
        h.env.inputAvailable = true
        let policy = CapturePolicy(
            enabled: true,
            inputActivity: true,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window"
        )
        h.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        h.control("start", lease: 10_000)
        h.clock.advance(51); h.engine.tick()

        let appA = ApplicationIdentity(applicationId: "com.example.appA", processId: 10, processStartTime: "birth-a")
        let appB = ApplicationIdentity(applicationId: "com.example.appB", processId: 20, processStartTime: "birth-b")

        // 1. Capture in App A establishes captureEpoch = epochA.
        let t1 = try XCTUnwrap(h.env.launched.last)
        let r1 = ReadResult(
            token: t1.token,
            application: appA,
            text: TextRead(text: "in A", source: "ax.range", totalLength: 4, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        h.engine.complete(r1)
        let epochA = h.engine.captureEpoch
        let framesBeforeExcluded = h.frames.count

        // 2. Excluded app / System UI read (without NSWorkspace activation) MUST advance captureEpoch
        // without emitting any observation or gap.
        h.clock.advance(1_001); h.engine.tick()
        let t2 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t2.token,
            reason: "application-excluded",
            diagnostic: ReadDiagnostic(code: .applicationNotAllowed),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        XCTAssertEqual(h.frames.count, framesBeforeExcluded, "Excluded app read must emit zero observations")
        XCTAssertGreaterThan(h.engine.captureEpoch, epochA, "Excluded app read must advance captureEpoch to protect Supervisor applicationAnchor")

        // 3. Subsequent inputActivity and read from App B MUST carry a newer captureEpoch than App A.
        h.engine.inputActivity(InputActivitySample(application: appB, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        let activityFrames = h.frames.filter { $0["payload"]?["kind"] == .string("input.activity") }
        XCTAssertEqual(activityFrames.count, 1)
        XCTAssertGreaterThan(Int64(activityFrames[0]["stamp"]?["captureEpoch"]?.numberValue ?? 0), epochA)

        let t3 = try XCTUnwrap(h.env.launched.last)
        let r3 = ReadResult(
            token: t3.token,
            application: appB,
            text: TextRead(text: "in B", source: "ax.range", totalLength: 4, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        h.engine.complete(r3)
        let lastTextEpoch = Int64(h.textFrames.last?["stamp"]?["captureEpoch"]?.numberValue ?? 0)
        XCTAssertGreaterThan(lastTextEpoch, epochA)
    }

    func testPrivateBrowserWindowSuppressesInputActivityUntilNormalReadOrAppSwitch() throws {
        let h = Harness(fixture: false)
        h.env.inputAvailable = true
        let policy = CapturePolicy(
            enabled: true,
            inputActivity: true,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window"
        )
        h.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        h.control("start", lease: 10_000)
        h.clock.advance(51); h.engine.tick()

        let chrome = ApplicationIdentity(applicationId: "com.google.Chrome", processId: 101, processStartTime: "birth-chrome")
        let editor = ApplicationIdentity(applicationId: "com.example.editor", processId: 202, processStartTime: "birth-editor")

        // 1. Establish normal browser context.
        let t1 = try XCTUnwrap(h.env.launched.last)
        var r1 = ReadResult(
            token: t1.token,
            application: chrome,
            text: TextRead(text: "normal tab", source: "ax.range", totalLength: 10, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        r1.privateState = "user-authorized"
        h.engine.complete(r1)

        // 2. Private browser window suppresses input.activity for the browser.
        h.clock.advance(1_001); h.engine.tick()
        let t2 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t2.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))

        let activityCount = { h.frames.filter { $0["payload"]?["kind"] == .string("input.activity") }.count }
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 0, "Private browser window must suppress browser input.activity")

        // 3. Returning to a verified normal browser window re-enables input.activity.
        let t3 = try XCTUnwrap(h.env.launched.last)
        var r3 = ReadResult(
            token: t3.token,
            application: chrome,
            text: TextRead(text: "back to normal", source: "ax.range", totalLength: 14, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        r3.privateState = "user-authorized"
        h.engine.complete(r3)
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 1, "Verified normal browser read must resume input.activity")

        // 4. Re-entering private window then switching to another app clears suppression via app boundary.
        let t4 = try XCTUnwrap(h.env.launched.last)
        let epochBeforePrivate = h.engine.captureEpoch
        h.engine.complete(ReadResult(
            token: t4.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        XCTAssertGreaterThan(h.engine.captureEpoch, epochBeforePrivate, "Private browser exclusion must seal prior app epoch")
        // Switching to another app via NSWorkspace activation clears suppression cleanly.
        h.engine.applicationEvent(SourceHint(application: editor, eventTimeMs: h.clock.unixMs))
        h.clock.advance(10)
        h.engine.inputActivity(InputActivitySample(application: editor, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 2, "Switching from private browser window to another allowed app must restore input.activity")
    }

    func testPrivateBrowserSuppressionClearsOnNonTextStrictUnknownNoFocusAndUnattributedRecovery() throws {
        let h = Harness(fixture: false)
        h.env.inputAvailable = true
        let policy = CapturePolicy(
            enabled: true,
            inputActivity: true,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "focused",
            fieldSecurity: "strict"
        )
        h.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        h.control("start", lease: 10_000)
        h.clock.advance(51); h.engine.tick()

        let chrome = ApplicationIdentity(applicationId: "com.google.Chrome", processId: 101, processStartTime: "birth-chrome")
        let finder = ApplicationIdentity(applicationId: "com.apple.finder", processId: 303, processStartTime: "birth-finder")
        let activityCount = { h.frames.filter { $0["payload"]?["kind"] == .string("input.activity") }.count }

        // 1. Start directly in a private browser window (`observedApplication == nil`), then switch
        // to a non-browser app with no focused text field (`isTypedNegativeFocus` + `nonPrivateWindowVerified`).
        let t1 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t1.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        // Before a non-private read verifies the new foreground window, unattributed suppression stays fail-closed.
        h.engine.inputActivity(InputActivitySample(application: finder, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 0)

        // Next periodic read on Finder (no focused text field) carries nonPrivateWindowVerified = true.
        let t2 = try XCTUnwrap(h.env.launched.last)
        var finderNoFocus = ReadResult(
            token: t2.token,
            reason: "focus-unavailable",
            diagnostic: ReadDiagnostic(code: .focusedFieldUnavailable),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        finderNoFocus.diagnosticApplication = finder
        finderNoFocus.nonPrivateWindowVerified = true
        h.engine.complete(finderNoFocus)
        h.engine.inputActivity(InputActivitySample(application: finder, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 1, "Non-browser no-focus read must clear unattributed private-window suppression")

        // 2. Enter Chrome private window, then return to normal Chrome browsing non-text AXWebArea
        // (`focusedRoleNotText` with application + privateState + nonPrivateWindowVerified, no text/surface).
        h.engine.applicationEvent(SourceHint(application: chrome, eventTimeMs: h.clock.unixMs))
        h.clock.advance(51); h.engine.tick()
        let t3 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t3.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 1)

        let t4 = try XCTUnwrap(h.env.launched.last)
        var nonTextNormalBrowser = ReadResult(
            token: t4.token,
            application: chrome,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .focusedRoleNotText),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        nonTextNormalBrowser.privateState = "user-authorized"
        nonTextNormalBrowser.nonPrivateWindowVerified = true
        h.engine.complete(nonTextNormalBrowser)
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 2, "Returning to normal browser AXWebArea in focused scope must clear suppression")

        // 3. Re-enter Chrome private window, then return to normal Chrome strict unmarked input
        // (`stale` / `.fieldSecurityUnknown` with `nonPrivateWindowVerified = true`).
        let t5 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t5.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        h.clock.advance(1_001); h.engine.tick()
        let t6 = try XCTUnwrap(h.env.launched.last)
        var strictUnknownNormal = ReadResult(
            token: t6.token,
            reason: "stale",
            diagnostic: ReadDiagnostic(code: .fieldSecurityUnknown),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        strictUnknownNormal.diagnosticApplication = chrome
        strictUnknownNormal.nonPrivateWindowVerified = true
        h.engine.complete(strictUnknownNormal)
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 3, "Returning to normal browser strict unmarked input must clear suppression")

        // 4. Missed NSWorkspace activation from a non-browser app into Chrome Incognito must NOT
        // allow clicks inside Chrome Incognito to clear suppression via stale observedApplication;
        // and unfocused-window non-security surface failure (`nonPrivateWindowVerified = true`) must clear suppression.
        h.engine.applicationEvent(SourceHint(application: finder, eventTimeMs: h.clock.unixMs))
        h.clock.advance(51); h.engine.tick()
        let t7 = try XCTUnwrap(h.env.launched.last)
        h.engine.complete(ReadResult(
            token: t7.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 3, "Clicks inside Incognito after missed activation must stay suppressed")

        let t8 = try XCTUnwrap(h.env.launched.last)
        var emptyNormalSurface = ReadResult(
            token: t8.token,
            reason: "read-error",
            diagnostic: ReadDiagnostic(code: .surfaceProviderUnavailable),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        emptyNormalSurface.diagnosticApplication = chrome
        emptyNormalSurface.nonPrivateWindowVerified = true
        h.engine.complete(emptyNormalSurface)
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_001); h.engine.tick()
        XCTAssertEqual(activityCount(), 4, "Verified normal window with non-security surface failure must clear suppression")

        // 5. Private browser exclusion with inputText enabled must retire the session worker via ACK handshake.
        let inputHarness = Harness(fixture: false)
        inputHarness.env.inputAvailable = true
        let inputPolicy = CapturePolicy(
            enabled: true,
            inputActivity: true,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window",
            inputText: true
        )
        inputHarness.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(inputPolicy)),
        ]))
        inputHarness.control("start", lease: 10_000)
        inputHarness.clock.advance(51); inputHarness.engine.tick()
        let retiresBefore = inputHarness.env.retireCalls
        let ti = try XCTUnwrap(inputHarness.env.launched.last)
        inputHarness.engine.complete(ReadResult(
            token: ti.token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: inputHarness.clock.unixMs,
            captureEndMs: inputHarness.clock.unixMs
        ))
        XCTAssertEqual(inputHarness.env.retireCalls, retiresBefore + 1, "Private browser boundary must retire input-bearing session worker cleanly")
    }

    func testRepeatedBrowserExcludedCoalescesWithinEpochPreservesSuppressionAndResetsOnBoundaries() throws {
        let h = Harness(fixture: false)
        h.env.inputAvailable = true
        let policy = CapturePolicy(
            enabled: true,
            inputActivity: true,
            sampleIntervalMs: 1_000,
            allowedApplicationIds: [],
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window",
            inputText: true,
            menuActions: true
        )
        h.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        h.control("start", lease: 30_000)
        h.clock.advance(51); h.engine.tick()

        let chrome = ApplicationIdentity(applicationId: "com.google.Chrome", processId: 101, processStartTime: "birth-chrome")
        let firefox = ApplicationIdentity(applicationId: "org.mozilla.firefox", processId: 202, processStartTime: "birth-firefox")
        let browserExcludedGaps = {
            h.frames.filter {
                $0["payload"]?["kind"] == .string("gap")
                    && $0["payload"]?["diagnostic"]?["code"] == .string("browser-excluded")
            }
        }
        let contextCount = { h.frames.filter { $0["payload"]?["kind"] == .string("context.changed") }.count }
        let activityCount = { h.frames.filter { $0["payload"]?["kind"] == .string("input.activity") }.count }

        func makeBrowserExcluded(_ ticket: ReadTicket) -> ReadResult {
            ReadResult(
                token: ticket.token,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            )
        }

        // 1. First private browser detection seals epoch, retires worker, and emits 1 context.changed + 1 gap.
        let epochBefore = h.engine.captureEpoch
        let retiresBefore = h.env.retireCalls
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertGreaterThan(h.engine.captureEpoch, epochBefore)
        XCTAssertEqual(h.env.retireCalls, retiresBefore + 1)
        XCTAssertEqual(browserExcludedGaps().count, 1)
        XCTAssertEqual(contextCount(), 1)
        XCTAssertNil(browserExcludedGaps().last?["payload"]?["providerApplicationId"])

        // 2. Subsequent consecutive browser-excluded polls coalesce with zero epoch bump,
        // zero worker retirement churn, zero duplicate frames, and sustained input.activity suppression.
        let latchedEpoch = h.engine.captureEpoch
        let latchedStamp = h.engine.stamp
        let latchedRetires = h.env.retireCalls
        let latchedCancels = h.env.cancelCalls
        let latchedFrames = h.frames
        let launchedBeforeLoop = h.env.launched.count

        for _ in 0..<3 {
            h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
            h.clock.advance(1_000); h.engine.tick()
            h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 1_000, "Latched browser-excluded must stay on base reconciliationSpacing")
        }
        XCTAssertEqual(h.env.launched.count, launchedBeforeLoop + 3)
        XCTAssertEqual(h.engine.captureEpoch, latchedEpoch, "Repeated browser-excluded must not bump captureEpoch")
        XCTAssertEqual(h.engine.stamp, latchedStamp)
        XCTAssertEqual(h.env.retireCalls, latchedRetires, "Repeated browser-excluded must not churn worker retirements")
        XCTAssertEqual(h.env.cancelCalls, latchedCancels)
        XCTAssertEqual(h.frames, latchedFrames, "Repeated browser-excluded must not emit duplicate context.changed or gap frames")
        XCTAssertEqual(activityCount(), 0, "input.activity must stay suppressed while latched")

        // Even after workerSubmitDirty (fast-only), active menuTracking, and enablement payload,
        // latched browser-excluded clears menu tracking & diagnostics and stays on 1s reconciliationSpacing.
        h.engine.workerMenuTracking(true)
        h.engine.workerSubmitDirty()
        h.engine.tick()
        // While menuTracking is active, tick() defers dispatch; simulate an already-in-flight read instead.
        h.engine.workerMenuTracking(false)
        h.clock.advance(10); h.engine.tick()
        h.engine.workerMenuTracking(true)
        var fastExcluded = makeBrowserExcluded(try XCTUnwrap(h.env.launched.last))
        fastExcluded.enablement = AXEnablementResult(status: .enabled, attribute: .manual)
        h.engine.complete(fastExcluded)
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs + 1_000, "Latched browser-excluded must clear menuTrackingUntilMs and stay on 1s schedule")
        XCTAssertEqual(h.frames, latchedFrames)
        h.control("heartbeat", lease: 30_000)
        XCTAssertNil(h.frames.last?["captureDiagnostics"])

        // 3. reportBackpressure() breaks the latch so the next browser-excluded reports cleanly.
        h.engine.reportBackpressure()
        h.clock.advance(1_000); h.engine.tick()
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertEqual(browserExcludedGaps().count, 2)

        // 4. Intervening application-unavailable breaks the latch so returning to browser-excluded reports cleanly.
        h.clock.advance(1_000); h.engine.tick()
        h.engine.complete(ReadResult(
            token: try XCTUnwrap(h.env.launched.last).token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .applicationUnavailable),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        h.clock.advance(1_000); h.engine.tick()
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertEqual(browserExcludedGaps().count, 3)

        // 5. session-app-changed while latched keeps privateWindowActivitySuppressed fail-closed
        // across the full 1s bucket boundary (not a short 51ms sub-bucket wait) until the new app
        // is verified, AND clears the latch so another private browser reports freshly.
        h.clock.advance(1_000); h.engine.tick()
        h.env.workerReady = false // Simulate session worker retiring during app-switch handshake.
        h.engine.complete(ReadResult(
            token: try XCTUnwrap(h.env.launched.last).token,
            reason: "session-app-changed",
            diagnostic: ReadDiagnostic(code: .focusChanged),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        ))
        h.engine.inputActivity(InputActivitySample(application: firefox, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_000); h.engine.tick()
        XCTAssertEqual(activityCount(), 0, "session-app-changed from private window must stay fail-closed past bucket intervalEndMs until verified")
        h.env.workerReady = true
        h.engine.tick()
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertEqual(browserExcludedGaps().count, 4)

        // 6. Synchronous re-entrancy pausing inside context.changed emit must suppress the trailing browser-excluded gap.
        let pauseOnEmitHarness = Harness(fixture: false)
        pauseOnEmitHarness.env.inputAvailable = true
        pauseOnEmitHarness.engine.receive(.object([
            "protocolVersion": j(1), "type": .string("configure"), "requestId": .string("cfg"),
            "ownerId": .string("owner"), "instanceId": .string("instance"), "policyRevision": j(1),
            "policy": try JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        pauseOnEmitHarness.control("start", lease: 30_000)
        pauseOnEmitHarness.clock.advance(51); pauseOnEmitHarness.engine.tick()
        let baseEmit = pauseOnEmitHarness.engine.emit
        var pausedDuringEmit = false
        pauseOnEmitHarness.engine.emit = { frame in
            baseEmit(frame)
            if !pausedDuringEmit, frame["payload"]?["kind"] == .string("context.changed") {
                pausedDuringEmit = true
                pauseOnEmitHarness.control("pause", lease: 30_000)
            }
        }
        pauseOnEmitHarness.engine.complete(ReadResult(
            token: try XCTUnwrap(pauseOnEmitHarness.env.launched.last).token,
            reason: "policy-boundary",
            diagnostic: ReadDiagnostic(code: .browserExcluded),
            captureStartMs: pauseOnEmitHarness.clock.unixMs,
            captureEndMs: pauseOnEmitHarness.clock.unixMs
        ))
        XCTAssertTrue(pausedDuringEmit)
        XCTAssertEqual(pauseOnEmitHarness.engine.state, "paused")
        let orphanedGaps = pauseOnEmitHarness.frames.filter { $0["payload"]?["kind"] == .string("gap") }
        XCTAssertTrue(orphanedGaps.isEmpty, "Pause during context.changed emit must not emit an orphaned trailing browser-excluded gap")

        // 7. Returning to a verified normal browser clears both suppression and latch; re-entering private reports again.
        h.clock.advance(1_000); h.engine.tick()
        var normalChrome = ReadResult(
            token: try XCTUnwrap(h.env.launched.last).token,
            application: chrome,
            text: TextRead(text: "normal", source: "ax.range", totalLength: 6, complete: true, missingReasons: []),
            captureStartMs: h.clock.unixMs,
            captureEndMs: h.clock.unixMs
        )
        normalChrome.privateState = "user-authorized"
        normalChrome.nonPrivateWindowVerified = true
        h.engine.complete(normalChrome)
        h.engine.inputActivity(InputActivitySample(application: chrome, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
        h.clock.advance(1_000); h.engine.tick()
        XCTAssertEqual(activityCount(), 1)
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertEqual(browserExcludedGaps().count, 5)

        // 8. Fresh desktop lock during a latched browser-excluded poll is never masked by coalescing.
        h.clock.advance(1_000); h.engine.tick()
        h.env.desktop = .locked
        h.engine.complete(makeBrowserExcluded(try XCTUnwrap(h.env.launched.last)))
        XCTAssertEqual(h.engine.state, "paused")
    }
}
