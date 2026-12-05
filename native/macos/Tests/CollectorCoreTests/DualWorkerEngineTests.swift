import XCTest
import HistoryContract
@testable import CollectorCore

private final class DualWorkerFakeEnvironment: CollectorEnvironment {
    var desktop: DesktopStatus = .unlocked
    var accessibility = true
    var desktopReason = "desktop-unavailable"
    var secureInputBlocked = false
    var workerReady = true
    var surfaceReady = true
    var inputPermission = true
    var inputAvailable = true
    var inputValid = true
    var inputActivityReason = "input-monitoring-unavailable"

    var surfaceLaunchOutcome: SurfaceLaunchOutcome = .launched
    var launched: [ReadTicket] = []
    var launchedSurfaces: [SurfaceReadTicket] = []
    var cancelCalls = 0
    var retireCalls = 0
    var surfaceCancelCalls = 0
    var surfaceResetCalls = 0
    var surfaceResetArgs: [(application: ApplicationIdentity, policyRevision: Int64, captureEpoch: Int64)] = []
    var drainBeforeSurfaceCalls = 0
    var onDrainBeforeSurface: (() -> Void)?
    var onValidateBeforeAccept: (() -> Void)?

    var supportsDualSurfaceWorker: Bool { true }
    func readyForRead() -> Bool { workerReady }
    func readyForSurfaceRead() -> Bool { surfaceReady }
    func inputMonitoringGranted() -> Bool { inputPermission }
    func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) { (desktop, accessibility) }
    func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
        onValidateBeforeAccept?()
        return (desktop, accessibility)
    }
    func endMonitoring() {}
    func beginInputActivity(policy: CapturePolicy) -> Bool { inputAvailable }
    func endInputActivity() {}
    func clearInputActivity() {}
    func validateInputActivity(application: ApplicationIdentity) -> Bool { inputValid && inputAvailable && desktop == .unlocked }
    func launch(_ ticket: ReadTicket) { launched.append(ticket) }
    func cancelRead() { cancelCalls += 1 }
    func retireRead() { retireCalls += 1; cancelCalls += 1 }
    @discardableResult
    func launchSurface(_ ticket: SurfaceReadTicket) -> SurfaceLaunchOutcome {
        launchedSurfaces.append(ticket)
        return surfaceLaunchOutcome
    }
    func cancelSurfaceRead() { surfaceCancelCalls += 1 }
    func resetSurfaceWorker(for application: ApplicationIdentity, policy: CapturePolicy, policyRevision: Int64, captureEpoch: Int64) {
        surfaceResetCalls += 1
        surfaceResetArgs.append((application, policyRevision, captureEpoch))
    }
    func drainInputWorkerBeforeSurfaceAccept() {
        drainBeforeSurfaceCalls += 1
        onDrainBeforeSurface?()
    }
}

private final class DualWorkerHarness {
    let clock = FakeClock()
    let env = DualWorkerFakeEnvironment()
    let engine: CollectorEngine
    var frames: [JSONValue] = []

    init() {
        engine = CollectorEngine(
            ownerId: "owner",
            instanceId: "instance",
            deviceId: "device",
            osSessionId: "session",
            desktopId: "desktop",
            fixture: false,
            environment: env,
            clock: clock
        )
        engine.emit = { [weak self] in self?.frames.append($0) }
    }

    func start(
        scope: String = "window",
        inputText: Bool = true,
        inputActivity: Bool = false,
        selectionCapture: Bool = false,
        menuActions: Bool = false,
        sampleIntervalMs: Int = 1_000,
        applicationScope: String? = nil,
        allowedApplicationIds: [String] = ["test.allowed", "test.second"],
        allowBrowserContent: Bool? = nil
    ) {
        let policy = CapturePolicy(
            enabled: true,
            inputActivity: inputActivity,
            sampleIntervalMs: sampleIntervalMs,
            allowedApplicationIds: allowedApplicationIds,
            maxTextCodeUnits: 128,
            maxPending: 8,
            debounceMs: 10,
            maxWaitMs: 50,
            readTimeoutMs: 500,
            applicationScope: applicationScope,
            allowBrowserContent: allowBrowserContent,
            captureScope: scope,
            maxTreeNodes: 64,
            inputText: inputText,
            selectionCapture: selectionCapture,
            menuActions: menuActions
        )
        engine.receive(.object([
            "protocolVersion": j(1),
            "type": .string("configure"),
            "requestId": .string("cfg"),
            "ownerId": .string("owner"),
            "instanceId": .string("instance"),
            "policyRevision": j(1),
            "policy": try! JSONValue.parse(JSONEncoder().encode(policy)),
        ]))
        engine.receive(.object([
            "protocolVersion": j(1),
            "type": .string("control"),
            "requestId": .string("start"),
            "ownerId": .string("owner"),
            "instanceId": .string("instance"),
            "policyRevision": j(1),
            "command": .string("start"),
            "leaseDurationMs": j(30_000),
        ]))
        clock.advance(50)
        engine.tick()
    }

    func control(_ command: String, lease: Int = 30_000) {
        engine.receive(.object([
            "protocolVersion": j(1),
            "type": .string("control"),
            "requestId": .string(command),
            "ownerId": .string("owner"),
            "instanceId": .string("instance"),
            "policyRevision": j(1),
            "command": .string(command),
            "leaseDurationMs": j(lease),
        ]))
    }

    func identity(_ serial: Int64 = 1, session: String = "sess-1") -> WorkerSurfaceIdentity {
        WorkerSurfaceIdentity(
            sessionId: session,
            windowId: "win-\(serial)",
            nodeId: "node-\(serial)",
            surfaceId: "surf-\(serial)",
            windowGeneration: serial,
            focusGeneration: serial
        )
    }

    func app(_ id: String = "test.allowed", pid: Int32 = 42, birth: String = "birth-1") -> ApplicationIdentity {
        ApplicationIdentity(applicationId: id, processId: pid, processStartTime: birth)
    }

    func focusedFastResult(
        ticket: ReadTicket,
        app: ApplicationIdentity? = nil,
        identity: WorkerSurfaceIdentity,
        text: String = "hello",
        privateState: String = "normal",
        selection: SelectionReadResult? = nil,
        inputRecords: [InputTextEmission]? = nil,
        captureStartMs: Int64? = nil,
        captureEndMs: Int64? = nil,
        includeAnchor: Bool = true
    ) -> ReadResult {
        let resolvedApp = app ?? self.app()
        let start = captureStartMs ?? clock.unixMs
        let end = captureEndMs ?? clock.unixMs
        var result = ReadResult(
            token: ticket.token,
            application: resolvedApp,
            text: TextRead(text: text, source: "ax.range", totalLength: text.utf16.count, complete: true, missingReasons: []),
            captureStartMs: start,
            captureEndMs: end
        )
        result.selection = selection
        result.inputRecords = inputRecords
        result.sessionIdentity = identity
        result.privateState = privateState
        result.nonPrivateWindowVerified = true
        if includeAnchor {
            result.surfaceAnchor = SurfaceReadAnchor(
                application: resolvedApp,
                sessionIdentity: identity,
                privateState: privateState,
                focusAbsent: false,
                focusRole: "AXTextArea",
                windowBounds: QuantizedBounds(x: 100, y: 100, width: 800, height: 600),
                focusedBounds: QuantizedBounds(x: 120, y: 500, width: 600, height: 60)
            )
        }
        return result
    }

    func unfocusedFastResult(
        ticket: ReadTicket,
        app: ApplicationIdentity? = nil,
        identity: WorkerSurfaceIdentity
    ) -> ReadResult {
        let resolvedApp = app ?? self.app()
        var result = ReadResult(
            token: ticket.token,
            application: resolvedApp,
            diagnostic: ReadDiagnostic(code: .focusedFieldUnavailable),
            captureStartMs: clock.unixMs,
            captureEndMs: clock.unixMs
        )
        result.focusAbsent = true
        result.sessionIdentity = identity
        result.privateState = "normal"
        result.nonPrivateWindowVerified = true
        result.surfaceAnchor = SurfaceReadAnchor(
            application: resolvedApp,
            sessionIdentity: identity,
            privateState: "normal",
            focusAbsent: true,
            windowBounds: QuantizedBounds(x: 0, y: 0, width: 1200, height: 800)
        )
        return result
    }

    func inputRecord(
        app: ApplicationIdentity? = nil,
        identity: WorkerSurfaceIdentity,
        text: String,
        timeMs: Int64
    ) -> InputTextEmission {
        let resolvedApp = app ?? self.app()
        let stamp = engine.stamp
        let ctx = InputTextContext(
            target: InputTextTarget(
                application: resolvedApp,
                deviceId: "device",
                osSessionId: "session",
                desktopId: "desktop",
                windowId: identity.windowId,
                windowGeneration: identity.windowGeneration
            ),
            surfaceId: identity.surfaceId,
            captureEpoch: Int64(stamp["captureEpoch"]?.numberValue ?? 1),
            foregroundGeneration: Int64(stamp["foregroundGeneration"]?.numberValue ?? 1),
            focusGeneration: Int64(stamp["focusGeneration"]?.numberValue ?? 1),
            policyRevision: Int64(stamp["policyRevision"]?.numberValue ?? 1),
            privateState: .normal
        )
        let sample = InputTextSample(context: ctx, eventKind: .text, text: text, modifiers: [], callbackTimeMs: timeMs)
        var acc = InputTextAccumulator()
        _ = acc.add(sample, source: .cgUnicode)
        return acc.takeAtBarrier(nowMs: timeMs, approvedContext: ctx)!
    }

