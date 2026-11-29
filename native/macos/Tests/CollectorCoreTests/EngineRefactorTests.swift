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
}
