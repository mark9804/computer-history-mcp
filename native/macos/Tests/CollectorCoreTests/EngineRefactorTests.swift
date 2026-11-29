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
}