    func surfaceResponse(
        ticket: SurfaceReadTicket,
        text: String = "tree-body",
        focused: Bool? = true,
        captureStartMs: Int64? = nil,
        captureEndMs: Int64? = nil
    ) -> SurfaceReadResponse {
        let start = captureStartMs ?? clock.unixMs
        let end = captureEndMs ?? clock.unixMs
        let node = SurfaceNodeRead(
            id: ticket.anchor.sessionIdentity.nodeId,
            role: "text",
            text: text,
            observedAtMs: end,
            focused: ticket.anchor.focusAbsent ? nil : focused
        )
        let snapshot = SurfaceBaseline().snapshot(
            surfaceId: ticket.anchor.sessionIdentity.surfaceId,
            scope: ticket.policy.captureScope ?? "window",
            nodes: [node],
            complete: true,
            matchingKnown: true,
            truncated: false,
            missingReasons: []
        )
        return SurfaceReadResponse(
            token: ticket.token,
            application: ticket.anchor.application,
            sessionIdentity: ticket.anchor.sessionIdentity,
            surface: snapshot,
            captureStartMs: start,
            captureEndMs: end
        )
    }

    var surfaceFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("surface.snapshot") } }
    var textFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("text.snapshot") } }
    var selectionFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("selection.snapshot") } }
    var inputTextFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("input.text") } }
    var contextFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("context.changed") } }
    var gapFrames: [JSONValue] { frames.filter { $0["payload"]?["kind"] == .string("gap") } }
}

final class DualWorkerEngineTests: XCTestCase {
    func testAnchorQuantizedBoundsOverflowSafetyHMACAndResponseValidation() throws {
        let rectA = try XCTUnwrap(SurfaceAbsoluteRect(x: 101.4, y: 202.1, width: 799.2, height: 601.9))
        let rectB = try XCTUnwrap(SurfaceAbsoluteRect(x: 103.8, y: 200.0, width: 802.0, height: 598.1))
        let a = QuantizedBounds(rectA)
        let b = QuantizedBounds(rectB)
        XCTAssertEqual(a, QuantizedBounds(x: 100, y: 204, width: 800, height: 600))
        XCTAssertTrue(a.matches(b, tolerance: 8))
        XCTAssertFalse(a.matches(QuantizedBounds(x: 120, y: 204, width: 800, height: 600), tolerance: 8))
        XCTAssertNil(SurfaceAbsoluteRect(x: .nan, y: .infinity, width: -10, height: .nan))

        // Full 64-bit signed extremes (Int.min vs 0, Int.min vs Int.max) must never trap or overflow.
        let intMinBounds = QuantizedBounds(x: Int.min, y: Int.min, width: Int.min, height: Int.min)
        let zeroBounds = QuantizedBounds(x: 0, y: 0, width: 0, height: 0)
        let intMaxBounds = QuantizedBounds(x: Int.max, y: Int.max, width: Int.max, height: Int.max)
        XCTAssertFalse(intMinBounds.matches(zeroBounds, tolerance: 8))
        XCTAssertFalse(zeroBounds.matches(intMinBounds, tolerance: 8))
        XCTAssertFalse(intMinBounds.matches(intMaxBounds, tolerance: 8))
        XCTAssertFalse(intMaxBounds.matches(intMinBounds, tolerance: 8))
        XCTAssertTrue(intMinBounds.matches(intMinBounds, tolerance: 8))
        XCTAssertTrue(intMaxBounds.matches(intMaxBounds, tolerance: 8))
        XCTAssertTrue(intMinBounds.matches(QuantizedBounds(x: Int.min + 8, y: Int.min, width: Int.min, height: Int.min), tolerance: 8))
        // Negative tolerance clamps to 0 (exact match only).
        XCTAssertTrue(zeroBounds.matches(zeroBounds, tolerance: -5))
        XCTAssertFalse(zeroBounds.matches(QuantizedBounds(x: 1, y: 0, width: 0, height: 0), tolerance: -5))

        let key1 = AnchorTitleHMAC.generateRandomHexKey()
        let key2 = AnchorTitleHMAC.generateRandomHexKey()
        XCTAssertEqual(key1.count, AnchorTitleHMAC.expectedHexKeyLength)
        XCTAssertTrue(AnchorTitleHMAC.isValidHexKey(key1))
        XCTAssertNotEqual(key1, key2)

        let digest1 = AnchorTitleHMAC.digest(title: "Inbox - Mail", hexKey: key1)
        let digest1Repeat = AnchorTitleHMAC.digest(title: "Inbox - Mail", hexKey: key1)
        let digest2 = AnchorTitleHMAC.digest(title: "Inbox - Mail", hexKey: key2)
        XCTAssertNotNil(digest1)
        XCTAssertEqual(digest1, digest1Repeat)
        XCTAssertNotEqual(digest1, digest2)
        XCTAssertNil(AnchorTitleHMAC.digest(title: "Inbox", hexKey: "too-short"))
        XCTAssertNil(AnchorTitleHMAC.digest(title: "Inbox", hexKey: String(repeating: "z", count: 64)))

        // SurfaceReadResponse.validSurface enforces app identity, security/failure flags, text cap, and timestamps.
        let policy = CapturePolicy(enabled: true, maxTextCodeUnits: 8, captureScope: "window", maxTreeNodes: 4)
        let appA = ApplicationIdentity(applicationId: "test.allowed", processId: 10, processStartTime: "b1")
        let appB = ApplicationIdentity(applicationId: "test.second", processId: 11, processStartTime: "b2")
        let id = WorkerSurfaceIdentity(sessionId: "s", windowId: "w", nodeId: "n", surfaceId: "sf", windowGeneration: 1, focusGeneration: 1)
        let validNode = SurfaceNodeRead(id: "n", role: "text", text: "12345678", observedAtMs: 1_000, focused: true)
        let validSnapshot = SurfaceBaseline().snapshot(surfaceId: "sf", scope: "window", nodes: [validNode], complete: true, matchingKnown: true, truncated: false, missingReasons: [])
        let goodResponse = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertTrue(goodResponse.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        XCTAssertFalse(goodResponse.validSurface(policy: policy, expectedApplication: appB, expectedIdentity: id))

        // Surface accompanied by any failure, diagnostic, or security/drift flag must fail closed.
        let poisonedFailure = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, surfaceFailure: .securityExcluded, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedFailure.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        let poisonedReason = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, reason: "policy-boundary", captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedReason.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        let poisonedDiagnostic = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, diagnostic: ReadDiagnostic(code: .surfaceSecurityExcluded), captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedDiagnostic.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        let poisonedDrifted = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, anchorDrifted: true, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedDrifted.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        let poisonedPrivate = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, privateWindowBlocked: true, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedPrivate.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
        let poisonedSecure = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, secureInputDetected: true, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(poisonedSecure.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))

        let overBudgetNode = SurfaceNodeRead(id: "n", role: "text", text: "123456789", observedAtMs: 1_000, focused: true)
        let overBudgetSnapshot = SurfaceBaseline().snapshot(surfaceId: "sf", scope: "window", nodes: [overBudgetNode], complete: true, matchingKnown: true, truncated: false, missingReasons: [])
        let overBudgetResp = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: overBudgetSnapshot, captureStartMs: 990, captureEndMs: 1_010)
        XCTAssertFalse(overBudgetResp.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))

        let outOfRangeResp = SurfaceReadResponse(token: "t", application: appA, sessionIdentity: id, surface: validSnapshot, captureStartMs: 1_001, captureEndMs: 1_010)
        XCTAssertFalse(outOfRangeResp.validSurface(policy: policy, expectedApplication: appA, expectedIdentity: id))
    }

    func testDualWorkerFocusedHappyPathAndBrowserPrivateStateEnforcement() throws {
        // Subcase 1: Focused happy path & Wire v1 contract validation.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fastTicket = try XCTUnwrap(h.env.launched.last)
            XCTAssertEqual(fastTicket.skipSurface, true)

            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: fastTicket, identity: id1, text: "draft"))
            XCTAssertEqual(h.textFrames.count, 1)
            XCTAssertEqual(h.surfaceFrames.count, 0)
            let surfaceTicket = try XCTUnwrap(h.env.launchedSurfaces.last)
            XCTAssertEqual(surfaceTicket.anchor.sessionIdentity, id1)
            XCTAssertEqual(surfaceTicket.anchor.stamp?.json, h.engine.stamp)

            h.clock.advance(40)
            h.engine.completeSurface(h.surfaceResponse(ticket: surfaceTicket, text: "window-content"))
            XCTAssertEqual(h.env.drainBeforeSurfaceCalls, 1)
            XCTAssertEqual(h.surfaceFrames.count, 1)
            XCTAssertEqual(h.surfaceFrames.last?["stamp"], h.textFrames.last?["stamp"])
            XCTAssertEqual(h.surfaceFrames.last?["target"], h.textFrames.last?["target"])

            let validator = try ContractValidator()
            for frame in h.frames {
                _ = try validator.encodeFrame(frame)
            }
        }

        // Subcase 2: Known browser enforces privateState == "user-authorized" under denylist + allowBrowserContent.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, applicationScope: "denylist", allowedApplicationIds: [], allowBrowserContent: true)
            let chrome = h.app("com.google.Chrome", pid: 77, birth: "chrome-birth")
            let id1 = h.identity(1)

            // "normal" is rejected for a known browser even when browser content is allowed.
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, app: chrome, identity: id1, text: "nope", privateState: "normal"))
            XCTAssertTrue(h.textFrames.isEmpty)
            XCTAssertTrue(h.env.launchedSurfaces.isEmpty)

            // "user-authorized" passes under denylist + allowBrowserContent.
            h.clock.advance(1_000)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast2, app: chrome, identity: h.identity(2), text: "ok", privateState: "user-authorized"))
            XCTAssertEqual(h.textFrames.count, 1)
            let surf = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf, text: "chrome-tree"))
            XCTAssertEqual(h.surfaceFrames.count, 1)
        }
    }

    func testP02DualPipePriorityDrainSameStampSecurityPreservationAndPostValidateReCheck() throws {
        // Subcase 1: Unread Secure Input in Pipe A wins before Pipe B surface admission.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fastTicket = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fastTicket, identity: h.identity(1)))
            let surfaceTicket = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.env.onDrainBeforeSurface = { h.engine.secureInputDetected() }
            h.engine.completeSurface(h.surfaceResponse(ticket: surfaceTicket))
            XCTAssertTrue(h.surfaceFrames.isEmpty, "Pipe B surface must never leapfrog unread Secure Input in Pipe A")
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.frames.last?["reason"], .string("secure-input-suppressed"))
        }

        // Subcase 2: Unread inputDisabled in Pipe A wins before Pipe B surface admission.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fastTicket = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fastTicket, identity: h.identity(1)))
            let surfaceTicket = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.env.onDrainBeforeSurface = { h.engine.inputSessionUnavailable("input-monitoring-disabled") }
            h.engine.completeSurface(h.surfaceResponse(ticket: surfaceTicket))
            XCTAssertTrue(h.surfaceFrames.isEmpty)
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.frames.last?["reason"], .string("input-monitoring-disabled"))
        }

        // Subcase 3: Unread applicationEvent in Pipe A invalidates Pipe B surface admission.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fastTicket = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fastTicket, identity: h.identity(1)))
            let surfaceTicket = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.env.onDrainBeforeSurface = {
                h.engine.applicationEvent(SourceHint(application: h.app("test.second", pid: 99, birth: "birth-2"), eventTimeMs: h.clock.unixMs))
            }
            h.engine.completeSurface(h.surfaceResponse(ticket: surfaceTicket))
            XCTAssertTrue(h.surfaceFrames.isEmpty)
        }

        // Subcase 4: Pipe A same-stamp content update during priority drain must NOT drop a Pipe B privateWindowBlocked boundary.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: id1, text: "t1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            let epochBefore = h.engine.captureEpoch

            // Pipe A drains a same-stamp text update (invalidating outstandingSurface) right before Pipe B reports privateWindowBlocked.
            h.env.onDrainBeforeSurface = {
                h.engine.complete(h.focusedFastResult(ticket: fast2, identity: id1, text: "t2"))
            }
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: id1,
                privateWindowBlocked: true,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertGreaterThan(h.engine.captureEpoch, epochBefore, "Same-stamp Pipe A content mutation must not drop Pipe B privateWindowBlocked boundary")
            XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("browser-excluded"))
            XCTAssertNil(h.gapFrames.last?["payload"]?["providerApplicationId"])
        }

        // Subcase 5: Re-entrant state mutation during validateBeforeAccept() drops stale unfocused anchor.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.unfocusedFastResult(ticket: fast1, identity: id1))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            let id2 = h.identity(2)
            var reentered = false
            h.env.onValidateBeforeAccept = {
                guard !reentered else { return }
                reentered = true
                h.engine.complete(h.unfocusedFastResult(ticket: fast2, identity: id2))
            }
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "stale-win-1", focused: nil))
            XCTAssertTrue(h.surfaceFrames.isEmpty, "Post-validateBeforeAccept ownership check must drop replaced anchor1")
        }

        // Subcase 6: Pipe A `.focusChanged` failure cancels in-flight surface so drain cannot admit old focus surface.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "f1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)

            h.env.onDrainBeforeSurface = {
                h.engine.complete(ReadResult(
                    token: fast2.token,
                    application: nil,
                    reason: "stale",
                    diagnostic: ReadDiagnostic(code: .focusChanged),
                    captureStartMs: h.clock.unixMs,
                    captureEndMs: h.clock.unixMs
                ))
            }
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "pre-focus-change"))
            XCTAssertTrue(h.surfaceFrames.isEmpty, "Pipe A .focusChanged failure must cancel in-flight surface")
        }

        // Subcase 7: Switching from resolved(id1) to pending unfocused(id2) during drainInputWorkerBeforeSurfaceAccept
        // must drop stale id1's security boundary and preserve surf2 / pendingUnfocusedAnchor(id2).
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            let id2 = h.identity(2)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "f1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            let epochBefore = h.engine.captureEpoch
            let gapsBefore = h.gapFrames.count

            h.env.onDrainBeforeSurface = {
                h.engine.complete(h.unfocusedFastResult(ticket: fast2, identity: id2))
            }
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: id1,
                privateWindowBlocked: true,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertEqual(h.engine.captureEpoch, epochBefore, "Stale id1 security boundary must not clobber newly pending unfocused id2")
            XCTAssertEqual(h.gapFrames.count, gapsBefore)
            let surf2 = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            XCTAssertEqual(surf2.anchor.sessionIdentity, id2)
            // Delivering surf2 succeeds cleanly.
            h.env.onDrainBeforeSurface = nil
            h.engine.completeSurface(h.surfaceResponse(ticket: surf2, text: "unfocused-id2", focused: nil))
            XCTAssertEqual(h.surfaceFrames.count, 1)
        }

        // Subcase 8: Switching from resolved(id1) to pending unfocused(id2) during validateBeforeAccept
        // must drop stale id1's normal surface reply and keep surf2 intact.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            let id2 = h.identity(2)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "f1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            var reentered = false
            h.env.onValidateBeforeAccept = {
                guard !reentered else { return }
                reentered = true
                h.engine.complete(h.unfocusedFastResult(ticket: fast2, identity: id2))
            }
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "stale-id1-surface"))
            XCTAssertTrue(h.surfaceFrames.isEmpty, "Post-validateBeforeAccept must drop id1 surface once pending unfocused id2 took over")
            XCTAssertEqual(h.engine.outstandingSurfaceTicket?.anchor.sessionIdentity, id2)
        }
    }

    func testP03AnchorDriftCapsImmediateRealignForFocusedAndUnfocusedWindows() throws {
        // Subcase 1: Focused window drift cap (1 immediate re-align per sessionIdentity).
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)

            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: id1, text: "t1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(20)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: id1,
                anchorDrifted: true,
                reason: "stale",
                diagnostic: ReadDiagnostic(code: .focusChanged),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2, "First focused drift triggers 1 immediate re-align")

            let fast2 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast2, identity: id1, text: "t1"))
            let surf2 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(20)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf2.token,
                application: surf2.anchor.application,
                sessionIdentity: id1,
                anchorDrifted: true,
                reason: "stale",
                diagnostic: ReadDiagnostic(code: .focusChanged),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2, "Second focused drift on same sessionIdentity must wait for reconciliationSpacing")

            h.clock.advance(1_000)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 3)
            let id2 = h.identity(2)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id2, text: "t2"))
            let surf3 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(20)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf3.token,
                application: surf3.anchor.application,
                sessionIdentity: id2,
                anchorDrifted: true,
                reason: "stale",
                diagnostic: ReadDiagnostic(code: .focusChanged),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 4, "New sessionIdentity gets a fresh 1-shot re-align budget")
        }

        // Subcase 2: Unfocused pending window drift preserves drift budget AND closes stale prior focused target on 2nd drift.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let idFocused = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: idFocused, text: "old"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "old-tree"))
            let contextsBefore = h.contextFrames.count

            h.clock.advance(1_000)
            h.engine.tick()
            let idUnfocused = h.identity(10)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.unfocusedFastResult(ticket: fast1, identity: idUnfocused))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(20)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: idUnfocused,
                anchorDrifted: true,
                reason: "stale",
                diagnostic: ReadDiagnostic(code: .focusChanged),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 3, "First unfocused drift triggers 1 immediate re-align")

            let fast2 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.unfocusedFastResult(ticket: fast2, identity: idUnfocused))
            let surf2 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(20)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf2.token,
                application: surf2.anchor.application,
                sessionIdentity: idUnfocused,
                anchorDrifted: true,
                reason: "stale",
                diagnostic: ReadDiagnostic(code: .focusChanged),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 3, "Second unfocused drift on same sessionIdentity must not ping-pong")
            XCTAssertEqual(h.contextFrames.count, contextsBefore + 1, "Second unfocused drift closes stale prior focused target")
            XCTAssertEqual(h.contextFrames.last?["payload"]?["reason"], .string("focus-unavailable"))
        }
    }

    func testP13ContentVersionBidirectionalTimestampFenceInputTextAndClockRollback() throws {
        // Subcase 1: workerSubmitDirty immediately cancels in-flight SurfaceReadTicket.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: h.identity(1), text: "hello"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            let cancelsBefore = h.env.surfaceCancelCalls

            h.engine.workerSubmitDirty()
            XCTAssertEqual(h.env.surfaceCancelCalls, cancelsBefore + 1)
            XCTAssertNil(h.engine.outstandingSurfaceTicket)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1))
            XCTAssertTrue(h.surfaceFrames.isEmpty)
        }

        // Subcase 2: Pipe A -> Pipe B backward captureEndMs (< lastEmittedEvidenceEndMs) is hard-rejected.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            let id1 = h.identity(1)
            h.clock.advance(100)
            let textEndMs = h.clock.unixMs
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: id1, text: "newer-text"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.engine.completeSurface(h.surfaceResponse(
                ticket: surf1,
                text: "older-tree",
                captureStartMs: textEndMs - 100,
                captureEndMs: textEndMs - 1
            ))
            XCTAssertTrue(h.surfaceFrames.isEmpty, "Surface frame with captureEndMs < lastEmittedEvidenceEndMs must be rejected")
        }

        // Subcase 3: Symmetric Pipe B -> Pipe A backward captureEndMs drops backward text/selection,
        // preserves input.text keystrokes, and schedules 1 immediate catch-up read.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, selectionCapture: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: id1, text: "v1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            let stalePipeAEndMs = h.clock.unixMs

            h.clock.advance(40)
            let newerSurfaceEndMs = h.clock.unixMs
            h.engine.completeSurface(h.surfaceResponse(
                ticket: surf1,
                text: "tree-v1",
                captureStartMs: newerSurfaceEndMs - 10,
                captureEndMs: newerSurfaceEndMs
            ))
            XCTAssertEqual(h.surfaceFrames.count, 1)

            let textCountBefore = h.textFrames.count
            let surfLaunchCountBefore = h.env.launchedSurfaces.count
            let sel = SelectionReadResult(text: "v2", source: "ax.selection", rangeStart: 0, truncated: false, missingReasons: [])
            let keystroke = h.inputRecord(identity: id1, text: "k", timeMs: stalePipeAEndMs)
            h.engine.complete(h.focusedFastResult(
                ticket: fast2,
                identity: id1,
                text: "v2",
                selection: sel,
                inputRecords: [keystroke],
                captureStartMs: stalePipeAEndMs - 5,
                captureEndMs: stalePipeAEndMs
            ))
            XCTAssertEqual(h.inputTextFrames.count, 1, "Legitimate input.text keystrokes must survive newer Pipe B surface")
            XCTAssertEqual(h.textFrames.count, textCountBefore, "Backward Pipe A text.snapshot must not invert EvidenceCorrelator")
            XCTAssertTrue(h.selectionFrames.isEmpty, "Backward Pipe A selection.snapshot must not invert EvidenceCorrelator")
            XCTAssertEqual(h.env.launchedSurfaces.count, surfLaunchCountBefore, "Backward Pipe A read must not launch a stale surface read")

            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 3)
        }

        // Subcase 4: Emitting selection.snapshot or input.text invalidates an in-flight SurfaceReadTicket.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, selectionCapture: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "same-text"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            let cancelsBefore = h.env.surfaceCancelCalls
            let sel = SelectionReadResult(text: "same", source: "ax.selection", rangeStart: 0, truncated: false, missingReasons: [])
            h.engine.complete(h.focusedFastResult(ticket: fast2, identity: id1, text: "same-text", selection: sel))
            XCTAssertEqual(h.selectionFrames.count, 1)
            XCTAssertGreaterThan(h.env.surfaceCancelCalls, cancelsBefore, "New selection.snapshot must invalidate in-flight SurfaceReadTicket")

            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "stale-after-selection"))
            XCTAssertTrue(h.surfaceFrames.isEmpty)
        }

        // Subcase 5: Wall-clock rollback (NTP step backward) must NEVER spin at 0ms under backwardSameSurfaceRead.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "v1"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.clock.advance(40)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "tree-v1"))

            // Simulate NTP stepping wall clock backward by 2_000ms while monotonic advances.
            h.clock.unixMs -= 2_000
            h.clock.advance(1_000)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "v2"))

            // Immediate tick must NOT launch another read (must wait for reconciliationSpacing).
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2, "NTP wall-clock rollback must never spin at 0ms")
        }
    }

    func testSurfaceSecurityBoundariesPrecedenceLivenessAndProviderIdSuppression() throws {
        // Subcase 1: privateWindowBlocked beats read deadline, suppresses payload["providerApplicationId"],
        // and preserves liveness even when Pipe A has an outstanding read (nextRead == nil).
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: h.identity(1)))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2)

            h.clock.advance(surf1.deadlineMonotonicMs - h.clock.monotonicMs + 10)
            let epochBefore = h.engine.captureEpoch
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: surf1.anchor.sessionIdentity,
                privateWindowBlocked: true,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertGreaterThan(h.engine.captureEpoch, epochBefore)
            XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("browser-excluded"))
            XCTAssertNil(h.gapFrames.last?["payload"]?["providerApplicationId"],
                         "Security boundary gap must never leak providerApplicationId")

            h.clock.advance(1_000)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 3, "privateWindowBlocked with outstanding Pipe A read must not stall nextRead")

            // Subsequent Pipe A browser-excluded poll in the same sealed epoch coalesces cleanly.
            let epochAfterSurfaceBlock = h.engine.captureEpoch
            let gapsAfterSurfaceBlock = h.gapFrames.count
            let contextsAfterSurfaceBlock = h.contextFrames.count
            let retiresAfterSurfaceBlock = h.env.retireCalls
            h.engine.complete(ReadResult(
                token: try XCTUnwrap(h.env.launched.last).token,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertEqual(h.engine.captureEpoch, epochAfterSurfaceBlock)
            XCTAssertEqual(h.gapFrames.count, gapsAfterSurfaceBlock)
            XCTAssertEqual(h.contextFrames.count, contextsAfterSurfaceBlock)
            XCTAssertEqual(h.env.retireCalls, retiresAfterSurfaceBlock)

            // Polling stays alive after coalescing the Pipe A browser-excluded reply.
            h.clock.advance(1_000)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 4)
        }

        // Subcase 2: application-excluded from SurfaceReadWorker seals epoch silently with zero attributed gap.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: h.identity(1)))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            let gapsBefore = h.gapFrames.count
            let contextsBefore = h.contextFrames.count
            let epochBefore = h.engine.captureEpoch

            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: surf1.anchor.sessionIdentity,
                reason: "application-excluded",
                diagnostic: ReadDiagnostic(code: .applicationNotAllowed),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertGreaterThan(h.engine.captureEpoch, epochBefore)
            XCTAssertEqual(h.gapFrames.count, gapsBefore, "application-excluded must not attribute a gap to the prior allowed app")
            XCTAssertEqual(h.contextFrames.count, contextsBefore)

            h.clock.advance(1_000)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, 2, "application-excluded must keep polling alive")
        }

        // Subcase 3: .securityExcluded / .secureField beats deadline, beats backward timestamp,
        // refuses non-nil surface payload, and suppresses payload["providerApplicationId"].
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            h.clock.advance(100)
            let textEndMs = h.clock.unixMs
            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast1, identity: h.identity(1)))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            // Past deadline AND backward timestamp AND poisoned with a non-nil surface payload!
            h.clock.advance(surf1.deadlineMonotonicMs - h.clock.monotonicMs + 25)
            var poisoned = h.surfaceResponse(ticket: surf1, text: "SECRET-MUST-NOT-EMIT", captureStartMs: textEndMs - 50, captureEndMs: textEndMs - 10)
            poisoned.surfaceFailure = .securityExcluded
            poisoned.diagnostic = ReadDiagnostic(code: .secureField)
            h.engine.completeSurface(poisoned)

            XCTAssertTrue(h.surfaceFrames.isEmpty, "Poisoned .securityExcluded response with non-nil surface must never emit surface.snapshot")
            XCTAssertEqual(h.gapFrames.last?["payload"]?["reason"], .string("policy-boundary"))
            XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-security-excluded"))
            XCTAssertNil(h.gapFrames.last?["payload"]?["providerApplicationId"])
        }

        // Subcase 4: SurfaceReadResponse.secureInputDetected / secure-input-indicated pauses capture cleanly.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: h.identity(1)))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            h.engine.completeSurface(SurfaceReadResponse(
                token: surf1.token,
                application: surf1.anchor.application,
                sessionIdentity: surf1.anchor.sessionIdentity,
                secureInputDetected: true,
                reason: "secure-input-active",
                diagnostic: ReadDiagnostic(code: .secureField),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertEqual(h.engine.state, "paused")
            XCTAssertEqual(h.frames.last?["reason"], .string("secure-input-suppressed"))
        }

        // Subcase 5: Pipe A text success with surfaceAnchor == nil + .securityExcluded cancels in-flight surface.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "same"))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            var nextRes = h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "same", includeAnchor: false)
            nextRes.surfaceFailure = .securityExcluded
            let cancelsBefore = h.env.surfaceCancelCalls
            h.engine.complete(nextRes)
            XCTAssertGreaterThan(h.env.surfaceCancelCalls, cancelsBefore)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "stale-after-sec"))
            XCTAssertTrue(h.surfaceFrames.isEmpty)
        }

        // Subcase 6: Diagnostic-only `.surfaceSecurityExcluded` (surfaceFailure == nil) beats deadline,
        // blocks non-nil surface, and suppresses payload["providerApplicationId"].
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: h.identity(1)))
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)

            h.clock.advance(surf1.deadlineMonotonicMs - h.clock.monotonicMs + 15)
            var diagOnly = h.surfaceResponse(ticket: surf1, text: "SECRET-DIAG-ONLY")
            diagOnly.surfaceFailure = nil
            diagOnly.diagnostic = ReadDiagnostic(code: .surfaceSecurityExcluded)
            h.engine.completeSurface(diagOnly)

            XCTAssertTrue(h.surfaceFrames.isEmpty)
            XCTAssertEqual(h.gapFrames.last?["payload"]?["reason"], .string("policy-boundary"))
            XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-security-excluded"))
            XCTAssertNil(h.gapFrames.last?["payload"]?["providerApplicationId"])
        }
    }

    func testP14UnfocusedAntiLivelockStaleTargetClosureOrphanCancelAndLaunchOutcomes() throws {
        // Subcase 1: Second fast unfocused read for SAME window preserves focusGeneration & in-flight SurfaceReadWorker.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)

            let fast1 = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.unfocusedFastResult(ticket: fast1, identity: id1))
            XCTAssertTrue(h.contextFrames.isEmpty, "Unfocused window must wait for verified non-empty surface before context.changed")
            let surf1 = try XCTUnwrap(h.env.launchedSurfaces.last)
            let focusGenBefore = h.engine.focusGeneration
            let surfaceCancelsBefore = h.env.surfaceCancelCalls

            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let fast2 = try XCTUnwrap(h.env.launched.last)
            XCTAssertNotEqual(fast2.token, fast1.token)
            h.engine.complete(h.unfocusedFastResult(ticket: fast2, identity: id1))
            XCTAssertEqual(h.engine.focusGeneration, focusGenBefore, "P1-4: matching pending unfocused read must not bump focusGeneration")
            XCTAssertEqual(h.env.surfaceCancelCalls, surfaceCancelsBefore, "P1-4: matching pending unfocused read must not kill in-flight SurfaceReadWorker")
            XCTAssertEqual(h.engine.outstandingSurfaceTicket, surf1)

            h.clock.advance(40)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf1, text: "canvas-node", focused: nil))
            XCTAssertEqual(h.contextFrames.count, 1)
            XCTAssertEqual(h.surfaceFrames.count, 1)
            XCTAssertEqual(h.contextFrames.last?["target"], h.surfaceFrames.last?["target"])
            XCTAssertEqual(h.contextFrames.last?["stamp"], h.surfaceFrames.last?["stamp"])
            let validator = try ContractValidator()
            for frame in h.frames { _ = try validator.encodeFrame(frame) }
        }

        // Subcase 2: focused(idA) -> unfocused(pending idB) -> timeout / .failed / invalid-surface ALL close stale idA target.
        for mode in ["timeout", "failed-launch", "invalid-surface"] {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let idA = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: idA, text: "old-focus"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "old-tree"))
            let contextsBefore = h.contextFrames.count

            h.clock.advance(1_000)
            h.engine.tick()
            let idB = h.identity(2)
            if mode == "failed-launch" {
                h.env.surfaceLaunchOutcome = .failed
            }
            h.engine.complete(h.unfocusedFastResult(ticket: h.env.launched.last!, identity: idB))
            if mode == "timeout" {
                let surfB = try XCTUnwrap(h.env.launchedSurfaces.last)
                h.clock.advance(surfB.deadlineMonotonicMs - h.clock.monotonicMs)
                h.engine.tick()
                XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-time-budget"))
                // Positive check: non-security surface timeout gap DOES carry payload["providerApplicationId"].
                XCTAssertEqual(h.gapFrames.last?["payload"]?["providerApplicationId"], .string("test.allowed"))
            } else if mode == "failed-launch" {
                XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-provider-unavailable"))
                XCTAssertEqual(h.gapFrames.last?["payload"]?["providerApplicationId"], .string("test.allowed"))
            } else {
                let surfB = try XCTUnwrap(h.env.launchedSurfaces.last)
                let emptySnap = SurfaceBaseline().snapshot(surfaceId: idB.surfaceId, scope: "window", nodes: [], complete: true, matchingKnown: true, truncated: false, missingReasons: [])
                h.engine.completeSurface(SurfaceReadResponse(
                    token: surfB.token,
                    application: surfB.anchor.application,
                    sessionIdentity: idB,
                    surface: emptySnap,
                    captureStartMs: h.clock.unixMs,
                    captureEndMs: h.clock.unixMs
                ))
            }
            XCTAssertEqual(h.contextFrames.count, contextsBefore + 1, "mode=\(mode) must close stale idA target")
            XCTAssertEqual(h.contextFrames.last?["payload"]?["reason"], .string("focus-unavailable"))
            XCTAssertEqual(h.gapFrames.last?["target"]?["kind"], .string("unresolved"))
        }

        // Subcase 3: focused(id1) -> unfocused(pending id2) -> focused(id1) cancels orphan surface,
        // preserves deduplicator (no duplicate text.snapshot!) AND preserves P1-3 timestamp fence.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            let id1 = h.identity(1)
            h.clock.advance(100)
            let id1EndMs = h.clock.unixMs
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "f1"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "f1-tree"))
            XCTAssertEqual(h.textFrames.count, 1)

            h.clock.advance(1_000)
            h.engine.tick()
            let id2 = h.identity(2)
            h.engine.complete(h.unfocusedFastResult(ticket: h.env.launched.last!, identity: id2))
            let orphanSurf = try XCTUnwrap(h.env.launchedSurfaces.last)
            XCTAssertTrue(orphanSurf.anchor.focusAbsent)

            // Bounce back to id1 with unchanged text "f1": must NOT duplicate text.snapshot, must cancel orphanSurf,
            // and must immediately launch a fresh focused surface read for id1.
            h.clock.advance(50)
            h.engine.workerDirty()
            h.clock.advance(50)
            h.engine.tick()
            let cancelsBefore = h.env.surfaceCancelCalls
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "f1"))
            XCTAssertEqual(h.textFrames.count, 1, "Returning to same focused id1 must not duplicate unchanged text.snapshot")
            XCTAssertGreaterThan(h.env.surfaceCancelCalls, cancelsBefore, "Returning to same focused id1 must cancel orphaned unfocused surface")
            let resumedSurf = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            XCTAssertEqual(resumedSurf.anchor.focusAbsent, false)

            // Late response for orphanSurf is dropped.
            let surfCountBefore = h.surfaceFrames.count
            h.engine.completeSurface(h.surfaceResponse(ticket: orphanSurf, text: "stale-unfocused", focused: nil))
            XCTAssertEqual(h.surfaceFrames.count, surfCountBefore)

            // P1-3 fence for id1 was NOT zeroed: a backward timestamp surface for id1 is still rejected.
            h.engine.completeSurface(h.surfaceResponse(ticket: resumedSurf, text: "older-f1-tree", captureStartMs: id1EndMs - 50, captureEndMs: id1EndMs - 1))
            XCTAssertEqual(h.surfaceFrames.count, surfCountBefore, "Preserved P1-3 fence must reject backward surface for id1")
        }

        // Subcase 4: Independent readyForSurfaceRead, deferredReaping (+25ms backoff cushion), failed launch, and wake deadline hygiene.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
            h.control("pause")
            XCTAssertEqual(h.engine.state, "paused")

            h.env.workerReady = true
            h.env.surfaceReady = false
            h.control("resume")
            XCTAssertEqual(h.engine.state, "running", "P1-4: SurfaceReadWorker reaping must never block resume")
            h.clock.advance(50)
            h.engine.tick()
            let fast = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast, identity: h.identity(1)))
            XCTAssertTrue(h.env.launchedSurfaces.isEmpty, "Surface launch waits while surfaceReady == false")
            XCTAssertEqual(h.textFrames.count, 1, "Fast text capture proceeds unaffected while surface worker reaps")
            XCTAssertNotEqual(h.engine.nextWakeDeadlineMs, h.clock.monotonicMs)

            // deferredReaping pushes retry due by +25ms (zero 0ms spin) without emitting a bogus gap.
            h.env.surfaceReady = true
            h.env.surfaceLaunchOutcome = .deferredReaping
            let gapsBefore = h.gapFrames.count
            let tDeferred = h.clock.monotonicMs
            h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 1)
            XCTAssertNil(h.engine.outstandingSurfaceTicket)
            XCTAssertEqual(h.gapFrames.count, gapsBefore)
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tDeferred + 25, "deferredReaping must delay retry by 25ms instead of 0ms spinning")

            // Once 25ms elapses and reaping completes, queued anchor launches cleanly.
            h.env.surfaceLaunchOutcome = .launched
            h.clock.advance(25)
            h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 2)
            XCTAssertNotNil(h.engine.outstandingSurfaceTicket)
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "ok"))

            // Synchronous `.failed` launch emits `.surfaceProviderUnavailable` gap without re-entrancy.
            h.clock.advance(1_000)
            h.engine.tick()
            h.env.surfaceLaunchOutcome = .failed
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: h.identity(2), text: "next"))
            XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-provider-unavailable"))
        }
    }

    func testP15TypingDeferralBoundedCapIdleBackoffIdleResetAndIsolatedSurfaceTimeout() throws {
        let h = DualWorkerHarness()
        h.start(scope: "window", inputText: true, sampleIntervalMs: 1_000)
        let id1 = h.identity(1)

        // Initial focus resolves and completes first surface immediately.
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "a"))
        XCTAssertEqual(h.env.launchedSurfaces.count, 1)
        h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "a"))

        // Steady-state unchanged cycles step up idle backoff (`1s -> 1s -> 2s`), and a changed surface resets it.
        h.clock.advance(1_000)
        h.engine.tick()
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "a"))
        h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "a")) // unchanged -> lastSurfaceChanged = false
        h.clock.advance(1_000)
        h.engine.tick()
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "a")) // streak = 1 -> 1s
        h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "a"))
        h.clock.advance(1_000)
        h.engine.tick()
        let tBeforeBackoff = h.clock.monotonicMs
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "a")) // streak = 2 -> 2s
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, tBeforeBackoff + 500, "outstanding surface deadline is 500ms")
        // A changed surface resets the backed-off 2s schedule back to 1s.
        h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "a-updated"))
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, tBeforeBackoff + 1_000, "Changed surface.snapshot must reset idle backoff to base spacing")

        // Active typing on SAME focus defers new SurfaceReadTicket by 300ms, capped at 1_000ms under continuous typing.
        h.clock.advance(1_000)
        h.engine.tick()
        let tTypingStart = h.clock.monotonicMs
        let launchesBeforeTyping = h.env.launchedSurfaces.count
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "ab"))
        XCTAssertEqual(h.env.launchedSurfaces.count, launchesBeforeTyping, "P1-5: Active typing defers immediate surface read")
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, tTypingStart + 300)

        for step in 1...5 {
            h.clock.advance(140)
            h.engine.workerDirty()
            h.clock.advance(10)
            let launchedBeforeStep = h.env.launched.count
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, launchedBeforeStep + 1, "Each typing burst step must launch a real Pipe A fast read")
            let fast = try XCTUnwrap(h.env.launched.last)
            h.engine.complete(h.focusedFastResult(ticket: fast, identity: id1, text: "ab\(step)"))
            XCTAssertEqual(h.env.launchedSurfaces.count, launchesBeforeTyping)
        }
        // Hit 1_000ms cap under .deferredReaping, then verify workerDirty() does NOT rewind the +25ms cushion.
        let remainingToCap = (tTypingStart + 1_000) - h.clock.monotonicMs
        XCTAssertGreaterThan(remainingToCap, 0)
        h.clock.advance(remainingToCap)
        h.env.surfaceLaunchOutcome = .deferredReaping
        let tAtCap = h.clock.monotonicMs
        h.engine.tick()
        XCTAssertEqual(h.env.launchedSurfaces.count, launchesBeforeTyping + 1)
        XCTAssertNil(h.engine.outstandingSurfaceTicket)
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, tAtCap + 25)

        h.clock.advance(5)
        h.engine.workerDirty()
        XCTAssertEqual(h.engine.nextWakeDeadlineMs, tAtCap + 15, "workerDirty() sets Pipe A debounce at +10ms without rewinding surfaceLaunchDueMs")
        h.env.surfaceLaunchOutcome = .launched
        h.clock.advance(20)
        h.engine.tick()
        XCTAssertEqual(h.env.launchedSurfaces.count, launchesBeforeTyping + 2, "Bounded 1s deferral cap + 25ms reap cushion launches cleanly without starvation")
        h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "ab5"))
        // Drain any Pipe A read launched by the workerDirty() above before testing idle intra-app reset.
        if let trailingFast = h.env.launched.last, trailingFast.deadlineMonotonicMs > h.clock.monotonicMs {
            h.engine.complete(h.focusedFastResult(ticket: trailingFast, identity: id1, text: "ab5"))
            if let trailingSurf = h.engine.outstandingSurfaceTicket {
                h.engine.completeSurface(h.surfaceResponse(ticket: trailingSurf, text: "ab5"))
            }
        }
        let launchesBeforeFocusSwitch = h.env.launchedSurfaces.count

        // Intra-app focus switch while SurfaceReadWorker is IDLE uses in-place reset (with exact policyRevision & epoch).
        let resetsBefore = h.env.surfaceResetCalls
        let cancelsBefore = h.env.surfaceCancelCalls
        h.clock.advance(1_000)
        h.engine.tick()
        let id2 = h.identity(2)
        h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id2, text: "field-2"))
        XCTAssertEqual(h.env.surfaceResetCalls, resetsBefore + 1, "P1-5: Idle intra-app focus switch uses in-place reset")
        XCTAssertEqual(h.env.surfaceResetArgs.last?.policyRevision, 1)
        XCTAssertEqual(h.env.surfaceResetArgs.last?.captureEpoch, h.engine.captureEpoch)
        XCTAssertEqual(h.env.surfaceCancelCalls, cancelsBefore)
        XCTAssertEqual(h.env.launchedSurfaces.count, launchesBeforeFocusSwitch + 1)

        // SurfaceReadWorker timeout cancels ONLY surface worker without pausing or retiring InputSessionWorker.
        let inputCancelsBefore = h.env.cancelCalls
        let inputRetiresBefore = h.env.retireCalls
        let surfTimeoutTicket = try XCTUnwrap(h.env.launchedSurfaces.last)
        h.clock.advance(surfTimeoutTicket.deadlineMonotonicMs - h.clock.monotonicMs)
        h.engine.tick()
        XCTAssertEqual(h.engine.state, "running", "Surface timeout must never pause capture")
        XCTAssertEqual(h.env.surfaceCancelCalls, cancelsBefore + 1)
        XCTAssertEqual(h.env.cancelCalls, inputCancelsBefore, "Surface timeout must never touch InputSessionWorker")
        XCTAssertEqual(h.env.retireCalls, inputRetiresBefore)
        XCTAssertEqual(h.gapFrames.last?["payload"]?["diagnostic"]?["code"], .string("surface-time-budget"))
        XCTAssertEqual(h.gapFrames.last?["payload"]?["providerApplicationId"], .string("test.allowed"))
    }

    func testMotionDebounceDiscreteReleaseSettleUnfocusedScrollAndUnattendedDualWorkerBackoff() throws {
        // Subcase 1: Continuous scrollSample defers Pipe B by 280ms trailing quiet window,
        // capped at 1_000ms for continuous gestures; works for already-promoted unfocused windows too,
        // while brand-new focus/window capture never defers.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)

            // First focus captures immediately (never deferred even if scroll arrived before first read).
            h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "doc"))
            XCTAssertEqual(h.env.launchedSurfaces.count, 1, "Initial focus surface must never be deferred by prior scroll")
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "doc-v1"))

            // Next reconciliation during active scroll defers Pipe B by 280ms.
            h.clock.advance(1_000)
            h.engine.tick()
            let tScrollStart = h.clock.monotonicMs
            h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "doc"))
            XCTAssertEqual(h.env.launchedSurfaces.count, 1, "Active scroll must defer same-focus Pipe B launch")
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tScrollStart + 280)

            // Continuous scrolling extends quiet window up to bounded 1_000ms cap.
            for _ in 1...5 {
                h.clock.advance(180)
                h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
                h.engine.tick()
                XCTAssertEqual(h.env.launchedSurfaces.count, 1)
            }
            let remainingToCap = (tScrollStart + 1_000) - h.clock.monotonicMs
            XCTAssertGreaterThan(remainingToCap, 0)
            h.clock.advance(remainingToCap)
            h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 2, "Continuous scroll must checkpoint at 1_000ms cap")
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "doc-v2"))
            // Drain the Pipe A reconciliation read launched at tScrollStart + 1_000ms.
            if let pendingFast = h.engine.outstanding {
                h.engine.complete(h.focusedFastResult(ticket: pendingFast, identity: id1, text: "doc"))
                if let trailingSurf = h.engine.outstandingSurfaceTicket {
                    h.engine.completeSurface(h.surfaceResponse(ticket: trailingSurf, text: "doc-v2"))
                }
            }

            // Already-promoted unfocused window (e.g. CAD canvas / chat list without text focus) also defers on scroll,
            // while its initial unpromoted capture launches immediately.
            h.clock.advance(1_000); h.engine.tick()
            let idUnfocused = h.identity(10)
            h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.unfocusedFastResult(ticket: h.env.launched.last!, identity: idUnfocused))
            let surfCountAfterNewUnfocused = h.env.launchedSurfaces.count
            XCTAssertNotNil(h.engine.outstandingSurfaceTicket, "Brand-new unfocused window must launch immediately")
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "canvas-v1", focused: nil))

            h.clock.advance(1_000); h.engine.tick()
            let tUnfocusedScroll = h.clock.monotonicMs
            h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.unfocusedFastResult(ticket: h.env.launched.last!, identity: idUnfocused))
            XCTAssertEqual(h.env.launchedSurfaces.count, surfCountAfterNewUnfocused, "Already-promoted unfocused window must defer during scroll")
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tUnfocusedScroll + 280)
            h.clock.advance(280); h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, surfCountAfterNewUnfocused + 1, "Unfocused scroll launches cleanly once 280ms quiet window elapses")
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "canvas-v2", focused: nil))
        }

        // Subcase 2: Slider drag (dragSample) -> mouse-up (pointerRelease) / shortcutPress / menuAction
        // tighten motion deferral to 100ms settle without rewinding active typing deferral or .deferredReaping +25ms cushion,
        // and focus switch clears stale typingQuietUntilMs.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, menuActions: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)

            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "slider"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "Gain: 50.0 | Pressure: 68.0"))

            // Start dragging slider across reconciliation poll -> deferred by 280ms.
            h.clock.advance(1_000); h.engine.tick()
            h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "slider"))
            XCTAssertEqual(h.env.launchedSurfaces.count, 1)

            // 20ms later, user releases mouse on slider -> tightens surface due from +260ms to +100ms!
            h.clock.advance(20)
            let tRelease = h.clock.monotonicMs
            h.engine.inputActivity(InputActivitySample(application: app, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tRelease + 100, "Mouse-up after drag must tighten deferral to 100ms settle")
            h.clock.advance(99); h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 1)
            h.clock.advance(1); h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 2)
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "Gain: 72.5 | Pressure: 70.0"))
            XCTAssertEqual(h.surfaceFrames.count, 2)

            // Active typing deferral (300ms) must NOT be rewound to 100ms by pointerRelease!
            h.clock.advance(1_000); h.engine.tick()
            let tTypingAndDrag = h.clock.monotonicMs
            h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "slider-typed"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tTypingAndDrag + 300)
            h.clock.advance(20)
            h.engine.inputActivity(InputActivitySample(application: app, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tTypingAndDrag + 300,
                           "pointerRelease must not rewind active typing deferral (300ms > 120ms)")
            h.clock.advance(280); h.engine.tick()
            XCTAssertEqual(h.env.launchedSurfaces.count, 3)
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "Gain: 72.5 | Pressure: 70.0"))

            // Focus switch clears stale typingQuietUntilMs so drag + shortcutPress on new focus tightens to 100ms
            // well BEFORE the old focus's 300ms typing quiet window would expire (non-tautological).
            do {
                let hf = DualWorkerHarness()
                hf.start(scope: "window", inputText: true, inputActivity: true, sampleIntervalMs: 1_000)
                let fApp = hf.app()
                let f1 = hf.identity(1)
                hf.engine.complete(hf.focusedFastResult(ticket: hf.env.launched.last!, identity: f1, text: "a"))
                hf.engine.completeSurface(hf.surfaceResponse(ticket: hf.env.launchedSurfaces.last!, text: "a"))

                // Active typing on f1 sets typingQuietUntilMs = tTyping + 310 (via text mutation + workerDirty).
                hf.clock.advance(1_000); hf.engine.tick()
                let tTyping = hf.clock.monotonicMs
                hf.engine.complete(hf.focusedFastResult(ticket: hf.env.launched.last!, identity: f1, text: "ab"))
                hf.clock.advance(10)
                hf.engine.workerDirty() // typingQuietUntilMs = tTyping + 310
                hf.clock.advance(10); hf.engine.tick()

                // Focus switches to f2 at tTyping + 20 (clears typingQuietUntilMs = 0), then 1-shot anchorDrift
                // re-aligns Pipe A on f2 at tTyping + 30 WITHOUT touching typingQuietUntilMs.
                let f2 = hf.identity(2)
                hf.engine.complete(hf.focusedFastResult(ticket: hf.env.launched.last!, identity: f2, text: "panel-2"))
                let surfF2 = try XCTUnwrap(hf.engine.outstandingSurfaceTicket)
                hf.clock.advance(10)
                hf.engine.completeSurface(SurfaceReadResponse(
                    token: surfF2.token,
                    application: surfF2.anchor.application,
                    sessionIdentity: f2,
                    anchorDrifted: true,
                    reason: "stale",
                    diagnostic: ReadDiagnostic(code: .focusChanged),
                    captureStartMs: hf.clock.unixMs,
                    captureEndMs: hf.clock.unixMs
                ))
                hf.engine.tick() // Immediate 1-shot re-align on f2 at tTyping + 30
                hf.engine.inputActivity(InputActivitySample(application: fApp, category: .dragSample, callbackTimeMs: hf.clock.unixMs))
                hf.engine.complete(hf.focusedFastResult(ticket: hf.env.launched.last!, identity: f2, text: "panel-2"))
                hf.clock.advance(10)
                let tShortcut = hf.clock.monotonicMs
                XCTAssertLessThan(tShortcut + 100, tTyping + 310, "Precondition: shortcut settle must precede old typingQuietUntilMs")
                hf.engine.inputActivity(InputActivitySample(application: fApp, category: .shortcutPress, callbackTimeMs: hf.clock.unixMs))
                XCTAssertEqual(hf.engine.nextWakeDeadlineMs, tShortcut + 100,
                               "shortcutPress on new focus must tighten motion deferral to 100ms without stale typingQuietUntilMs leak")
                hf.clock.advance(100); hf.engine.tick()
                hf.engine.completeSurface(hf.surfaceResponse(ticket: hf.env.launchedSurfaces.last!, text: "panel-2-after-shortcut"))

                // New unfocused window switch also clears stale typingQuietUntilMs (non-tautological).
                hf.clock.advance(1_000); hf.engine.tick()
                let tTyping2 = hf.clock.monotonicMs
                hf.engine.complete(hf.focusedFastResult(ticket: hf.env.launched.last!, identity: f2, text: "panel-2-edit"))
                hf.clock.advance(10)
                hf.engine.workerDirty() // typingQuietUntilMs = tTyping2 + 310
                hf.clock.advance(10); hf.engine.tick()

                let fUnfocused = hf.identity(30)
                hf.engine.complete(hf.unfocusedFastResult(ticket: hf.env.launched.last!, identity: fUnfocused))
                hf.engine.completeSurface(hf.surfaceResponse(ticket: hf.env.launchedSurfaces.last!, text: "canvas-30", focused: nil))
                // On promoted unfocused window (`currentFocusAbsent == true`), workerDirty triggers Pipe A in 10ms without setting typingQuietUntilMs.
                hf.clock.advance(10)
                hf.engine.workerDirty()
                hf.clock.advance(10); hf.engine.tick()
                hf.engine.inputActivity(InputActivitySample(application: fApp, category: .dragSample, callbackTimeMs: hf.clock.unixMs))
                hf.engine.complete(hf.unfocusedFastResult(ticket: hf.env.launched.last!, identity: fUnfocused))
                hf.clock.advance(10)
                let tUnfocusedRelease = hf.clock.monotonicMs
                XCTAssertLessThan(tUnfocusedRelease + 100, tTyping2 + 310,
                                  "Precondition: unfocused release settle must precede old typingQuietUntilMs")
                hf.engine.inputActivity(InputActivitySample(application: fApp, category: .pointerRelease, callbackTimeMs: hf.clock.unixMs))
                XCTAssertEqual(hf.engine.nextWakeDeadlineMs, tUnfocusedRelease + 100,
                               "New unfocused window switch must clear stale typingQuietUntilMs")
            }

            // menuAction during drag also tightens motion deferral to 100ms settle.
            let id2 = h.identity(2)
            h.clock.advance(1_000); h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id2, text: "panel-2"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "panel-2"))
            h.clock.advance(1_000); h.engine.tick()
            h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id2, text: "panel-2"))
            h.clock.advance(10)
            let tMenu = h.clock.monotonicMs
            let stampNow = h.engine.stamp
            h.engine.menuAction(MenuActionRecord(
                application: app,
                path: ["Edit", "Apply"],
                truncated: false,
                observedAtMs: h.clock.unixMs,
                privateState: "normal",
                captureEpoch: Int64(stampNow["captureEpoch"]?.numberValue ?? 1),
                foregroundGeneration: Int64(stampNow["foregroundGeneration"]?.numberValue ?? 1),
                focusGeneration: Int64(stampNow["focusGeneration"]?.numberValue ?? 1),
                policyRevision: Int64(stampNow["policyRevision"]?.numberValue ?? 1),
                fieldSecurity: "strict"
            ))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tMenu + 100,
                           "menuAction interrupting drag must tighten motion deferral to 100ms settle")
            h.clock.advance(100); h.engine.tick()
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "panel-2-after-menu"))

            // pointerRelease at the 1_000ms deferral cap must NEVER rewind a .deferredReaping +25ms cushion!
            h.clock.advance(1_000); h.engine.tick()
            let tCapDragStart = h.clock.monotonicMs
            h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id2, text: "panel-2"))
            for _ in 1...5 {
                h.clock.advance(180)
                h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
                h.engine.tick()
            }
            h.clock.advance((tCapDragStart + 1_000) - h.clock.monotonicMs)
            h.env.surfaceLaunchOutcome = .deferredReaping
            let tReap = h.clock.monotonicMs
            h.engine.tick()
            if let fastAtCap = h.engine.outstanding {
                h.engine.complete(h.focusedFastResult(ticket: fastAtCap, identity: id2, text: "panel-2"))
            }
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tReap + 25)
            h.clock.advance(5)
            h.engine.inputActivity(InputActivitySample(application: app, category: .dragSample, callbackTimeMs: h.clock.unixMs))
            h.engine.inputActivity(InputActivitySample(application: app, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tReap + 25,
                           "pointerRelease at deferral cap must never rewind .deferredReaping +25ms cushion")
            h.env.surfaceLaunchOutcome = .launched
            h.clock.advance(20); h.engine.tick()
            XCTAssertNotNil(h.engine.outstandingSurfaceTicket)
            if let launchedSurf = h.engine.outstandingSurfaceTicket {
                h.engine.completeSurface(h.surfaceResponse(ticket: launchedSurf, text: "panel-2-after-reap"))
            }
        }

        // Subcase 3: In-flight SurfaceReadWorker landing mid-scroll drops pure geometry shift
        // while admitting a semantic text change immediately.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)

            func surfaceWithBounds(ticket: SurfaceReadTicket, y: Double, text: String) -> SurfaceReadResponse {
                let now = h.clock.unixMs
                let node = SurfaceNodeRead(
                    id: ticket.anchor.sessionIdentity.nodeId,
                    role: "text",
                    text: text,
                    observedAtMs: now,
                    bounds: SurfaceBounds(x: 10, y: y, width: 300, height: 24),
                    boundsObservedAtMs: now,
                    axRole: "AXStaticText",
                    focused: true
                )
                let snap = SurfaceBaseline().snapshot(
                    surfaceId: ticket.anchor.sessionIdentity.surfaceId,
                    scope: "window",
                    nodes: [node],
                    complete: false,
                    matchingKnown: true,
                    truncated: true,
                    missingReasons: ["tree-output-budget"],
                    geometry: SurfaceGeometry(windowSize: .init(width: 800, height: 600), observedAtMs: now)
                )
                return SurfaceReadResponse(
                    token: ticket.token,
                    application: ticket.anchor.application,
                    sessionIdentity: ticket.anchor.sessionIdentity,
                    surface: snap,
                    captureStartMs: now,
                    captureEndMs: now
                )
            }

            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "chat"))
            h.engine.completeSurface(surfaceWithBounds(ticket: h.env.launchedSurfaces.last!, y: 583, text: "msg-1"))
            XCTAssertEqual(h.surfaceFrames.count, 1)

            // Launch next Pipe B, then start scrolling while Pipe B is in flight -> pure bounds shift is skipped!
            h.clock.advance(1_000); h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "chat"))
            let inflight = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            h.clock.advance(20)
            h.engine.inputActivity(InputActivitySample(application: app, category: .scrollSample, callbackTimeMs: h.clock.unixMs))
            h.engine.completeSurface(surfaceWithBounds(ticket: inflight, y: 297, text: "msg-1"))
            XCTAssertEqual(h.surfaceFrames.count, 1, "Mid-scroll pure geometry shift must be suppressed")

            // After scroll stops and Pipe B runs again, a settled pure-geometry shift emits once.
            h.clock.advance(1_000); h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "chat"))
            let settled = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            h.engine.completeSurface(surfaceWithBounds(ticket: settled, y: 297, text: "msg-1"))
            XCTAssertEqual(h.surfaceFrames.count, 2, "Post-scroll settled geometry shift must emit once")
        }

        // Subcase 4: Dual-worker unattended backoff (Termius overnight pattern):
        // - continuous Pipe B surface.snapshot emissions preserve 8s backoff;
        // - in-flight background workerDirty() with inputText=true does not poison backoff;
        // - idle background workerDirty() probes once, sees empty inputRecords, then ignores floods;
        // - quiet unattended editor 1-shot workerDirty() with real inputRecords wakes & exits unattended mode;
        // - Pipe B privateWindowBlocked during 8s backoff clamps nextRead to 1s (reconciliationSpacing);
        // - reportBackpressure(), menuAction, and pointerRelease wake immediately out of 8s backoff.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, menuActions: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)

            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "out-0"))

            // Advance past 60s unattended while renewing lease via heartbeat.
            for _ in 0..<3 {
                h.clock.advance(21_000)
                h.control("heartbeat", lease: 30_000)
            }
            h.engine.tick()
            // Background workerDirty() arriving while Pipe A is IN FLIGHT must NOT poison 8s backoff.
            h.engine.workerDirty()
            let t63 = h.clock.monotonicMs
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term"))
            let surf63 = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            // Background surface emits new terminal line while unattended -> must NOT pull 8s nextRead back to 1s!
            h.clock.advance(20)
            h.engine.completeSurface(h.surfaceResponse(ticket: surf63, text: "out-63s"))
            XCTAssertEqual(h.surfaceFrames.count, 2)
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, t63 + 8_000,
                           "Background surface emission + in-flight workerDirty while unattended must preserve 8s backoff")

            // 1st idle workerDirty() runs one probe read (10ms); empty inputRecords returns to 8s backoff,
            // and subsequent background workerDirty() floods are ignored!
            h.clock.advance(100)
            let tProbeTrigger = h.clock.monotonicMs
            h.engine.workerDirty()
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tProbeTrigger + 10, "First unattended workerDirty runs 1-shot probe")
            h.clock.advance(10); h.engine.tick()
            let tProbeComplete = h.clock.monotonicMs
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term"))
            let probeSurf = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            h.engine.completeSurface(h.surfaceResponse(ticket: probeSurf, text: "out-probe"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tProbeComplete + 8_000)

            // Repeated background workerDirty() floods after 1-shot probe must NOT defeat 8s backoff!
            for _ in 0..<5 {
                h.clock.advance(50)
                h.engine.workerDirty()
                h.engine.tick()
                XCTAssertNil(h.engine.outstanding, "Repeated background workerDirty floods must not break 8s unattended backoff")
                XCTAssertEqual(h.engine.nextWakeDeadlineMs, tProbeComplete + 8_000)
            }

            // User clicks during 8s wait -> wakes immediately!
            let launchesBeforeClick = h.env.launched.count
            h.clock.advance(1_000)
            h.engine.inputActivity(InputActivitySample(application: app, category: .pointerRelease, callbackTimeMs: h.clock.unixMs))
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, launchesBeforeClick + 1, "User click during dual-worker 8s backoff must wake immediately")
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "out-after-click"))

            // Quiet unattended editor: 1-shot workerDirty() returning real inputRecords immediately exits unattended mode!
            for _ in 0..<3 {
                h.clock.advance(21_000)
                h.control("heartbeat", lease: 30_000)
            }
            h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "out-quiet"))
            h.clock.advance(100)
            h.engine.workerDirty()
            h.clock.advance(10); h.engine.tick()
            let keystroke = h.inputRecord(identity: id1, text: "hi", timeMs: h.clock.unixMs)
            let tTyped = h.clock.monotonicMs
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term hi", inputRecords: [keystroke]))
            // Real input.text exited unattended mode -> nextRead is 1s, NOT 8s (and surface deferred 300ms for typing).
            h.clock.advance(300); h.engine.tick()
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "term hi"))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tTyped + 1_000,
                           "Real inputRecords on unattended 1-shot probe must restore 1s cadence")

            // Pipe B privateWindowBlocked during 8s unattended backoff clamps nextRead to 1s (reconciliationSpacing).
            for _ in 0..<3 {
                h.clock.advance(21_000)
                h.control("heartbeat", lease: 30_000)
            }
            h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "term hi"))
            let surfPrivate = try XCTUnwrap(h.engine.outstandingSurfaceTicket)
            h.clock.advance(20)
            let tPrivate = h.clock.monotonicMs
            h.engine.completeSurface(SurfaceReadResponse(
                token: surfPrivate.token,
                application: surfPrivate.anchor.application,
                sessionIdentity: id1,
                privateWindowBlocked: true,
                reason: "policy-boundary",
                diagnostic: ReadDiagnostic(code: .browserExcluded),
                captureStartMs: h.clock.unixMs,
                captureEndMs: h.clock.unixMs
            ))
            XCTAssertEqual(h.engine.nextWakeDeadlineMs, tPrivate + 1_000,
                           "Pipe B privateWindowBlocked during 8s unattended backoff must clamp nextRead to 1s")
        }

        // Subcase 5: menuAction during 8s unattended backoff wakes even when emit() triggers reportBackpressure(),
        // and menuAction with synchronous stop() inside emit() cleanly leaves engine stopped.
        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, menuActions: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "m"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "m"))
            for _ in 0..<3 {
                h.clock.advance(21_000)
                h.control("heartbeat", lease: 30_000)
            }
            h.engine.tick()
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "m"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "m2"))
            let launchesBeforeMenu = h.env.launched.count
            h.clock.advance(1_500)
            let origEmit = h.engine.emit
            var firedBP = false
            h.engine.emit = { frame in
                origEmit(frame)
                if !firedBP, frame["payload"]?["kind"] == .string("menu.action") {
                    firedBP = true
                    h.engine.reportBackpressure()
                }
            }
            let st = h.engine.stamp
            h.engine.menuAction(MenuActionRecord(
                application: app,
                path: ["File", "Save"],
                truncated: false,
                observedAtMs: h.clock.unixMs,
                privateState: "normal",
                captureEpoch: Int64(st["captureEpoch"]?.numberValue ?? 1),
                foregroundGeneration: Int64(st["foregroundGeneration"]?.numberValue ?? 1),
                focusGeneration: Int64(st["focusGeneration"]?.numberValue ?? 1),
                policyRevision: Int64(st["policyRevision"]?.numberValue ?? 1),
                fieldSecurity: "strict"
            ))
            h.engine.emit = origEmit
            XCTAssertTrue(firedBP)
            h.engine.tick()
            XCTAssertEqual(h.env.launched.count, launchesBeforeMenu + 1,
                           "menuAction with synchronous reportBackpressure() inside emit() must still wake 8s backoff immediately")
        }

        do {
            let h = DualWorkerHarness()
            h.start(scope: "window", inputText: true, inputActivity: true, menuActions: true, sampleIntervalMs: 1_000)
            let app = h.app()
            let id1 = h.identity(1)
            h.engine.complete(h.focusedFastResult(ticket: h.env.launched.last!, identity: id1, text: "m"))
            h.engine.completeSurface(h.surfaceResponse(ticket: h.env.launchedSurfaces.last!, text: "m"))
            let origEmit = h.engine.emit
            var stoppedInEmit = false
            h.engine.emit = { frame in
                origEmit(frame)
                if !stoppedInEmit, frame["payload"]?["kind"] == .string("menu.action") {
                    stoppedInEmit = true
                    h.engine.stop("stdout-backpressure")
                }
            }
            let st = h.engine.stamp
            h.engine.menuAction(MenuActionRecord(
                application: app,
                path: ["File", "Quit"],
                truncated: false,
                observedAtMs: h.clock.unixMs,
                privateState: "normal",
                captureEpoch: Int64(st["captureEpoch"]?.numberValue ?? 1),
                foregroundGeneration: Int64(st["foregroundGeneration"]?.numberValue ?? 1),
                focusGeneration: Int64(st["focusGeneration"]?.numberValue ?? 1),
                policyRevision: Int64(st["policyRevision"]?.numberValue ?? 1),
                fieldSecurity: "strict"
            ))
            h.engine.emit = origEmit
            XCTAssertTrue(stoppedInEmit)
            XCTAssertEqual(h.engine.lifecycle, .stopped)
            XCTAssertTrue(h.engine.shouldExit)
            XCTAssertNil(h.engine.nextWakeDeadlineMs)
            let framesAfterStop = h.frames.count
            h.engine.tick()
            XCTAssertEqual(h.frames.count, framesAfterStop, "Stopped engine after sync stop() inside menuAction emit() must remain inert")
        }
    }
}
