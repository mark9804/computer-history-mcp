import Foundation
import HistoryContract

/// Serial, platform-free control state machine. The executable calls it only on
/// its control run loop; potentially blocking AX calls live in a killable child.
public final class CollectorEngine {
    public let ownerId: String
    public let instanceId: String
    public let deviceId: String
    public let fixture: Bool
    public private(set) var policyRevision: Int64 = 0
    public private(set) var captureEpoch: Int64 = 0
    public private(set) var foregroundGeneration: Int64 = 0
    public private(set) var focusGeneration: Int64 = 0
    public private(set) var outstanding: ReadTicket?
    public private(set) var desktop: DesktopStatus = .unknown
    public var emit: (JSONValue) -> Void = { _ in }
    public var discardQueuedObservations: () -> Void = {}

    private let environment: CollectorEnvironment
    private let clock: CollectorClock
    private let osSessionId: String
    private let desktopId: String

    private(set) var lifecycle: EngineLifecycle = .unconfigured
    private var policy: CapturePolicy?
    private var hasStarted = false
    private var leaseUntil: Int64
    private var seq: Int64 = 0
    private var snapshotSerial: Int64 = 0
    private var debugRequestSerial: Int64 = 0
    private var target: WireTarget = .unresolved(reason: "not-observed")

    private var recoveryController = ReadRecoveryController()
    private var deduplicator = SnapshotDeduplicator()
    private var readOnlyAXEnablement = false

    private var nextRead: Int64?
    private var pendingHint: SourceHint?
    private var lastRead: Int64?
    private var inputAccumulator = InputActivityAccumulator()
    private var inputListenerActive = false
    private var privateWindowActivitySuppressed = false
    private var browserExcludedReportedEpoch: Int64? = nil
    private var observedApplication: ApplicationIdentity?
    private var workerIdentity: WorkerSurfaceIdentity?
    private var dirtySince: Int64?
    private var nextReadFastOnly = false
    private var pendingSubmitFastRead = false
    private var menuTrackingUntilMs: Int64?
    private var captureDiagnostics: JSONValue?
    private var inputSessionEstablished = false
    private var retiringTicket: ReadTicket?
    private var secureInputTimeoutReapStartedMs: Int64?
    private var pendingSecureInputTimeoutGap = false
    private struct PendingSurfaceRead {
        let ticket: SurfaceReadTicket
        let inputContentVersion: UInt64
    }

    private static let typingSurfaceDeferralMs: Int64 = 300
    private static let motionSurfaceDeferralMs: Int64 = 280
    private static let discreteInteractionSettleMs: Int64 = 100
    private static let unattendedThresholdMs: Int64 = 20_000
    private static let unattendedStep2Ms: Int64 = 40_000
    private static let unattendedStep3Ms: Int64 = 60_000
    private static let maxUnattendedReconcileSpacingMs: Int64 = 8_000

    private var unchangedReconcileStreak = 0
    private var reconcileBackedOff = false
    private var lastUserInteractionMs: Int64?
    private var unattendedDirtyProbeUsed = false
    private var backpressureDuringComplete = false
    private var inputActivitySinceReadLaunch = false
    private var outstandingSurface: PendingSurfaceRead?
    private var pendingSurfaceAnchor: SurfaceReadAnchor?
    private var pendingSurfaceAllowDeferral = false
    private var surfaceLaunchDueMs: Int64?
    private var surfaceDeferredSinceMs: Int64?
    private var surfaceReapBackoffUntilMs: Int64 = 0
    private var typingQuietUntilMs: Int64 = 0
    private var motionQuietUntilMs: Int64 = 0
    private var discreteSettleUntilMs: Int64 = 0
    private var pendingUnfocusedAnchor: SurfaceReadAnchor?
    private var inputContentVersion: UInt64 = 0
    private var lastEmittedEvidenceEndMs: Int64 = 0
    private var surfaceDriftSessionId: WorkerSurfaceIdentity?
    private var surfaceDriftRealignCount = 0
    private var lastSurfaceChanged = false
    private var currentFocusAbsent = false
    private var backwardReadRealignUsed = false

    private var usesDualSurfaceWorker: Bool {
        !fixture && policy?.usesDualSurfaceWorker == true && environment.supportsDualSurfaceWorker
    }

    public var outstandingSurfaceTicket: SurfaceReadTicket? { outstandingSurface?.ticket }

    public var state: String { lifecycle.wireState }
    public var shouldExit: Bool { lifecycle.isStopped }

    public init(
        ownerId: String,
        instanceId: String,
        deviceId: String,
        osSessionId: String,
        desktopId: String,
        fixture: Bool,
        environment: CollectorEnvironment,
        clock: CollectorClock,
        validator: ContractValidator? = nil
    ) {
        self.ownerId = ownerId; self.instanceId = instanceId; self.deviceId = deviceId
        self.osSessionId = osSessionId; self.desktopId = desktopId; self.fixture = fixture
        self.environment = environment; self.clock = clock
        self.leaseUntil = clock.monotonicMs + 30_000
        _ = validator
    }

    private var currentStamp: CaptureStamp {
        CaptureStamp(
            captureEpoch: captureEpoch,
            foregroundGeneration: foregroundGeneration,
            focusGeneration: focusGeneration,
            policyRevision: policyRevision
        )
    }

    public var stamp: JSONValue { currentStamp.json }

    /// Next monotonic millisecond deadline at which `tick()` has work due
    /// (lease expiry, read timeout, recovery backoff, input flush, menu tracking
    /// cap, or scheduled next read). Returns `nil` once stopped.
    public var nextWakeDeadlineMs: Int64? {
        guard !shouldExit else { return nil }
        var next = leaseUntil
        func consider(_ deadline: Int64) {
            if deadline < next { next = deadline }
        }
        if let recovery = lifecycle.readRecovery {
            if recovery.reaped {
                consider(recovery.due)
            } else {
                // Retry waitpid every 25ms while awaiting child exit, bounded by the 1s reap cutoff.
                consider(min(recovery.reapStarted + ReadRecoveryController.reapTimeoutMs, clock.monotonicMs + 25))
            }
        }
        if lifecycle.isSecureInputPaused, let started = secureInputTimeoutReapStartedMs {
            consider(min(started + ReadRecoveryController.reapTimeoutMs, clock.monotonicMs + 25))
        }
        if let ticket = outstanding {
            consider(ticket.deadlineMonotonicMs)
        }
        if let surface = outstandingSurface {
            consider(surface.ticket.deadlineMonotonicMs)
        }
        if let pendingBucket = inputAccumulator.pending {
            let remainingUnixMs = max(1, pendingBucket.intervalEndMs - clock.unixMs)
            consider(clock.monotonicMs + remainingUnixMs)
        }
        if let menuUntil = menuTrackingUntilMs {
            consider(menuUntil)
        }
        if lifecycle.isRunning, desktop == .unlocked,
           outstanding == nil, menuTrackingUntilMs == nil, let due = nextRead,
           policy?.enabled == true, environment.readyForRead() {
            consider(due)
        }
        if lifecycle.isRunning, desktop == .unlocked,
           outstandingSurface == nil, menuTrackingUntilMs == nil,
           pendingSurfaceAnchor != nil, let due = surfaceLaunchDueMs,
           policy?.enabled == true, environment.readyForSurfaceRead() {
            consider(due)
        }
        return next
    }

    public static func helloMessage(instanceId: String, fixture: Bool) -> JSONValue {
        WireEnvelopeBuilder.helloMessage(instanceId: instanceId, fixture: fixture)
    }

    public func hello() {
        emit(Self.helloMessage(instanceId: instanceId, fixture: fixture))
    }

    public func failure(_ code: String, requestId: String = "invalid") {
        emit(WireEnvelopeBuilder.errorMessage(requestId: requestId, code: code))
    }

    private func stateMessage(_ requestId: String, _ reason: String) {
        var effective = reason
        if case .paused(let mode) = lifecycle {
            switch mode {
            case .secureInput:
                effective = "secure-input-suppressed"
            case .latched(let primary), .transientDesktop(let primary), .readRecovery(_, let primary):
                let isPrimary = primary == nil
                if isPrimary { lifecycle = .paused(mode.withPrimaryReason(reason)) }
                effective = primary ?? reason
                if requestId != "heartbeat", reason != "heartbeat" {
                    CollectorDebugTrace.record("collector-pause", flags: ["primary": isPrimary], strings: ["reason": reason])
                }
            }
        }
        emit(WireEnvelopeBuilder.stateMessage(
            requestId: requestId,
            instanceId: instanceId,
            state: state,
            stamp: currentStamp,
            reason: effective,
            captureDiagnostics: captureDiagnostics
        ))
    }

    public func receive(_ message: JSONValue) {
        guard !shouldExit else { return }
        if clock.monotonicMs >= leaseUntil { stop("lease-expired", requestId: "lease"); return }
        let request = message["requestId"]?.stringValue ?? "invalid"
        guard let type = message["type"]?.stringValue, type == "configure" || type == "control" else {
            failure(message["type"] == .string("action.request") ? "unsupported" : "invalid-message", requestId: request); return
        }
        guard message["ownerId"] == .string(ownerId), message["instanceId"] == .string(instanceId) else {
            failure("permission-denied", requestId: request); return
        }
        guard let revisionValue = message["policyRevision"]?.numberValue else {
            failure("invalid-message", requestId: request); return
        }
        let revision = Int64(revisionValue)
        if type == "configure" {
            guard revision > policyRevision, let p = message["policy"], let parsed = try? CapturePolicy(p) else {
                failure("stale", requestId: request); return
            }
            guard parsed.hasValidTextSettings else { failure("invalid-message", requestId: request); return }
            cancelReadRecovery("policy")
            boundary("policy-boundary")
            lastUserInteractionMs = nil
            unattendedDirtyProbeUsed = false
            environment.endMonitoring(); desktop = .unknown
            policyRevision = revision; policy = parsed; hasStarted = false
            environment.configurePolicy(parsed)
            lifecycle = .ready
            emit(WireEnvelopeBuilder.configuredMessage(requestId: request, ownerId: ownerId, instanceId: instanceId, policyRevision: policyRevision))
            stateMessage(request, parsed.enabled ? "configured" : "policy-disabled")
            return
        }
        guard policy != nil, revision == policyRevision else { failure("stale", requestId: request); return }
        guard let command = message["command"]?.stringValue, let duration = message["leaseDurationMs"]?.numberValue,
              duration >= 1, duration <= 30_000 else { failure("invalid-message", requestId: request); return }
        leaseUntil = clock.monotonicMs + Int64(duration)
        switch command {
        case "start", "resume":
            guard policy?.enabled == true else { failure("permission-denied", requestId: request); return }
            // Repeated start must never clear an explicit user pause or pending recovery. Only resume can.
            if command == "start", let mode = lifecycle.pauseMode, mode.blocksStart {
                stateMessage(request, "user-paused"); return
            }
            cancelReadRecovery("owner")
            inputSessionEstablished = false
            readOnlyAXEnablement = false
            hasStarted = true
            boundary("not-observed")
            guard environment.readyForRead() else {
                lifecycle = .paused(.latched(primaryReason: nil))
                stateMessage(request, "worker-exit-unconfirmed"); return
            }
            let status = environment.beginMonitoring()
            desktop = status.desktop
            if status.accessibility, environment.secureInputBlocked {
                lifecycle = .running
                secureInputDetected(request); return
            }
            guard desktop == .unlocked, status.accessibility else {
                lifecycle = .paused(.latched(primaryReason: nil))
                let isPermissionDenied =
                    !status.accessibility && (desktop == .unlocked || environment.desktopReason == "secure-input-indicated")
                stateMessage(request, isPermissionDenied ? "permission-denied" : environment.desktopReason); return
            }
            if let policy, policy.inputActivity == true {
                guard environment.beginInputActivity(policy: policy) else {
                    let reason = environment.inputActivityReason
                    if reason == "secure-input-active" {
                        lifecycle = .running
                        secureInputDetected(request); return
                    }
                    environment.endInputActivity()
                    lifecycle = .paused(.latched(primaryReason: nil))
                    if reason == "permission-denied" ||
                       (reason == "desktop-unavailable" && environment.desktopReason == "secure-input-indicated") {
                        stateMessage(request, "permission-denied"); return
                    }
                    if reason == "desktop-unavailable" {
                        desktop = environment.desktopReason == "screen-locked" ? .locked : .unknown
                        stateMessage(request, environment.desktopReason); return
                    }
                    stateMessage(request, reason); return
                }
                inputListenerActive = true
            }
            noteUserInteraction()
            lifecycle = .running; schedule(); stateMessage(request, "started")
        case "pause":
            cancelReadRecovery("owner")
            // Owner pause intentionally replaces any previous pause cause.
            lifecycle = .paused(.latched(primaryReason: nil))
            boundary("policy-boundary")
            stateMessage(request, "user-paused")
        case "stop": stop("stopped", requestId: request)
        case "heartbeat": stateMessage(request, "heartbeat")
        default: failure("invalid-message", requestId: request)
        }
    }

    @discardableResult
    private func boundary(
        _ unresolved: String,
        endInput: Bool = true,
        retireInput: Bool = false,
        aborting ticket: ReadTicket? = nil,
        preservePrivateWindowSuppression: Bool = false
    ) -> ReadTimeoutCleanup {
        deduplicator.clearUnavailable()
        // Gate closes before cancellation; no partial activity bucket is flushed.
        if endInput { inputListenerActive = false; environment.endInputActivity() }
        clearInputActivity()
        if !preservePrivateWindowSuppression { privateWindowActivitySuppressed = false }
        browserExcludedReportedEpoch = nil
        observedApplication = nil
        if retireInput {
            if retiringTicket == nil { retiringTicket = outstanding }
        } else {
            retiringTicket = nil
        }
        nextRead = nil; pendingHint = nil; outstanding = nil; workerIdentity = nil; dirtySince = nil; captureDiagnostics = nil
        nextReadFastOnly = false; pendingSubmitFastRead = false; menuTrackingUntilMs = nil
        secureInputTimeoutReapStartedMs = nil; pendingSecureInputTimeoutGap = false
        unchangedReconcileStreak = 0; reconcileBackedOff = false; inputActivitySinceReadLaunch = false
        unattendedDirtyProbeUsed = false; backpressureDuringComplete = false
        clearSurfaceState(cancelWorker: true)
        deduplicator.clearSnapshots()
        captureEpoch += 1; focusGeneration += 1
        target = .unresolved(reason: unresolved)
        discardQueuedObservations()
        if let ticket {
            let abortStart = clock.monotonicMs
            if case .paused(let mode) = lifecycle, lifecycle.readRecovery != nil {
                lifecycle = .paused(mode.updatingRecovery { $0.reapStarted = abortStart })
            }
            return environment.abortTimedOutRead(ticket)
        }
        if retireInput { environment.retireRead() } else { environment.cancelRead() }
        return .ineligible
    }

    public func clearInputActivity() {
        inputAccumulator.clear(); environment.clearInputActivity()
    }

    /// Called when the native tap is disabled by the OS or listening permission is lost.
    /// No poll, focus event or unlock may silently create another listener.
    public func inputActivityUnavailable(_ reason: String) {
        guard hasStarted, policy?.inputActivity == true, !shouldExit else { return }
        let fixed = ["input-monitoring-required", "input-monitoring-unavailable", "input-monitoring-disabled"].contains(reason)
            ? reason : "input-monitoring-unavailable"
        let preservedPrimary: String?
        if case .paused(.latched(let primary)) = lifecycle {
            preservedPrimary = primary
        } else {
            preservedPrimary = nil
        }
        cancelReadRecovery(fixed == "input-monitoring-required" ? "input-permission" : "input-listener")
        lifecycle = .paused(.latched(primaryReason: preservedPrimary))
        boundary("policy-boundary")
        stateMessage("input", fixed)
    }

    public func stop(_ reason: String, requestId: String = "owner") {
        guard !shouldExit else { return }
        cancelReadRecovery(reason == "lease-expired" ? "lease" : "owner")
        boundary("policy-boundary"); lastUserInteractionMs = nil; unattendedDirtyProbeUsed = false; environment.endMonitoring(); desktop = .unknown
        lifecycle = .stopped; stateMessage(requestId, reason)
    }

    /// A known privacy interval, not a listener failure or an owner pause. Tear
    /// down the daemon's coarse input monitor (`endInput: true`) so no CGEventTap
    /// stays active during Secure Input, while every potentially input-bearing
    /// worker still completes its original healthy ACK/reap.
    public func secureInputDetected(_ requestId: String = "secure-input") {
        if lifecycle.readRecovery != nil {
            interruptReadRecovery("secure-input", requestId: "desktop", reason: "secure-input-active"); return
        }
        guard hasStarted, policy?.enabled == true, lifecycle.isRunning else { return }
        lifecycle = .paused(.secureInput)
        boundary("policy-boundary", endInput: true, retireInput: inputSessionEstablished && policy?.inputText == true)
        CollectorDebugTrace.record("collector-secure-input", flags: ["blocked": true])
        stateMessage(requestId, "secure-input-suppressed")
    }

    public func desktopChanged(_ newStatus: DesktopStatus, accessibility: Bool) {
        guard hasStarted, policy?.enabled == true, !shouldExit else { return }
        let changed = desktop != newStatus
        desktop = newStatus

        if lifecycle.readRecovery != nil {
            // In recovery a second boundary is not part of the original read
            // failure. End the retry; do not fall through to Secure Input resume.
            if environment.secureInputBlocked && accessibility {
                interruptReadRecovery("secure-input", requestId: "desktop", reason: "secure-input-active")
            } else if newStatus != .unlocked || !accessibility {
                interruptReadRecovery(newStatus == .unlocked ? "accessibility" : "desktop", requestId: "desktop",
                    reason: newStatus == .unlocked ? "permission-denied" : environment.desktopReason)
            } else if !environment.inputMonitoringGranted() {
                interruptReadRecovery("input-permission", requestId: "input", reason: "input-monitoring-required")
            }
            return
        }

        if (lifecycle.isSecureInputPaused || (lifecycle.isTransientDesktopPaused && newStatus == .unlocked && accessibility)),
           (policy?.inputActivity == true || policy?.inputText == true),
           !environment.inputMonitoringGranted() {
            lifecycle = .paused(.latched(primaryReason: nil))
            boundary("policy-boundary")
            stateMessage("input", "input-monitoring-required"); return
        }
        if environment.secureInputBlocked && accessibility {
            if !lifecycle.isTransientDesktopPaused {
                secureInputDetected()
            }
            return
        }
        if lifecycle.isSecureInputPaused, secureInputTimeoutReapStartedMs != nil, newStatus == .unlocked, accessibility {
            if !resolveSecureInputTimeoutReap() { return }
        }
        if lifecycle.isSecureInputPaused && !environment.readyForRead(), newStatus == .unlocked, accessibility { return }

        if newStatus != .unlocked || !accessibility {
            let isPermissionLoss = !accessibility && (newStatus == .unlocked || environment.desktopReason == "secure-input-indicated")
            let wasSecure = lifecycle.isSecureInputPaused
            let wasTransientDesktop = lifecycle.isTransientDesktopPaused
            let wasRunning = lifecycle.isRunning
            let workerPendingCleanup = !environment.readyForRead() || secureInputTimeoutReapStartedMs != nil
            if isPermissionLoss || workerPendingCleanup {
                let latchedReason = isPermissionLoss ? "permission-denied" : "worker-exit-unconfirmed"
                if wasSecure || wasTransientDesktop || wasRunning {
                    lifecycle = .paused(.latched(primaryReason: nil))
                    boundary("desktop-unavailable")
                    stateMessage("desktop", latchedReason)
                } else if changed {
                    boundary("desktop-unavailable")
                    stateMessage("desktop", latchedReason)
                }
            } else {
                let upgradeLockReason = wasTransientDesktop && newStatus == .locked && lifecycle.pauseMode?.primaryReason == "desktop-lock-transition"
                let preserveTimeoutGap = (wasSecure || wasTransientDesktop) && pendingSecureInputTimeoutGap
                if wasSecure || wasRunning || upgradeLockReason {
                    lifecycle = .paused(.transientDesktop(primaryReason: nil))
                }
                if wasSecure || changed || wasRunning || upgradeLockReason {
                    boundary("desktop-unavailable")
                    if preserveTimeoutGap {
                        pendingSecureInputTimeoutGap = true
                    }
                    stateMessage("desktop", environment.desktopReason)
                }
            }
        } else if lifecycle.isTransientDesktopPaused && !environment.readyForRead() {
            lifecycle = .paused(.latched(primaryReason: nil))
            boundary("policy-boundary")
            stateMessage("desktop", "worker-exit-unconfirmed")
        } else if (lifecycle.isSecureInputPaused || lifecycle.isTransientDesktopPaused) && clock.monotonicMs < leaseUntil && environment.readyForRead() {
            let resumingSecureInput = lifecycle.isSecureInputPaused
            if let policy, policy.inputActivity == true, !inputListenerActive {
                guard environment.beginInputActivity(policy: policy) else {
                    guard !shouldExit, (resumingSecureInput ? lifecycle.isSecureInputPaused : lifecycle.isTransientDesktopPaused) else { return }
                    guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }
                    let reason = environment.inputActivityReason
                    if reason == "secure-input-active" { return }
                    if reason == "permission-denied" ||
                       (reason == "desktop-unavailable" && environment.desktopReason == "secure-input-indicated") {
                        lifecycle = .paused(.latched(primaryReason: nil))
                        boundary("desktop-unavailable")
                        stateMessage("desktop", "permission-denied")
                        return
                    }
                    if reason == "desktop-unavailable" {
                        desktop = environment.desktopReason == "screen-locked" ? .locked : .unknown
                        let upgradeLockReason = !resumingSecureInput && desktop == .locked && lifecycle.pauseMode?.primaryReason == "desktop-lock-transition"
                        let preservedPrimary = (resumingSecureInput || upgradeLockReason) ? nil : lifecycle.pauseMode?.primaryReason
                        let preserveTimeoutGap = pendingSecureInputTimeoutGap
                        lifecycle = .paused(.transientDesktop(primaryReason: preservedPrimary))
                        boundary("desktop-unavailable")
                        if preserveTimeoutGap {
                            pendingSecureInputTimeoutGap = true
                        }
                        if resumingSecureInput || upgradeLockReason {
                            stateMessage("desktop", environment.desktopReason)
                        }
                        return
                    }
                    inputActivityUnavailable(reason)
                    return
                }
                guard !shouldExit, (resumingSecureInput ? lifecycle.isSecureInputPaused : lifecycle.isTransientDesktopPaused) else {
                    environment.endInputActivity()
                    return
                }
                guard clock.monotonicMs < leaseUntil else {
                    environment.endInputActivity()
                    stop("lease-expired", requestId: "lease")
                    return
                }
                inputListenerActive = true
            }
            let emitTimeoutGap = pendingSecureInputTimeoutGap
            // Retire/cancel completed before this fresh result; drop all pre-boundary
            // buckets, dedup baselines and timestamp fences before the new read.
            boundary("not-observed", endInput: false)
            inputSessionEstablished = false
            noteUserInteraction()
            lifecycle = .running; schedule()
            if resumingSecureInput {
                stateMessage("secure-input", "secure-input-cleared")
                if emitTimeoutGap {
                    gap("timeout", diagnostic: ReadDiagnostic(code: .readDeadline))
                }
                CollectorDebugTrace.record("collector-secure-input", flags: ["blocked": false])
            } else {
                stateMessage("desktop", "desktop-unlocked")
                if emitTimeoutGap {
                    gap("timeout", diagnostic: ReadDiagnostic(code: .readDeadline))
                }
                CollectorDebugTrace.record("collector-desktop-unlocked")
            }
        }
    }

    private static let canonicalInputSessionFailures: Set<String> = [
        "input-monitoring-required",
        "input-monitoring-disabled",
        "input-monitoring-unavailable",
        "input-session-boundary-requires-resume",
        WorkerRetirement.Failure.ackFailed.rawValue,
        WorkerRetirement.Failure.exitUnconfirmed.rawValue,
    ]

    public func inputSessionUnavailable(_ reason: String = "input-monitoring-unavailable") {
        guard (lifecycle.isRunning || lifecycle.isSecureInputPaused || lifecycle.readRecovery != nil),
              policy?.inputText == true else { return }
        let fixed = Self.canonicalInputSessionFailures.contains(reason) ? reason : "input-monitoring-unavailable"
        cancelReadRecovery(fixed == "input-monitoring-required" ? "input-permission" : "input-listener")
        lifecycle = .paused(.latched(primaryReason: nil))
        boundary("policy-boundary")
        stateMessage("input", fixed)
    }

    public func excludedApplicationEvent() {
        guard lifecycle.isRunning else { return }
        noteUserInteraction()
        boundary("policy-boundary", endInput: false, retireInput: inputSessionEstablished && policy?.inputText == true)
        foregroundGeneration += 1; schedule()
    }

    public func applicationEvent(_ hint: SourceHint) {
        guard lifecycle.isRunning, desktop == .unlocked else { return }
        noteUserInteraction()
        boundary("focus-unavailable", endInput: false, retireInput: inputSessionEstablished && policy?.inputText == true)
        foregroundGeneration += 1
        guard let policy, ApplicationPolicy.allows(hint.application.applicationId, policy: policy),
              BrowserGate.allows(hint.application.applicationId, policy: policy) else { schedule(); return }
        observedApplication = hint.application
        pendingHint = hint
        observation(WireEnvelopeBuilder.contextChangedPayload(reason: "application"), eventTime: hint.eventTimeMs)
        schedule()
    }

    public func inputActivity(_ sample: InputActivitySample) {
        guard lifecycle.isRunning, desktop == .unlocked, inputListenerActive,
              clock.monotonicMs < leaseUntil, let policy, policy.enabled, policy.inputActivity == true,
              ApplicationPolicy.allows(sample.application.applicationId, policy: policy),
              BrowserGate.allows(sample.application.applicationId, policy: policy), sample.callbackTimeMs >= 0,
              sample.callbackTimeMs <= clock.unixMs, clock.unixMs - sample.callbackTimeMs <= 200 else {
            clearInputActivity(); return
        }
        if let known = observedApplication, known != sample.application {
            // Detect an activation missed by NSWorkspace without reattributing old samples.
            applicationEvent(SourceHint(application: sample.application, eventTimeMs: sample.callbackTimeMs))
            return // The event predates the new boundary's native timestamp fence.
        }
        guard !privateWindowActivitySuppressed else {
            clearInputActivity(); return
        }
        deduplicator.clearUnavailable() // An admitted event is not an idle polling repetition.
        let now = clock.monotonicMs
        noteUserInteraction(now: now)
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
        switch sample.category {
        case .scrollSample, .dragSample:
            noteMotionActivity(now: now)
        case .pointerRelease, .shortcutPress:
            noteDiscreteInteraction(now: now)
        }
        observedApplication = sample.application
        flushInputActivity()
        guard lifecycle.isRunning, inputListenerActive, !privateWindowActivitySuppressed,
              sample.callbackTimeMs <= clock.unixMs, clock.unixMs - sample.callbackTimeMs <= 200 else {
            clearInputActivity(); return
        }
        inputAccumulator.add(sample, stamp: InputActivityStamp(captureEpoch: captureEpoch,
            foregroundGeneration: foregroundGeneration, focusGeneration: focusGeneration, policyRevision: policyRevision))
    }

    private func flushInputActivity() {
        guard let bucket = inputAccumulator.takeCompleted(nowMs: clock.unixMs) else { return }
        guard lifecycle.isRunning, desktop == .unlocked, inputListenerActive, !privateWindowActivitySuppressed,
              clock.monotonicMs < leaseUntil, let policy, policy.enabled, policy.inputActivity == true,
              bucket.stamp.captureEpoch == captureEpoch, bucket.stamp.policyRevision == policyRevision,
              bucket.application == observedApplication, ApplicationPolicy.allows(bucket.application.applicationId, policy: policy),
              BrowserGate.allows(bucket.application.applicationId, policy: policy),
              environment.validateInputActivity(application: bucket.application) else { return }
        // A synchronous fresh gate can itself report a desktop/listener boundary.
        guard lifecycle.isRunning, inputListenerActive, !privateWindowActivitySuppressed, bucket.stamp.captureEpoch == captureEpoch,
              bucket.stamp.policyRevision == policyRevision, clock.monotonicMs < leaseUntil else { return }
        let appTarget = WireTarget.application(deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId, application: bucket.application)
        observation(bucket.payload(fixture: fixture), eventTime: bucket.intervalEndMs,
                    eventTarget: appTarget.json, eventStamp: bucket.stamp.json)
    }

    private var spacing: Int64 { Int64(max(policy?.debounceMs ?? 0, policy?.maxWaitMs ?? 1)) }
    /// Minimum quiet time after completion/timeout, not a strict wall-clock
    /// sample period. Application boundaries retain the initial debounce path.
    private var reconciliationSpacing: Int64 { max(spacing, Int64(policy?.sampleIntervalMs ?? (fixture ? 150 : 1_000))) }
    /// Gentle steady-state idle backoff (`1x -> 1x -> 2x -> 3x -> 4x`, capped at `4s` or
    /// `reconciliationSpacing` if already >= `4s`) starting after two consecutive unchanged
    /// session-worker reads. Reset immediately on any user input, dirty signal, or change.
    private var idleReconciliationSpacing: Int64 {
        let base = reconciliationSpacing
        guard unchangedReconcileStreak >= 2, base < 4_000 else { return base }
        return min(4_000, base * Int64(unchangedReconcileStreak))
    }

    private func noteUserInteraction(now: Int64? = nil) {
        lastUserInteractionMs = now ?? clock.monotonicMs
        unattendedDirtyProbeUsed = false
    }

    /// True only when coarse input monitoring is live (`inputListenerActive`) and no real
    /// user interaction has occurred for at least `unattendedThresholdMs`. Never activates
    /// without ground-truth pointer/scroll visibility or on slow (>= 4s) configured cadences.
    private func isUnattended(now: Int64) -> Bool {
        guard !fixture,
              inputListenerActive,
              policy?.usesSessionWorker == true,
              reconciliationSpacing < 4_000,
              let lastInteraction = lastUserInteractionMs else { return false }
        return now - lastInteraction >= Self.unattendedThresholdMs
    }

    private func unattendedReconciliationSpacing(now: Int64) -> Int64 {
        let base = reconciliationSpacing
        guard isUnattended(now: now), let lastInteraction = lastUserInteractionMs else { return base }
        let elapsed = now - lastInteraction
        let multiplier: Int64
        if elapsed >= Self.unattendedStep3Ms {
            multiplier = 8
        } else if elapsed >= Self.unattendedStep2Ms {
            multiplier = 4
        } else {
            multiplier = 2
        }
        return min(Self.maxUnattendedReconcileSpacingMs, base * multiplier)
    }

    private func resetIdleReconcileBackoff(accelerateIfDelayed: Bool) {
        let wasBackedOff = reconcileBackedOff || unchangedReconcileStreak >= 2
        reconcileBackedOff = false
        unchangedReconcileStreak = 0
        inputActivitySinceReadLaunch = true
        guard accelerateIfDelayed, wasBackedOff,
              lifecycle.isRunning, outstanding == nil, menuTrackingUntilMs == nil,
              let scheduled = nextRead else { return }
        let baseDue = max(clock.monotonicMs, (lastRead ?? clock.monotonicMs) + reconciliationSpacing)
        if scheduled > baseDue {
            nextRead = baseDue
        }
    }
    private var isMenuTrackingActive: Bool {
        guard let until = menuTrackingUntilMs else { return false }
        if clock.monotonicMs >= until {
            menuTrackingUntilMs = nil
            return false
        }
        return true
    }

    private func schedule() {
        let now = clock.monotonicMs
        reconcileBackedOff = false
        let base = max(now + spacing, (lastRead ?? now) + spacing)
        if let until = menuTrackingUntilMs, until > now {
            nextRead = max(base, until)
        } else {
            menuTrackingUntilMs = nil
            nextRead = base
        }
    }

    /// Modal menu tracking signal from the isolated session worker. Defers periodic
    /// ReadTicket dispatches up to a hard 10s cap while a menu is open so modal
    /// tracking loops do not trigger read timeouts, then wakes reads on close.
    public func workerMenuTracking(_ active: Bool) {
        guard lifecycle.isRunning,
              let policy, policy.enabled, policy.menuActions == true, policy.usesSessionWorker else { return }
        if active {
            menuTrackingUntilMs = clock.monotonicMs + MenuPathLimits.maxMenuTrackingMs
        } else {
            menuTrackingUntilMs = nil
            workerDirty()
        }
    }

    /// Validates and emits a foreground top menu bar action from the isolated
    /// session worker after epoch/policy fencing and fresh desktop/AX/Secure Input gates.
    public func menuAction(_ record: MenuActionRecord) {
        guard lifecycle.isRunning, desktop == .unlocked, clock.monotonicMs < leaseUntil,
              let policy, policy.enabled, policy.menuActions == true else { return }
        guard record.isValid,
              record.captureEpoch == captureEpoch,
              record.policyRevision == policyRevision,
              record.foregroundGeneration <= foregroundGeneration,
              record.focusGeneration <= focusGeneration,
              record.fieldSecurity == policy.fieldSecurityMode,
              record.observedAtMs <= clock.unixMs,
              clock.unixMs - record.observedAtMs <= MenuPathLimits.maxSelectionAgeMs else { return }
        if let known = observedApplication, known != record.application { return }
        let appId = record.application.applicationId
        guard ApplicationPolicy.allows(appId, policy: policy),
              BrowserGate.allows(appId, policy: policy) else { return }
        if BrowserGate.isKnownBrowser(appId) {
            guard record.privateState == "user-authorized",
                  policy.applicationScope == "denylist",
                  policy.allowBrowserContent == true else { return }
        } else {
            guard record.privateState == "normal" ||
                  (record.privateState == "user-authorized" && policy.applicationScope == "denylist" && policy.allowBrowserContent == true) else { return }
        }
        let fresh = environment.validateBeforeAccept()
        // Re-check lifecycle/epoch before mutating desktop or dispatching boundaries
        // in case `validateBeforeAccept()` synchronously stopped/paused the engine.
        guard !shouldExit, lifecycle.isRunning,
              record.captureEpoch == captureEpoch,
              record.policyRevision == policyRevision else { return }
        if fresh.accessibility, environment.secureInputBlocked {
            desktop = fresh.desktop
            secureInputDetected()
            return
        }
        guard fresh.desktop == .unlocked, fresh.accessibility else {
            desktopChanged(fresh.desktop, accessibility: fresh.accessibility)
            return
        }
        // Fresh validation can synchronously close the authority epoch or lease.
        guard lifecycle.isRunning, desktop == .unlocked, clock.monotonicMs < leaseUntil,
              record.captureEpoch == captureEpoch,
              record.policyRevision == policyRevision,
              record.foregroundGeneration <= foregroundGeneration,
              record.focusGeneration <= focusGeneration,
              let currentPolicy = self.policy, currentPolicy.enabled, currentPolicy.menuActions == true,
              currentPolicy.fieldSecurityMode == record.fieldSecurity else { return }
        if let known = observedApplication, known != record.application { return }
        if observedApplication == nil { observedApplication = record.application }
        let now = clock.monotonicMs
        noteUserInteraction(now: now)
        noteDiscreteInteraction(now: now)
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
        let appTarget = WireTarget.application(deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId, application: record.application)
        observation(
            record.payload(fixture: fixture),
            eventTime: record.observedAtMs,
            eventTarget: appTarget.json,
            eventStamp: record.stamp
        )
    }

    /// Worker observer notifications contain no content and only advance an
    /// already-running schedule. Debounce is bounded by maxWait, not endless.
    private func clearSurfaceState(cancelWorker: Bool) {
        outstandingSurface = nil
        pendingSurfaceAnchor = nil
        pendingSurfaceAllowDeferral = false
        surfaceLaunchDueMs = nil
        surfaceDeferredSinceMs = nil
        surfaceReapBackoffUntilMs = 0
        typingQuietUntilMs = 0
        motionQuietUntilMs = 0
        discreteSettleUntilMs = 0
        pendingUnfocusedAnchor = nil
        surfaceDriftSessionId = nil
        surfaceDriftRealignCount = 0
        lastEmittedEvidenceEndMs = 0
        lastSurfaceChanged = false
        currentFocusAbsent = false
        backwardReadRealignUsed = false
        inputContentVersion &+= 1
        if cancelWorker {
            environment.cancelSurfaceRead()
        }
    }

    private func cancelPendingAndOutstandingSurface(clearPendingUnfocused: Bool) {
        if outstandingSurface != nil {
            outstandingSurface = nil
            environment.cancelSurfaceRead()
        }
        pendingSurfaceAnchor = nil
        pendingSurfaceAllowDeferral = false
        surfaceLaunchDueMs = nil
        surfaceDeferredSinceMs = nil
        surfaceReapBackoffUntilMs = 0
        if clearPendingUnfocused {
            pendingUnfocusedAnchor = nil
        }
    }

    private func closePendingUnfocusedTargetIfStale(for anchor: SurfaceReadAnchor) {
        guard anchor.focusAbsent, pendingUnfocusedAnchor?.sessionIdentity == anchor.sessionIdentity else { return }
        pendingUnfocusedAnchor = nil
        if workerIdentity != anchor.sessionIdentity && target.isResolved {
            deduplicator.clearSnapshots()
            lastEmittedEvidenceEndMs = 0
            workerIdentity = nil
            currentFocusAbsent = false
            focusGeneration += 1
            target = .unresolved(reason: "focus-unavailable")
            observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"))
        }
    }

    private func isSurfaceSecurityBoundary(_ response: SurfaceReadResponse) -> Bool {
        response.secureInputDetected == true
            || response.reason?.hasPrefix("secure-input-") == true
            || response.reason == "application-excluded"
            || response.diagnostic?.code == .applicationNotAllowed
            || response.privateWindowBlocked == true
            || response.diagnostic?.code == .browserExcluded
            || response.surfaceFailure == .securityExcluded
            || response.diagnostic?.code == .surfaceSecurityExcluded
            || response.diagnostic?.code == .secureField
    }

    private func emitInputGaps(result: ReadResult, ticket: ReadTicket, providerApplicationId: String?) {
        guard ticket.policy.inputText == true else { return }
        for raw in (result.inputGaps ?? []).prefix(4) {
            guard let reason = InputTextGapReason(rawValue: raw) else { continue }
            gap(reason.gapReason, diagnostic: reason.diagnostic, providerApplicationId: providerApplicationId)
        }
    }

    private func surfaceProviderApplicationId(
        for anchor: SurfaceReadAnchor,
        response: SurfaceReadResponse? = nil,
        suppressForSecurity: Bool = false
    ) -> String? {
        guard !suppressForSecurity else { return nil }
        if let response {
            guard response.privateWindowBlocked != true,
                  response.secureInputDetected != true,
                  response.reason != "application-excluded",
                  response.reason?.hasPrefix("secure-input-") != true,
                  response.surfaceFailure != .securityExcluded,
                  response.diagnostic?.code != .surfaceSecurityExcluded,
                  response.diagnostic?.code != .secureField,
                  response.diagnostic?.code != .browserExcluded,
                  response.diagnostic?.code != .applicationNotAllowed else {
                return nil
            }
        }
        let appId = anchor.application.applicationId
        guard Self.isValidProviderApplicationId(appId),
              let policy,
              ApplicationPolicy.allows(appId, policy: policy),
              BrowserGate.allows(appId, policy: policy) else {
            return nil
        }
        return appId
    }

    private func isAllowedPrivateState(_ privateState: String, applicationId: String, policy: CapturePolicy) -> Bool {
        if BrowserGate.isKnownBrowser(applicationId) {
            return privateState == "user-authorized"
                && policy.applicationScope == "denylist"
                && policy.allowBrowserContent == true
        }
        return privateState == "normal"
            || (privateState == "user-authorized" && policy.applicationScope == "denylist" && policy.allowBrowserContent == true)
    }

    /// P1-3: Any new input.text, text.snapshot, or Return-submit invalidates an
    /// in-flight SurfaceReadTicket so a slower surface walk can never land after
    /// fresher content and invert EvidenceCorrelator monotonic timestamps.
    private func invalidateOutstandingSurface() {
        inputContentVersion &+= 1
        guard outstandingSurface != nil else { return }
        outstandingSurface = nil
        environment.cancelSurfaceRead()
    }

    /// P1-5: Defer launching a new SurfaceReadTicket briefly during active typing
    /// bursts (capped at `max(1s, reconciliationSpacing)`) to prevent target main-thread
    /// contention without starving surface updates during continuous typing.
    private func noteTypingActivity(now: Int64) {
        typingQuietUntilMs = max(typingQuietUntilMs, now + Self.typingSurfaceDeferralMs)
        if pendingSurfaceAnchor != nil, pendingSurfaceAllowDeferral {
            let firstDeferred = surfaceDeferredSinceMs ?? now
            surfaceDeferredSinceMs = firstDeferred
            let maxCap = firstDeferred + max(1_000, reconciliationSpacing)
            let quietTarget = max(typingQuietUntilMs, max(motionQuietUntilMs, discreteSettleUntilMs))
            let deferredDue = min(quietTarget, maxCap)
            surfaceLaunchDueMs = max(surfaceReapBackoffUntilMs, max(surfaceLaunchDueMs ?? deferredDue, deferredDue))
        }
    }

    /// Trailing debounce for continuous scroll/drag motion so Pipe B captures the
    /// settled post-scroll/post-drag state instead of intermediate frames, bounded by
    /// `max(1s, reconciliationSpacing)` so long continuous gestures still checkpoint.
    private func noteMotionActivity(now: Int64) {
        motionQuietUntilMs = max(motionQuietUntilMs, now + Self.motionSurfaceDeferralMs)
        discreteSettleUntilMs = 0
        if usesDualSurfaceWorker, pendingSurfaceAnchor != nil, pendingSurfaceAllowDeferral, pendingUnfocusedAnchor == nil {
            let firstDeferred = surfaceDeferredSinceMs ?? now
            surfaceDeferredSinceMs = firstDeferred
            let maxCap = firstDeferred + max(1_000, reconciliationSpacing)
            let quietTarget = max(typingQuietUntilMs, motionQuietUntilMs)
            let deferredDue = min(quietTarget, maxCap)
            surfaceLaunchDueMs = max(surfaceReapBackoffUntilMs, max(surfaceLaunchDueMs ?? deferredDue, deferredDue))
        }
    }

    /// Discrete user actions (mouse-up after clicking a button or releasing a slider,
    /// shortcuts, or menu actions) immediately clear active motion deferral and any
    /// prior scroll geometry cooldown, tightening pending motion-deferred surface reads
    /// to a short settle window without rewinding typing deferral or reap cushions.
    private func noteDiscreteInteraction(now: Int64) {
        deduplicator.resetGeometryCooldown()
        let wasInMotion = motionQuietUntilMs > now
        motionQuietUntilMs = 0
        guard wasInMotion else { return }
        discreteSettleUntilMs = max(discreteSettleUntilMs, now + Self.discreteInteractionSettleMs)
        if usesDualSurfaceWorker, pendingSurfaceAnchor != nil, pendingSurfaceAllowDeferral, pendingUnfocusedAnchor == nil {
            let firstDeferred = surfaceDeferredSinceMs ?? now
            surfaceDeferredSinceMs = firstDeferred
            let maxCap = firstDeferred + max(1_000, reconciliationSpacing)
            let quietTarget = max(typingQuietUntilMs, discreteSettleUntilMs)
            let settledDue = min(quietTarget, maxCap)
            let targetDue = max(surfaceReapBackoffUntilMs, settledDue)
            if let currentDue = surfaceLaunchDueMs, targetDue < currentDue {
                surfaceLaunchDueMs = targetDue
            }
        }
    }

    private func queueSurfaceRead(
        anchor: SurfaceReadAnchor,
        isNewFocusOrWindow: Bool,
        deferForTyping: Bool,
        launchImmediately: Bool = true
    ) {
        guard usesDualSurfaceWorker, lifecycle.isRunning, desktop == .unlocked,
              let policy, policy.enabled else { return }
        var stampedAnchor = anchor
        stampedAnchor.stamp = currentStamp
        let now = clock.monotonicMs
        if let active = outstandingSurface {
            if active.ticket.anchor.sessionIdentity == stampedAnchor.sessionIdentity && !isNewFocusOrWindow {
                // Keep the in-flight surface read alive for the same focus/unfocused window.
                return
            }
            outstandingSurface = nil
            environment.cancelSurfaceRead()
        }
        let canDefer = !isNewFocusOrWindow && target.isResolved && workerIdentity == stampedAnchor.sessionIdentity
        pendingSurfaceAnchor = stampedAnchor
        pendingSurfaceAllowDeferral = canDefer
        if isNewFocusOrWindow {
            surfaceReapBackoffUntilMs = 0
        }
        let typingDue = (deferForTyping && typingQuietUntilMs > now) ? typingQuietUntilMs : 0
        let motionDue = max(
            motionQuietUntilMs > now ? motionQuietUntilMs : 0,
            discreteSettleUntilMs > now ? discreteSettleUntilMs : 0
        )
        let quietUntil = max(typingDue, motionDue)
        let computedDue: Int64
        if canDefer && quietUntil > now {
            let firstDeferred = surfaceDeferredSinceMs ?? now
            surfaceDeferredSinceMs = firstDeferred
            let maxCap = firstDeferred + max(1_000, reconciliationSpacing)
            computedDue = min(quietUntil, maxCap)
        } else {
            surfaceDeferredSinceMs = nil
            computedDue = now
        }
        surfaceLaunchDueMs = max(surfaceReapBackoffUntilMs, computedDue)
        if launchImmediately, let due = surfaceLaunchDueMs, now >= due {
            launchPendingSurfaceIfReady()
        }
    }

    private func launchPendingSurfaceIfReady() {
        guard usesDualSurfaceWorker, lifecycle.isRunning, desktop == .unlocked,
              !isMenuTrackingActive, outstandingSurface == nil,
              let policy, policy.enabled,
              let anchor = pendingSurfaceAnchor,
              let due = surfaceLaunchDueMs,
              clock.monotonicMs >= due,
              environment.readyForSurfaceRead() else { return }
        guard anchor.stamp == currentStamp, observedApplication == anchor.application else {
            pendingSurfaceAnchor = nil
            pendingSurfaceAllowDeferral = false
            surfaceLaunchDueMs = nil
            surfaceDeferredSinceMs = nil
            surfaceReapBackoffUntilMs = 0
            return
        }
        var ticket = SurfaceReadTicket(
            token: UUID().uuidString,
            policyRevision: policyRevision,
            captureEpoch: captureEpoch,
            policy: policy,
            anchor: anchor,
            deadlineMonotonicMs: clock.monotonicMs + Int64(policy.readTimeoutMs),
            maxNodes: policy.maxTreeNodes ?? 64,
            maxTextUnits: min(8192, policy.maxTextCodeUnits)
        )
        if CollectorDebugTrace.enabled, debugRequestSerial < 9_007_199_254_740_991 {
            debugRequestSerial += 1
            ticket.debugRequestId = debugRequestSerial
        }
        switch environment.launchSurface(ticket) {
        case .launched:
            outstandingSurface = PendingSurfaceRead(ticket: ticket, inputContentVersion: inputContentVersion)
            pendingSurfaceAnchor = nil
            pendingSurfaceAllowDeferral = false
            surfaceLaunchDueMs = nil
            surfaceDeferredSinceMs = nil
            surfaceReapBackoffUntilMs = 0
        case .deferredReaping:
            // Keep pendingSurfaceAnchor queued with a small retry cushion so an
            // environment reporting deferredReaping never spins at 0ms wakeups.
            let reapDue = max(due, clock.monotonicMs + 25)
            surfaceReapBackoffUntilMs = max(surfaceReapBackoffUntilMs, reapDue)
            surfaceLaunchDueMs = reapDue
        case .failed:
            pendingSurfaceAnchor = nil
            pendingSurfaceAllowDeferral = false
            surfaceLaunchDueMs = nil
            surfaceDeferredSinceMs = nil
            surfaceReapBackoffUntilMs = 0
            lastSurfaceChanged = true
            resetIdleReconcileBackoff(accelerateIfDelayed: true)
            closePendingUnfocusedTargetIfStale(for: anchor)
            gap("read-error", diagnostic: ReadDiagnostic(code: .surfaceProviderUnavailable),
                providerApplicationId: surfaceProviderApplicationId(for: anchor))
        }
    }

    private func expireSurfaceRead(_ ticket: SurfaceReadTicket) {
        outstandingSurface = nil
        environment.cancelSurfaceRead()
        _ = deduplicator.clearSurfaceChannel()
        let anchor = ticket.anchor
        closePendingUnfocusedTargetIfStale(for: anchor)
        lastSurfaceChanged = true
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
        gap("timeout", diagnostic: ReadDiagnostic(code: .surfaceTimeBudget),
            providerApplicationId: surfaceProviderApplicationId(for: anchor))
    }

    public func workerDirty() {
        guard lifecycle.isRunning, let policy, policy.usesSessionWorker else { return }
        deduplicator.clearUnavailable()
        let now = clock.monotonicMs
        if policy.inputText == true, isUnattended(now: now) {
            // While unattended with `inputText` active, `{"dirty":true}` can come
            // from background AXValueChanged stdout OR from a user starting to type
            // without touching the mouse. Allow at most one immediate probe while
            // idle without poisoning backoff flags or triggering typing deferral;
            // real `inputRecords` will exit unattended mode via `noteUserInteraction()`,
            // while background stdout stays bounded by 2s -> 4s -> 8s backoff.
            guard outstanding == nil, !unattendedDirtyProbeUsed else { return }
            unattendedDirtyProbeUsed = true
            if dirtySince == nil { dirtySince = now }
            let due = min(now + Int64(policy.debounceMs), dirtySince! + Int64(policy.maxWaitMs))
            nextRead = min(nextRead ?? due, due)
            return
        }
        if policy.inputText != true {
            noteUserInteraction(now: now)
        }
        resetIdleReconcileBackoff(accelerateIfDelayed: false)
        if usesDualSurfaceWorker, workerIdentity != nil, !currentFocusAbsent, pendingUnfocusedAnchor == nil {
            noteTypingActivity(now: now)
        }
        if dirtySince == nil { dirtySince = now }
        let due = min(now + Int64(policy.debounceMs), dirtySince! + Int64(policy.maxWaitMs))
        nextRead = min(nextRead ?? due, due)
    }

    /// Immediate Return-submit wakeup from the session worker. Never launches a
    /// concurrent read: accelerates an idle schedule into a focused fast-read,
    /// or queues one behind the single in-flight read.
    public func workerSubmitDirty() {
        guard lifecycle.isRunning, let policy, policy.usesSessionWorker else { return }
        deduplicator.clearUnavailable()
        noteUserInteraction()
        resetIdleReconcileBackoff(accelerateIfDelayed: false)
        invalidateOutstandingSurface()
        if outstanding == nil {
            nextReadFastOnly = true
            nextRead = clock.monotonicMs
        } else {
            pendingSubmitFastRead = true
        }
    }

    /// The private transport may see EOF just after the deadline, between ticks.
    /// Cleanup still needs the exact owned ticket and a verifiable exit outcome.
    public func workerReadDeadlineReached(_ ticket: ReadTicket) {
        guard outstanding == ticket, ticket.captureEpoch == captureEpoch, ticket.policyRevision == policyRevision,
              lifecycle.isRunning, clock.monotonicMs >= ticket.deadlineMonotonicMs else { return }
        expireRead(ticket, reason: "timeout")
    }

    /// Handles an in-flight AX read hitting its watchdog deadline (`exit 76`) while
    /// the parent is awaiting retirement ACK after an app switch or Secure Input boundary.
    /// Routes through bounded `ReadRecoveryController` (requiring exact `exit 76`) without
    /// overwriting `.paused(.secureInput)` or clearing `privateWindowActivitySuppressed`.
    public func workerRetiringReadDeadlineReached(_ ticket: ReadTicket) {
        guard retiringTicket == ticket,
              outstanding == nil,
              ticket.policy.inputText == true,
              ticket.policyRevision == policyRevision,
              clock.monotonicMs >= ticket.deadlineMonotonicMs else { return }
        retiringTicket = nil
        if lifecycle.isRunning {
            expireRead(ticket, reason: "timeout", ineligibleReason: WorkerRetirement.Failure.ackFailed.rawValue)
            return
        }
        if lifecycle.isSecureInputPaused {
            let now = clock.monotonicMs
            if recoveryController.pruneAndCheckExhausted(now: now) {
                _ = environment.abortTimedOutRead(ticket)
                inputSessionEstablished = false
                guard lifecycle.isSecureInputPaused else { return }
                let recovery = ReadRecoveryState(
                    attempt: ReadRecoveryController.maxAttemptsPerWindow,
                    started: now,
                    due: now,
                    requestId: ticket.debugRequestId
                )
                // Use `input` requestId so Host accepts pause transition from `secure-input-suppressed`
                // (Host routes `read-recovery` notices only from running / active readRecovery states).
                blockReadRecovery("limit", reason: "read-timeout-exhausted", recovery, requestIdOverride: "input")
                return
            }
            let abortStart = clock.monotonicMs
            let cleanup = environment.abortTimedOutRead(ticket)
            let reapNow = clock.monotonicMs
            guard lifecycle.isSecureInputPaused else { return }
            switch cleanup {
            case .reaped where reapNow - abortStart < ReadRecoveryController.reapTimeoutMs:
                _ = recoveryController.beginAttempt(now: now, reconciliationSpacing: reconciliationSpacing, requestId: ticket.debugRequestId)
                inputSessionEstablished = false
                readOnlyAXEnablement = true
                // Defer gap emission until `secure-input-cleared` reopens Host dispatch.
                pendingSecureInputTimeoutGap = true
            case .awaitingExit where reapNow - abortStart < ReadRecoveryController.reapTimeoutMs:
                _ = recoveryController.beginAttempt(now: now, reconciliationSpacing: reconciliationSpacing, requestId: ticket.debugRequestId)
                inputSessionEstablished = false
                readOnlyAXEnablement = true
                secureInputTimeoutReapStartedMs = abortStart
            case .reaped, .awaitingExit, .ineligible, .unconfirmed:
                inputSessionUnavailable(WorkerRetirement.Failure.ackFailed.rawValue)
            }
        }
    }

    /// Resolves a pending retiring-read reap started during `.paused(.secureInput)`.
    /// Returns `true` when safe to proceed (no pending reap or confirmed exact exit 76),
    /// and `false` while still awaiting exit or after latching a non-76/timeout fault.
    @discardableResult
    private func resolveSecureInputTimeoutReap() -> Bool {
        guard lifecycle.isSecureInputPaused, let started = secureInputTimeoutReapStartedMs else { return true }
        let cleanup = environment.timedOutReadCleanup()
        let now = clock.monotonicMs
        switch cleanup {
        case .reaped where now - started < ReadRecoveryController.reapTimeoutMs:
            secureInputTimeoutReapStartedMs = nil
            pendingSecureInputTimeoutGap = true
            return true
        case .awaitingExit where now - started < ReadRecoveryController.reapTimeoutMs:
            return false
        case .reaped, .awaitingExit, .unconfirmed, .ineligible:
            secureInputTimeoutReapStartedMs = nil
            pendingSecureInputTimeoutGap = false
            inputSessionUnavailable(WorkerRetirement.Failure.ackFailed.rawValue)
            return false
        }
    }

    // MARK: - Bounded Read-Timeout Recovery

    private func cancelReadRecovery(_ cause: String) {
        guard let recovery = lifecycle.readRecovery else { return }
        lifecycle = .paused(.latched(primaryReason: nil))
        ReadRecoveryController.trace("cancelled", cause, recovery, now: clock.monotonicMs)
    }

    private func interruptReadRecovery(_ cause: String, requestId: String, reason: String) {
        cancelReadRecovery(cause)
        lifecycle = .paused(.latched(primaryReason: nil))
        boundary("policy-boundary")
        stateMessage(requestId, reason)
    }

    private func blockReadRecovery(_ cause: String, reason: String, _ recovery: ReadRecoveryState, requestIdOverride: String? = nil) {
        lifecycle = .paused(.latched(primaryReason: nil))
        boundary("policy-boundary")
        ReadRecoveryController.trace("blocked", cause, recovery, now: clock.monotonicMs)
        let requestId = requestIdOverride ?? (
            reason == WorkerRetirement.Failure.ackFailed.rawValue
                ? "input"
                : ReadRecoveryController.correlationRequestId(forCause: cause)
        )
        stateMessage(requestId, reason)
    }

    private func updateReadCleanup(_ cleanup: ReadTimeoutCleanup, _ recovery: ReadRecoveryState) -> Bool {
        let now = clock.monotonicMs
        switch recoveryController.evaluateCleanup(cleanup, recovery: recovery, now: now) {
        case .markReaped:
            if case .paused(let mode) = lifecycle {
                lifecycle = .paused(mode.updatingRecovery { $0.reaped = true })
            }
            ReadRecoveryController.trace("reaped", "exact-exit", recovery, now: now)
            return true
        case .alreadyReaped:
            return true
        case .waiting:
            return false
        case .block(let cause, let reason):
            blockReadRecovery(cause, reason: reason, recovery)
            return false
        }
    }

    private func continueReadRecovery(_ recovery: ReadRecoveryState) {
        guard recovery.reaped || updateReadCleanup(environment.timedOutReadCleanup(), recovery),
              clock.monotonicMs >= recovery.due else { return }
        guard environment.readyForRead() else {
            blockReadRecovery("worker-ineligible", reason: "read-timeout-unrecoverable", recovery); return
        }
        let fresh = environment.validateBeforeAccept()
        // A fresh native gate may report a boundary synchronously. Never let its
        // caller reopen a later pause/control epoch or renew an expired lease.
        guard lifecycle.readRecovery?.started == recovery.started else { return }
        guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }
        desktop = fresh.desktop
        if environment.secureInputBlocked && fresh.accessibility {
            blockReadRecovery("secure-input", reason: "secure-input-active", recovery); return
        }
        guard fresh.desktop == .unlocked else {
            blockReadRecovery("desktop", reason: environment.desktopReason, recovery); return
        }
        guard fresh.accessibility else {
            blockReadRecovery("accessibility", reason: "permission-denied", recovery); return
        }
        guard environment.inputMonitoringGranted() else {
            blockReadRecovery("input-permission", reason: "input-monitoring-required", recovery); return
        }
        if policy?.inputActivity == true {
            guard inputListenerActive else {
                blockReadRecovery("input-listener", reason: "input-monitoring-disabled", recovery); return
            }
            if !environment.inputActivityHealthy {
                if let graceDeadline = environment.inputActivityDisabledGraceDeadlineMs(),
                   graceDeadline > clock.monotonicMs {
                    // Defer recovery until the bounded disabled-tap grace window resolves
                    // on the run loop without spinning at 1ms on an already-due deadline.
                    guard lifecycle.readRecovery?.started == recovery.started else { return }
                    if case .paused(let mode) = lifecycle {
                        lifecycle = .paused(mode.updatingRecovery { $0.due = max($0.due, graceDeadline) })
                    }
                    return
                }
                // `inputActivityDisabledGraceDeadlineMs()` may have synchronously faulted
                // the listener and cancelled recovery; preserve its primary pause reason.
                guard lifecycle.readRecovery?.started == recovery.started else { return }
                blockReadRecovery("input-listener", reason: "input-monitoring-disabled", recovery); return
            }
        }
        guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }
        guard lifecycle.readRecovery?.started == recovery.started else { return }
        // The coarse tap, if enabled, was kept but admitted nothing during the
        // pause. Fence its event timestamps again; the new worker has no old ctx.
        clearInputActivity()
        nextReadFastOnly = false; pendingSubmitFastRead = false
        readOnlyAXEnablement = true
        noteUserInteraction()
        lifecycle = .running; nextRead = clock.monotonicMs
        stateMessage("read-recovery", "read-timeout-recovered")
        gap("timeout", diagnostic: ReadDiagnostic(code: .readDeadline))
        ReadRecoveryController.trace("resumed", "fresh-gates", recovery, now: clock.monotonicMs)
    }

    private func expireRead(_ ticket: ReadTicket, reason: String, ineligibleReason: String? = nil) {
        deduplicator.clearUnavailable()
        if ticket.policy.inputText == true {
            let now = clock.monotonicMs
            let preservePrivateSuppression = privateWindowActivitySuppressed
            if CollectorDebugTrace.enabled {
                var numbers = ["readRemainingMs": ticket.deadlineMonotonicMs - now]
                if let requestId = ticket.debugRequestId { numbers["requestId"] = requestId }
                CollectorDebugTrace.record("engine-read-timeout", numbers: numbers, flags: ["completion": reason != "timeout"])
            }
            if reason != "timeout", environment.secureInputBlocked {
                blockReadRecovery("secure-input", reason: "read-timeout-unrecoverable",
                    ReadRecoveryState(attempt: 0, started: now, due: now, requestId: ticket.debugRequestId)); return
            }
            if recoveryController.pruneAndCheckExhausted(now: now) {
                let recovery = ReadRecoveryState(attempt: ReadRecoveryController.maxAttemptsPerWindow, started: now, due: now, requestId: ticket.debugRequestId)
                lifecycle = .paused(.readRecovery(recovery, primaryReason: nil))
                // Use the same bounded transport cleanup even without a retry.
                _ = boundary("policy-boundary", aborting: ticket, preservePrivateWindowSuppression: preservePrivateSuppression)
                inputSessionEstablished = false
                // Synchronous boundary drain inside abortTimedOutRead may already have
                // interrupted recovery for input-monitoring-* or secure-input; never overwrite it.
                guard let currentRecovery = lifecycle.readRecovery else { return }
                blockReadRecovery("limit", reason: "read-timeout-exhausted", currentRecovery); return
            }
            let (recovery, delay) = recoveryController.beginAttempt(
                now: now,
                reconciliationSpacing: reconciliationSpacing,
                requestId: ticket.debugRequestId,
                ineligibleReason: ineligibleReason
            )
            lifecycle = .paused(.readRecovery(recovery, primaryReason: nil))
            let cleanup = boundary("policy-boundary", endInput: false, aborting: ticket, preservePrivateWindowSuppression: preservePrivateSuppression)
            inputSessionEstablished = false
            guard let currentRecovery = lifecycle.readRecovery else { return }
            if cleanup == .reaped || cleanup == .awaitingExit {
                stateMessage("read-recovery", "read-timeout-recovering")
                ReadRecoveryController.trace("waiting", "cooldown", currentRecovery, now: clock.monotonicMs, delay: delay)
            }
            _ = updateReadCleanup(cleanup, currentRecovery)
            return
        }
        outstanding = nil; nextReadFastOnly = false; pendingSubmitFastRead = false
        clearSurfaceState(cancelWorker: true)
        environment.cancelRead(); deduplicator.clearSnapshots()
        gap(reason, diagnostic: ReadDiagnostic(code: .readDeadline))
        nextRead = clock.monotonicMs + reconciliationSpacing
    }

    // MARK: - Scheduling & Completion

    public func tick(parentAlive: Bool = true) {
        guard !shouldExit else { return }
        guard parentAlive else { stop("parent-death"); return }
        guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }
        if lifecycle.isSecureInputPaused, secureInputTimeoutReapStartedMs != nil {
            if !resolveSecureInputTimeoutReap() && !lifecycle.isSecureInputPaused {
                return
            }
        }
        if let recovery = lifecycle.readRecovery {
            continueReadRecovery(recovery)
            if !lifecycle.isRunning { return }
        }
        if let ticket = outstanding, clock.monotonicMs >= ticket.deadlineMonotonicMs {
            expireRead(ticket, reason: "timeout")
            if !lifecycle.isRunning { return }
        }
        if let surface = outstandingSurface, clock.monotonicMs >= surface.ticket.deadlineMonotonicMs {
            expireSurfaceRead(surface.ticket)
        }
        flushInputActivity()
        guard !isMenuTrackingActive else { return }
        launchPendingSurfaceIfReady()
        guard lifecycle.isRunning, desktop == .unlocked, outstanding == nil,
              let due = nextRead, clock.monotonicMs >= due, let policy, policy.enabled, environment.readyForRead() else { return }
        var ticket = ReadTicket(token: UUID().uuidString, policyRevision: policyRevision, captureEpoch: captureEpoch, policy: policy, hint: pendingHint,
                                deadlineMonotonicMs: clock.monotonicMs + Int64(policy.readTimeoutMs), deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId, foregroundGeneration: foregroundGeneration, focusGeneration: focusGeneration)
        if readOnlyAXEnablement { ticket.readOnlyAXEnablement = true }
        if nextReadFastOnly {
            ticket.focusedFastOnly = true
            nextReadFastOnly = false
        }
        if usesDualSurfaceWorker {
            ticket.skipSurface = true
        }
        // Exhaustion stops diagnostic IDs rather than wrapping/reusing them. It
        // never stops or changes capture scheduling, authorization or deadlines.
        if CollectorDebugTrace.enabled, debugRequestSerial < 9_007_199_254_740_991 {
            debugRequestSerial += 1; ticket.debugRequestId = debugRequestSerial
        }
        outstanding = ticket; retiringTicket = nil; lastRead = clock.monotonicMs; nextRead = nil; pendingHint = nil; dirtySince = nil
        inputActivitySinceReadLaunch = false
        if ticket.policy.inputText == true { inputSessionEstablished = true }
        environment.launch(ticket)
    }

    private func validRead(_ read: TextRead, policy: CapturePolicy) -> Bool {
        let count = read.text.utf16.count
        guard read.rangeBasis == (policy.textRange ?? "prefix"),
              read.rangeStart >= 0, read.rangeStart <= 9_007_199_254_740_991,
              count <= policy.maxTextCodeUnits, count <= 8192,
              (["ax.range", "ax.value"].contains(read.source) || (read.source == "ax.marker" && policy.textMarkers == true)) else { return false }
        if let total = read.totalLength {
            guard total >= 0, total <= 9_007_199_254_740_991,
                  read.rangeStart <= total, count <= total - read.rangeStart else { return false }
        }
        if read.rangeBasis == "visible" {
            guard ["ax.range", "ax.marker"].contains(read.source), read.totalLength != nil, !read.complete,
                  count > 0 || read.totalLength == 0,
                  read.missingReasons.contains("visible-range-only") else { return false }
        } else if read.rangeBasis != "prefix" || read.rangeStart != 0 { return false }
        if read.complete {
            guard read.rangeStart == 0, read.totalLength == count,
                  !read.truncated, read.missingReasons.isEmpty else { return false }
        } else if read.missingReasons.isEmpty { return false }
        if let selection = read.selection {
            guard selection.start >= read.rangeStart, selection.length >= 0,
                  selection.start - read.rangeStart <= count,
                  selection.length <= count - (selection.start - read.rangeStart) else { return false }
        }
        return true
    }

    private func isAuthorized(for ticket: ReadTicket) -> Bool {
        lifecycle.isRunning && desktop == .unlocked &&
            ticket.captureEpoch == captureEpoch && ticket.policyRevision == policyRevision &&
            clock.monotonicMs < leaseUntil
    }

    private static func isValidProviderApplicationId(_ id: String) -> Bool {
        let utf8 = id.utf8
        guard !utf8.isEmpty, id.utf16.count <= 256 else { return false }
        var iter = utf8.makeIterator()
        guard let first = iter.next() else { return false }
        func isAlphaNum(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        guard isAlphaNum(first) else { return false }
        while let b = iter.next() {
            guard isAlphaNum(b) || b == 0x2E || b == 0x5F || b == 0x2D else { return false }
        }
        return true
    }

    /// Read-local provider metadata is diagnostic only: never derive it from
    /// target/observedApplication, admit content with it, or retain it for a retry.
    private func diagnosticProviderApplicationId(for result: ReadResult, ticket: ReadTicket) -> String? {
        guard isAuthorized(for: ticket), clock.monotonicMs < ticket.deadlineMonotonicMs,
              result.captureStartMs >= 0, result.captureEndMs >= result.captureStartMs,
              result.captureEndMs <= clock.unixMs,
              result.reason != "application-excluded", result.reason?.hasPrefix("secure-input-") != true,
              result.diagnostic?.code != .secureField, result.diagnostic?.code != .applicationNotAllowed,
              result.diagnostic?.code != .browserExcluded, result.surfaceFailure != .securityExcluded,
              let app = result.diagnosticApplication ?? result.application,
              result.application == nil || result.application == app,
              app.processId > 0, !app.processStartTime.isEmpty, app.processStartTime.utf16.count <= 128,
              Self.isValidProviderApplicationId(app.applicationId),
              ApplicationPolicy.allows(app.applicationId, policy: ticket.policy),
              BrowserGate.allows(app.applicationId, policy: ticket.policy),
              ticket.hint == nil || ticket.hint?.application == app else { return nil }
        return app.applicationId
    }

    private func clearPrivateWindowActivitySuppression() {
        browserExcludedReportedEpoch = nil
        guard privateWindowActivitySuppressed else { return }
        privateWindowActivitySuppressed = false
        clearInputActivity()
    }

    /// Seals the prior context on transition into an excluded/private browser window
    /// and coalesces consecutive unchanged `browser-excluded` polls within the same
    /// sealed epoch (zero repeated epoch bumps, worker churn, dropped context frames,
    /// or duplicate gaps) while keeping `privateWindowActivitySuppressed` fail-closed.
    private func handleBrowserExcluded(retireInput: Bool, nextReadDue: Int64) {
        let alreadyLatched = privateWindowActivitySuppressed
            && browserExcludedReportedEpoch == captureEpoch
            && observedApplication == nil
            && workerIdentity == nil
            && target.unresolvedReason == "policy-boundary"
            && outstandingSurface == nil
            && pendingSurfaceAnchor == nil
            && pendingUnfocusedAnchor == nil
        if alreadyLatched {
            clearInputActivity()
            deduplicator.clearSnapshots()
            captureDiagnostics = nil
            menuTrackingUntilMs = nil
            pendingHint = nil
            dirtySince = nil
            nextReadFastOnly = false
            pendingSubmitFastRead = false
            reconcileBackedOff = false
            nextRead = nextReadDue
            return
        }
        // Seal the prior application/worker epoch cleanly (retiring any
        // input-bearing session worker via ACK handshake rather than SIGKILL
        // on the next epoch mismatch) so a missed NSWorkspace activation into
        // an Incognito browser cannot let clicks falsely switch off the prior
        // app and clear suppression.
        boundary("policy-boundary", endInput: false, retireInput: retireInput)
        guard lifecycle.isRunning else { return }
        privateWindowActivitySuppressed = true
        nextRead = nextReadDue
        // Establish before emit so any synchronous re-entrancy inside emit()
        // (e.g. reportBackpressure, pause, or boundary) clears the latch cleanly.
        let sealedEpoch = captureEpoch
        browserExcludedReportedEpoch = sealedEpoch
        observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"), preservingUnavailableState: true)
        guard lifecycle.isRunning, captureEpoch == sealedEpoch else { return }
        gap("policy-boundary", diagnostic: ReadDiagnostic(code: .browserExcluded), providerApplicationId: nil, preservingUnavailableState: true)
    }

    private func isVerifiedNonPrivateResult(_ result: ReadResult, policy: CapturePolicy, ticket: ReadTicket) -> Bool {
        guard result.reason != "application-excluded",
              result.diagnostic?.code != .browserExcluded,
              result.diagnostic?.code != .secureField,
              result.surfaceFailure != .securityExcluded else { return false }
        if let app = result.application ?? result.diagnosticApplication {
            guard ApplicationPolicy.allows(app.applicationId, policy: policy),
                  BrowserGate.allows(app.applicationId, policy: policy),
                  ticket.hint == nil || ticket.hint?.application == app else { return false }
        }
        if let privateState = result.privateState {
            guard ["normal", "user-authorized"].contains(privateState),
                  privateState != "user-authorized" || (policy.applicationScope == "denylist" && policy.allowBrowserContent == true) else {
                return false
            }
        }
        if result.nonPrivateWindowVerified == true { return true }
        if result.application != nil, result.privateState != nil { return true }
        return false
    }

    private func isTypedNegativeFocus(_ result: ReadResult) -> Bool {
        result.reason == "focus-unavailable" && result.diagnostic?.code == .focusedFieldUnavailable
            && result.application == nil && result.sessionIdentity == nil && result.text == nil
            && result.surface == nil && result.selection == nil && (result.inputRecords ?? []).isEmpty
            && (result.inputGaps ?? []).isEmpty && result.focusAbsent != true
            && (result.surfaceFailure == nil || result.surfaceFailure == .anchorUnavailable)
            && result.captureStartMs >= 0 && result.captureEndMs >= result.captureStartMs
            && result.captureEndMs <= clock.unixMs
    }

    private func isTypedNegativeApplication(_ result: ReadResult) -> Bool {
        result.reason == "policy-boundary" && result.diagnostic?.code == .applicationUnavailable
            && result.application == nil && result.sessionIdentity == nil && result.text == nil
            && result.surface == nil && result.selection == nil && (result.inputRecords ?? []).isEmpty
            && (result.inputGaps ?? []).isEmpty && result.focusAbsent != true && result.surfaceFailure == nil
            && result.enablement == nil && result.privateState == nil && result.observerStatus == nil
            && result.captureStartMs >= 0 && result.captureEndMs >= result.captureStartMs
            && result.captureEndMs <= clock.unixMs
    }

    private func scheduleNextAfterCompletion(isFastOnly: Bool) {
        if pendingSubmitFastRead, lifecycle.isRunning {
            pendingSubmitFastRead = false
            nextReadFastOnly = true
            nextRead = clock.monotonicMs
        } else if isFastOnly {
            nextRead = clock.monotonicMs + min(reconciliationSpacing, 200)
        } else {
            nextRead = clock.monotonicMs + reconciliationSpacing
        }
    }

    public func complete(_ result: ReadResult) {
        guard let ticket = outstanding, result.token == ticket.token else { return }
        outstanding = nil
        let priorUnchangedStreak = unchangedReconcileStreak
        unchangedReconcileStreak = 0
        reconcileBackedOff = false
        backpressureDuringComplete = false
        defer { inputActivitySinceReadLaunch = false }
        let isFastOnly = ticket.focusedFastOnly == true
        guard isAuthorized(for: ticket) else {
            nextReadFastOnly = false; pendingSubmitFastRead = false
            deduplicator.clearSnapshots(); gap("stale", diagnostic: ReadDiagnostic(code: .captureAuthorityChanged)); return
        }
        // A typed negative listener boundary carries no authority to accept
        // content and must not be lost behind a concurrent read deadline.
        if ticket.policy.inputText == true, let reason = result.reason,
           ["input-monitoring-required", "input-monitoring-disabled", "input-monitoring-unavailable", "input-session-boundary-requires-resume"].contains(reason) {
            inputSessionUnavailable(reason); return
        }

        // Fast negative-focus path admits no content or identity and avoids a
        // blocking desktop validation roundtrip that could mask an on-time failure.
        if isTypedNegativeFocus(result), clock.monotonicMs < ticket.deadlineMonotonicMs {
            if CollectorDebugTrace.enabled {
                var numbers = ["readRemainingMs": ticket.deadlineMonotonicMs - clock.monotonicMs]
                if let requestId = ticket.debugRequestId { numbers["requestId"] = requestId }
                CollectorDebugTrace.record("engine-negative-focus", numbers: numbers)
            }
            deduplicator.clearSnapshots(); clearInputActivity(); workerIdentity = nil; clearSurfaceState(cancelWorker: true)
            if isVerifiedNonPrivateResult(result, policy: ticket.policy, ticket: ticket),
               !environment.secureInputBlocked, desktop == .unlocked {
                clearPrivateWindowActivitySuppression()
            }
            pendingHint = nil; dirtySince = nil
            scheduleNextAfterCompletion(isFastOnly: isFastOnly)
            // One unavailable anchor, one state. No independent surface attempt
            // occurred; do not double count the same absence as another gap.
            reportUnavailable(result, unresolved: "focus-unavailable", gapReason: "read-error",
                              providerApplicationId: diagnosticProviderApplicationId(for: result, ticket: ticket))
            return
        }

        let negativeApplication = isTypedNegativeApplication(result)
        if !negativeApplication { deduplicator.clearUnavailable() }

        let fresh = environment.validateBeforeAccept()
        // Re-check lifecycle/epoch before acting on `fresh` so synchronous
        // re-entrancy inside `validateBeforeAccept()` can never resurrect a
        // stopped engine or overwrite an explicit pause via `expireRead`.
        guard !shouldExit, lifecycle.isRunning,
              ticket.captureEpoch == captureEpoch,
              ticket.policyRevision == policyRevision else {
            if !shouldExit {
                nextReadFastOnly = false; pendingSubmitFastRead = false
                deduplicator.clearSnapshots(); gap("stale", diagnostic: ReadDiagnostic(code: .captureAuthorityChanged))
            }
            return
        }
        if fresh.accessibility, environment.secureInputBlocked {
            guard clock.monotonicMs < ticket.deadlineMonotonicMs else { expireRead(ticket, reason: "stale"); return }
            desktop = fresh.desktop; secureInputDetected(); return
        }
        guard fresh.desktop == .unlocked, fresh.accessibility else {
            desktopChanged(fresh.desktop, accessibility: fresh.accessibility)
            return // Never publish a buffered worker reply across a new boundary.
        }
        // Fresh validation can itself consume time or close the authority epoch.
        guard isAuthorized(for: ticket) else {
            nextReadFastOnly = false; pendingSubmitFastRead = false
            deduplicator.clearSnapshots(); gap("stale", diagnostic: ReadDiagnostic(code: .captureAuthorityChanged)); return
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            expireRead(ticket, reason: "stale"); return
        }

        scheduleNextAfterCompletion(isFastOnly: isFastOnly)

        if result.reason == "session-app-changed" {
            boundary("focus-unavailable", endInput: false, retireInput: ticket.policy.inputText == true, preservePrivateWindowSuppression: privateWindowActivitySuppressed)
            guard lifecycle.isRunning else { return }
            schedule()
            return
        }
        if result.reason == "application-excluded" {
            // Advance captureEpoch through boundary() so a subsequent allowed app
            // never inherits the prior app's applicationAnchor epoch without
            // emitting any context.changed or gap observation for the excluded app.
            boundary("policy-boundary", endInput: false, retireInput: ticket.policy.inputText == true)
            nextRead = clock.monotonicMs + reconciliationSpacing
            return // Blacklisted apps produce no context or attributed gap.
        }
        if result.diagnostic?.code != .browserExcluded, let enablement = result.enablement {
            captureDiagnostics = WireEnvelopeBuilder.captureDiagnostics(enablement: enablement, observerStatus: result.observerStatus)
        }
        if result.reason == "secure-input-active" || result.reason == "secure-input-indicated" {
            secureInputDetected(); return
        }
        if let reason = result.reason, reason.hasPrefix("input-monitoring-") {
            let fixed = Self.canonicalInputSessionFailures.contains(reason) ? reason : "input-monitoring-unavailable"
            lifecycle = .paused(.latched(primaryReason: nil))
            boundary("policy-boundary")
            stateMessage("input", fixed); return
        }
        if negativeApplication {
            nextReadFastOnly = false; pendingSubmitFastRead = false
            nextRead = clock.monotonicMs + reconciliationSpacing
            deduplicator.clearSnapshots(); clearInputActivity(); workerIdentity = nil; clearSurfaceState(cancelWorker: true)
            pendingHint = nil; dirtySince = nil
            reportUnavailable(result, unresolved: "policy-boundary", gapReason: "policy-boundary",
                              providerApplicationId: diagnosticProviderApplicationId(for: result, ticket: ticket))
            return
        }

        let delegatedSurface = ticket.skipSurface == true
        let surfaceRequested = !isFastOnly && (ticket.policy.captureScope == "region" || ticket.policy.captureScope == "window")
        let providerAppId = diagnosticProviderApplicationId(for: result, ticket: ticket)
        func reportSurfaceFailure() {
            guard surfaceRequested, result.surface == nil, let failure = result.surfaceFailure,
                  let code = ReadDiagnostic.Code(rawValue: failure.rawValue) else { return }
            gap(failure.gapReason, diagnostic: ReadDiagnostic(code: code), providerApplicationId: providerAppId)
        }

        guard let app = result.application,
              ApplicationPolicy.allows(app.applicationId, policy: ticket.policy),
              BrowserGate.allows(app.applicationId, policy: ticket.policy),
              result.captureEndMs >= result.captureStartMs,
              result.validWindowOnlyChannels(policy: ticket.policy, delegatedSurface: delegatedSurface),
              result.text.map({ validRead($0, policy: ticket.policy) }) != false,
              result.text != nil || (!delegatedSurface && result.surface != nil) || result.selection != nil || !(result.inputRecords ?? []).isEmpty || (ticket.policy.inputText == true && result.sessionIdentity != nil) || (delegatedSurface && result.surfaceAnchor != nil && result.surfaceAnchor?.application == app && result.surfaceAnchor?.sessionIdentity == result.sessionIdentity && result.surfaceAnchor?.focusAbsent == (result.focusAbsent == true)),
              ticket.hint == nil || ticket.hint?.application == app else {
            deduplicator.clearSnapshots()
            let reason = result.reason ?? "read-error"
            if reason == "policy-boundary" && result.diagnostic?.code == .browserExcluded {
                handleBrowserExcluded(
                    retireInput: ticket.policy.inputText == true,
                    nextReadDue: clock.monotonicMs + reconciliationSpacing
                )
                return
            }
            if isVerifiedNonPrivateResult(result, policy: ticket.policy, ticket: ticket) {
                clearPrivateWindowActivitySuppression()
            }
            if reason == "focus-unavailable" || reason == "policy-boundary" {
                workerIdentity = nil
                clearSurfaceState(cancelWorker: true)
                focusGeneration += 1
                target = .unresolved(reason: reason == "policy-boundary" ? "policy-boundary" : "focus-unavailable")
                observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"))
            } else {
                // Cancel stale/in-flight surface work on any Pipe A read failure
                // (e.g. `.focusChanged`, `.securityExcluded`, or read-error).
                cancelPendingAndOutstandingSurface(clearPendingUnfocused: true)
            }
            gap(["policy-boundary", "stale", "timeout", "budget", "desktop-unavailable"].contains(reason) ? reason : "read-error",
                diagnostic: result.diagnostic, providerApplicationId: providerAppId)
            let sameSecurityExclusion = result.surfaceFailure == .securityExcluded &&
                (result.diagnostic?.code == .browserExcluded || result.diagnostic?.code == .secureField)
            if !(reason == "stale" && result.diagnostic?.code == .focusChanged),
               !sameSecurityExclusion,
               result.diagnostic?.code.rawValue != result.surfaceFailure?.rawValue {
                reportSurfaceFailure()
            }
            return
        }

        let previousObservedApplication = observedApplication
        if let known = observedApplication, known != app {
            // Missed activation: an AX reconciliation must not leave the prior app's bucket alive.
            let due = nextRead
            if ticket.policy.inputText == true {
                boundary("focus-unavailable", endInput: false, retireInput: true); nextRead = due; return
            }
            boundary("focus-unavailable", endInput: false)
            nextRead = due
        }
        observedApplication = app

        // P1-4: Unfocused window delegated to `SurfaceReadWorker`. Never advance
        // `focusGeneration` or kill an in-flight `SurfaceReadWorker` when a second
        // fast read observes the same pending or already-promoted unfocused window.
        if delegatedSurface, result.focusAbsent == true, let anchor = result.surfaceAnchor {
            let privateState = result.privateState ?? (BrowserGate.isKnownBrowser(app.applicationId) ? "user-authorized" : "normal")
            guard isAllowedPrivateState(privateState, applicationId: app.applicationId, policy: ticket.policy),
                  anchor.privateState == privateState else {
                deduplicator.clearSnapshots(); clearSurfaceState(cancelWorker: true); return
            }
            clearPrivateWindowActivitySuppression()
            let alreadyPromoted = workerIdentity == anchor.sessionIdentity && target.isResolved
            let matchesPending = pendingUnfocusedAnchor?.sessionIdentity == anchor.sessionIdentity
            if alreadyPromoted {
                pendingUnfocusedAnchor = nil
                queueSurfaceRead(anchor: anchor, isNewFocusOrWindow: false, deferForTyping: false, launchImmediately: false)
            } else if matchesPending {
                pendingUnfocusedAnchor = anchor
                queueSurfaceRead(anchor: anchor, isNewFocusOrWindow: false, deferForTyping: false, launchImmediately: false)
            } else {
                // Keep prior resolved deduplicator & timestamp fence intact until
                // the pending unfocused window is actually promoted on valid surface.
                // P0-3: Preserve drift budget if the same unfocused sessionIdentity is re-aligning.
                if surfaceDriftSessionId != anchor.sessionIdentity {
                    surfaceDriftSessionId = nil
                    surfaceDriftRealignCount = 0
                }
                if outstandingSurface != nil {
                    outstandingSurface = nil
                    environment.cancelSurfaceRead()
                } else if previousObservedApplication == app {
                    environment.resetSurfaceWorker(for: app, policy: ticket.policy, policyRevision: policyRevision, captureEpoch: captureEpoch)
                } else {
                    environment.cancelSurfaceRead()
                }
                pendingUnfocusedAnchor = anchor
                noteUserInteraction()
                typingQuietUntilMs = 0
                motionQuietUntilMs = 0
                discreteSettleUntilMs = 0
                queueSurfaceRead(anchor: anchor, isNewFocusOrWindow: true, deferForTyping: false, launchImmediately: false)
            }
            emitInputGaps(result: result, ticket: ticket, providerApplicationId: providerAppId)
            let eligibleForBackoff = !fixture &&
                ticket.policy.usesSessionWorker &&
                !isFastOnly &&
                !pendingSubmitFastRead &&
                !nextReadFastOnly &&
                alreadyPromoted &&
                !inputActivitySinceReadLaunch &&
                !backpressureDuringComplete &&
                (result.inputGaps ?? []).isEmpty &&
                lifecycle.isRunning
            var scheduledSpacing = reconciliationSpacing
            if eligibleForBackoff && !lastSurfaceChanged {
                unchangedReconcileStreak = min(4, priorUnchangedStreak + 1)
                scheduledSpacing = max(scheduledSpacing, idleReconciliationSpacing)
            }
            if eligibleForBackoff {
                scheduledSpacing = max(scheduledSpacing, unattendedReconciliationSpacing(now: clock.monotonicMs))
            }
            if scheduledSpacing > reconciliationSpacing {
                reconcileBackedOff = true
                nextRead = clock.monotonicMs + scheduledSpacing
            }
            // Launch after complete() finishes all state updates (non-reentrant).
            launchPendingSurfaceIfReady()
            return
        }

        // Stable identities are accepted only from the same worker-owned AX
        // equality epoch while target remains resolved. Legacy one-shot workers always rebaseline.
        let seqBefore = seq
        let changed = result.sessionIdentity == nil || result.sessionIdentity != workerIdentity || !target.isResolved
        let hadPendingUnfocused = pendingUnfocusedAnchor != nil
        pendingUnfocusedAnchor = nil
        currentFocusAbsent = false
        if !changed && hadPendingUnfocused {
            if outstandingSurface?.ticket.anchor.focusAbsent == true {
                outstandingSurface = nil
                environment.cancelSurfaceRead()
            }
            if pendingSurfaceAnchor?.focusAbsent == true {
                pendingSurfaceAnchor = nil
                pendingSurfaceAllowDeferral = false
                surfaceLaunchDueMs = nil
                surfaceDeferredSinceMs = nil
                surfaceReapBackoffUntilMs = 0
            }
        }
        if changed {
            deduplicator.clearSnapshots()
            noteUserInteraction()
            foregroundGeneration += 1
            focusGeneration += 1
            if surfaceDriftSessionId != result.sessionIdentity {
                surfaceDriftSessionId = nil
                surfaceDriftRealignCount = 0
            }
            lastEmittedEvidenceEndMs = 0
            backwardReadRealignUsed = false
            pendingSurfaceAnchor = nil
            pendingSurfaceAllowDeferral = false
            surfaceLaunchDueMs = nil
            surfaceDeferredSinceMs = nil
            surfaceReapBackoffUntilMs = 0
            typingQuietUntilMs = 0
            motionQuietUntilMs = 0
            discreteSettleUntilMs = 0
            if delegatedSurface {
                if outstandingSurface != nil {
                    outstandingSurface = nil
                    environment.cancelSurfaceRead()
                } else if previousObservedApplication == app {
                    // P1-5: In-place reset on idle intra-app focus switch avoids posix_spawn churn.
                    environment.resetSurfaceWorker(for: app, policy: ticket.policy, policyRevision: policyRevision, captureEpoch: captureEpoch)
                } else {
                    environment.cancelSurfaceRead()
                }
            }
        }
        workerIdentity = result.sessionIdentity
        snapshotSerial += 1
        let windowId = result.sessionIdentity?.windowId ?? UUID().uuidString
        let nodeId = result.sessionIdentity?.nodeId ?? UUID().uuidString
        target = .resolved(
            deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId,
            application: app, windowId: windowId,
            windowGeneration: result.sessionIdentity?.windowGeneration ?? foregroundGeneration
        )
        if changed {
            observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus"), eventTime: result.captureStartMs)
        }

        let privateState = result.privateState ?? (BrowserGate.isKnownBrowser(app.applicationId) ? "user-authorized" : "normal")
        guard isAllowedPrivateState(privateState, applicationId: app.applicationId, policy: ticket.policy) else {
            deduplicator.clearSnapshots(); clearSurfaceState(cancelWorker: true); return
        }
        clearPrivateWindowActivitySuppression()
        let gate = ContentGate(secure: ticket.policy.contentGateSecure, privateState: privateState, policyRevision: policyRevision)

        let emittedInput = emitInputRecords(result: result, ticket: ticket, app: app, privateState: privateState)
        if emittedInput {
            noteUserInteraction()
        }
        // P1-3 symmetric monotonic fence: if a concurrent Pipe B surface.snapshot
        // landed with a slightly newer captureEndMs while this Pipe A read was in
        // flight on the same focus, do not emit a backward-timestamp text/selection
        // snapshot that would clear EvidenceCorrelator; schedule an immediate fresh read.
        let backwardSameSurfaceRead = !changed && delegatedSurface && result.captureEndMs < lastEmittedEvidenceEndMs
        let textOutcome: (cleared: Bool, emitted: Bool)
        let selectionOutcome: (cleared: Bool, emitted: Bool)
        let clearedSurface: Bool
        if backwardSameSurfaceRead {
            textOutcome = (false, false)
            selectionOutcome = (false, false)
            clearedSurface = false
            // Pull nextRead forward at most once when wall clock has caught up
            // (real Pipe A/B race); never spin at 0ms under an NTP clock rollback.
            if (result.text != nil || result.selection != nil),
               lifecycle.isRunning,
               clock.unixMs >= lastEmittedEvidenceEndMs,
               !backwardReadRealignUsed {
                backwardReadRealignUsed = true
                nextRead = min(nextRead ?? clock.monotonicMs, clock.monotonicMs)
            }
        } else {
            backwardReadRealignUsed = false
            textOutcome = emitTextChannel(result: result, nodeId: nodeId, gate: gate)
            clearedSurface = delegatedSurface ? false : emitSurfaceChannel(result: result, ticket: ticket, isFastOnly: isFastOnly, gate: gate)
            selectionOutcome = emitSelectionChannel(result: result, ticket: ticket, isFastOnly: isFastOnly, gate: gate)
            if ticket.policy.inputText != true && (textOutcome.emitted || selectionOutcome.emitted) {
                noteUserInteraction()
            }
        }
        var queuedDelegatedSurface = false
        if delegatedSurface {
            let hadContentMutation = emittedInput || textOutcome.emitted || selectionOutcome.emitted
            if hadContentMutation && !changed && !hadPendingUnfocused {
                noteTypingActivity(now: clock.monotonicMs)
            }
            if !isFastOnly && !backwardSameSurfaceRead {
                if let anchor = result.surfaceAnchor,
                   anchor.focusAbsent == false,
                   anchor.application == app,
                   anchor.sessionIdentity == result.sessionIdentity,
                   anchor.privateState == privateState {
                    queueSurfaceRead(
                        anchor: anchor,
                        isNewFocusOrWindow: changed || hadPendingUnfocused,
                        deferForTyping: hadContentMutation && !changed && !hadPendingUnfocused,
                        launchImmediately: false
                    )
                    queuedDelegatedSurface = true
                } else {
                    pendingSurfaceAnchor = nil
                    pendingSurfaceAllowDeferral = false
                    surfaceLaunchDueMs = nil
                    surfaceDeferredSinceMs = nil
                    surfaceReapBackoffUntilMs = 0
                    _ = deduplicator.clearSurfaceChannel()
                    if result.surfaceFailure == .securityExcluded
                        || result.diagnostic?.code == .surfaceSecurityExcluded
                        || result.diagnostic?.code == .secureField {
                        lastSurfaceChanged = true
                        if outstandingSurface != nil {
                            outstandingSurface = nil
                            environment.cancelSurfaceRead()
                        }
                    }
                    reportSurfaceFailure()
                }
            }
        } else {
            reportSurfaceFailure()
            if result.focusAbsent == true && result.surface == nil {
                // Only emit focused-field-unavailable when window surface capture also
                // failed; a successful window-only snapshot is normal.
                gap("read-error", diagnostic: ReadDiagnostic(code: .focusedFieldUnavailable), providerApplicationId: providerAppId)
            }
        }
        emitInputGaps(result: result, ticket: ticket, providerApplicationId: providerAppId)
        let emittedAnyObservation = seq > seqBefore
        let clearedAnyChannel = textOutcome.cleared || clearedSurface || selectionOutcome.cleared
        let eligibleForBackoff = !fixture &&
            ticket.policy.usesSessionWorker &&
            !isFastOnly &&
            !pendingSubmitFastRead &&
            !nextReadFastOnly &&
            !changed &&
            !backwardSameSurfaceRead &&
            !inputActivitySinceReadLaunch &&
            !backpressureDuringComplete &&
            result.reason == nil &&
            result.surfaceFailure == nil &&
            (result.inputRecords ?? []).isEmpty &&
            (result.inputGaps ?? []).isEmpty &&
            lifecycle.isRunning
        let canStepUpIdleBackoff = eligibleForBackoff &&
            !emittedAnyObservation &&
            !clearedAnyChannel &&
            (!delegatedSurface || !lastSurfaceChanged)
        var scheduledSpacing = reconciliationSpacing
        if canStepUpIdleBackoff {
            unchangedReconcileStreak = min(4, priorUnchangedStreak + 1)
            scheduledSpacing = max(scheduledSpacing, idleReconciliationSpacing)
        }
        if eligibleForBackoff,
           !clearedAnyChannel,
           (ticket.policy.inputText == true || (!textOutcome.emitted && !selectionOutcome.emitted)) {
            scheduledSpacing = max(scheduledSpacing, unattendedReconciliationSpacing(now: clock.monotonicMs))
        }
        if scheduledSpacing > reconciliationSpacing {
            reconcileBackedOff = true
            nextRead = clock.monotonicMs + scheduledSpacing
        }
        if queuedDelegatedSurface {
            // Launch after complete() has finished emitting all Pipe A observations
            // and updating schedules (`launchSurface` is strictly non-reentrant).
            launchPendingSurfaceIfReady()
        }
    }

    /// Admits or rejects an asynchronous `SurfaceReadResponse` from `SurfaceReadWorker`.
    /// Enforces P0-2 dual-pipe priority draining, P0-3 drift re-align budget,
    /// P1-3 EvidenceCorrelator monotonic timestamp fencing, and P1-4 unfocused promotion.
    public func completeSurface(_ response: SurfaceReadResponse) {
        guard let initialPending = outstandingSurface, initialPending.ticket.token == response.token else { return }
        // P0-2: Synchronously drain higher-priority Pipe A (`InputSessionWorker` +
        // `InputActivityMonitor`) before admitting any Pipe B surface payload.
        environment.drainInputWorkerBeforeSurfaceAccept()
        let pending: PendingSurfaceRead
        let invalidatedBySameStampContent: Bool
        if let current = outstandingSurface, current.ticket.token == response.token {
            outstandingSurface = nil
            pending = current
            invalidatedBySameStampContent = false
        } else if isSurfaceSecurityBoundary(response) {
            // Preserve delivered Pipe B security/privacy boundaries when Pipe A
            // only invalidated the in-flight surface via same-stamp content mutation.
            pending = initialPending
            invalidatedBySameStampContent = true
        } else {
            return
        }

        let ticket = pending.ticket
        let anchor = ticket.anchor
        guard !shouldExit, lifecycle.isRunning, desktop == .unlocked,
              clock.monotonicMs < leaseUntil,
              ticket.captureEpoch == captureEpoch,
              ticket.policyRevision == policyRevision,
              anchor.stamp == currentStamp,
              observedApplication == anchor.application else { return }

        let isUnfocused = anchor.focusAbsent
        func stillOwnsAnchorIdentity() -> Bool {
            if isUnfocused {
                return pendingUnfocusedAnchor?.sessionIdentity == anchor.sessionIdentity
                    || (pendingUnfocusedAnchor == nil && workerIdentity == anchor.sessionIdentity && target.isResolved)
            }
            return pendingUnfocusedAnchor == nil && workerIdentity == anchor.sessionIdentity && target.isResolved
        }
        guard stillOwnsAnchorIdentity() else { return }

        let fresh = environment.validateBeforeAccept()
        guard !shouldExit, lifecycle.isRunning,
              ticket.captureEpoch == captureEpoch,
              ticket.policyRevision == policyRevision,
              anchor.stamp == currentStamp else { return }
        if fresh.accessibility, environment.secureInputBlocked {
            desktop = fresh.desktop
            secureInputDetected()
            return
        }
        guard fresh.desktop == .unlocked, fresh.accessibility else {
            desktopChanged(fresh.desktop, accessibility: fresh.accessibility)
            return
        }
        // Re-verify mutable anchor ownership & lease after synchronous validateBeforeAccept().
        guard desktop == .unlocked,
              observedApplication == anchor.application,
              stillOwnsAnchorIdentity() else { return }
        guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }

        // Security/privacy boundaries discovered independently by SurfaceReadWorker
        // ALWAYS outrank read deadline, same-stamp content invalidation, and timestamps.
        if response.secureInputDetected == true || response.reason?.hasPrefix("secure-input-") == true {
            secureInputDetected()
            return
        }
        if response.reason == "application-excluded" || response.diagnostic?.code == .applicationNotAllowed {
            boundary("policy-boundary", endInput: false, retireInput: ticket.policy.inputText == true)
            guard lifecycle.isRunning else { return }
            nextRead = clock.monotonicMs + reconciliationSpacing
            return
        }
        if response.privateWindowBlocked == true || response.diagnostic?.code == .browserExcluded {
            let baseDue = clock.monotonicMs + reconciliationSpacing
            let due = min(nextRead ?? baseDue, baseDue)
            handleBrowserExcluded(retireInput: ticket.policy.inputText == true, nextReadDue: due)
            return
        }
        if response.surfaceFailure == .securityExcluded
            || response.diagnostic?.code == .surfaceSecurityExcluded
            || response.diagnostic?.code == .secureField {
            cancelPendingAndOutstandingSurface(clearPendingUnfocused: false)
            _ = deduplicator.clearSurfaceChannel()
            lastSurfaceChanged = true
            resetIdleReconcileBackoff(accelerateIfDelayed: true)
            closePendingUnfocusedTargetIfStale(for: anchor)
            let isSurfaceExcluded = response.surfaceFailure == .securityExcluded
                || response.diagnostic?.code == .surfaceSecurityExcluded
            let code: ReadDiagnostic.Code = isSurfaceExcluded ? .surfaceSecurityExcluded : .secureField
            gap("policy-boundary", diagnostic: ReadDiagnostic(code: code), providerApplicationId: nil)
            return
        }

        // Non-security payloads invalidated by Pipe A during priority drain stop here.
        guard !invalidatedBySameStampContent else { return }

        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            expireSurfaceRead(ticket)
            return
        }

        // P1-3: Drop late surface frames invalidated by fresher input/text/selection
        // content or whose end timestamp would invert EvidenceCorrelator ordering.
        // Pending unfocused promotions advance `focusGeneration` below and start a fresh timeline.
        let isPendingUnfocusedPromotion = isUnfocused && (workerIdentity != anchor.sessionIdentity || !target.isResolved)
        if pending.inputContentVersion != inputContentVersion
            || (!isPendingUnfocusedPromotion && response.captureEndMs < lastEmittedEvidenceEndMs) {
            lastSurfaceChanged = true
            resetIdleReconcileBackoff(accelerateIfDelayed: true)
            return
        }

        // P0-3: Handle anchor drift with a strict cap of 1 immediate re-align per
        // `sessionIdentity` to prevent dynamic window titles from ping-ponging.
        if response.anchorDrifted == true {
            lastSurfaceChanged = true
            let sameDriftSession = surfaceDriftSessionId == anchor.sessionIdentity
            let alreadyRealigned = sameDriftSession && surfaceDriftRealignCount >= 1
            if !alreadyRealigned {
                if isUnfocused, pendingUnfocusedAnchor?.sessionIdentity == anchor.sessionIdentity {
                    pendingUnfocusedAnchor = nil
                }
                unchangedReconcileStreak = 0
                surfaceDriftSessionId = anchor.sessionIdentity
                surfaceDriftRealignCount = sameDriftSession ? (surfaceDriftRealignCount + 1) : 1
                if outstanding == nil, lifecycle.isRunning {
                    nextRead = min(nextRead ?? clock.monotonicMs, clock.monotonicMs)
                }
            } else {
                closePendingUnfocusedTargetIfStale(for: anchor)
                resetIdleReconcileBackoff(accelerateIfDelayed: true)
            }
            return
        }

        guard response.captureEndMs <= clock.unixMs,
              response.validSurface(
                  policy: ticket.policy,
                  expectedApplication: anchor.application,
                  expectedIdentity: anchor.sessionIdentity,
                  expectedFocusAbsent: isUnfocused,
                  expectedPrivateState: anchor.privateState
              ),
              let surface = response.surface,
              !isUnfocused || (!surface.nodes.isEmpty && surface.nodes.allSatisfy({ $0.focused != true })) else {
            _ = deduplicator.clearSurfaceChannel()
            lastSurfaceChanged = true
            resetIdleReconcileBackoff(accelerateIfDelayed: true)
            closePendingUnfocusedTargetIfStale(for: anchor)
            let providerAppId = surfaceProviderApplicationId(for: anchor, response: response)
            var emittedCode: ReadDiagnostic.Code?
            if let failure = response.surfaceFailure, let code = ReadDiagnostic.Code(rawValue: failure.rawValue) {
                emittedCode = code
                gap(failure.gapReason, diagnostic: ReadDiagnostic(code: code), providerApplicationId: providerAppId)
            } else if let diagnostic = response.diagnostic {
                emittedCode = diagnostic.code
                let reason = ["policy-boundary", "stale", "timeout", "budget", "desktop-unavailable"].contains(response.reason ?? "")
                    ? response.reason! : "read-error"
                gap(reason, diagnostic: diagnostic, providerApplicationId: providerAppId)
            }
            if isUnfocused, response.surfaceFailure != .securityExcluded, emittedCode == nil {
                gap("read-error", diagnostic: ReadDiagnostic(code: .focusedFieldUnavailable), providerApplicationId: providerAppId)
            }
            return
        }

        guard isAllowedPrivateState(anchor.privateState, applicationId: anchor.application.applicationId, policy: ticket.policy) else {
            _ = deduplicator.clearSurfaceChannel()
            return
        }

        if isUnfocused, (workerIdentity != anchor.sessionIdentity || !target.isResolved) {
            deduplicator.clearSnapshots()
            lastEmittedEvidenceEndMs = 0
            foregroundGeneration += 1
            focusGeneration += 1
            workerIdentity = anchor.sessionIdentity
            pendingUnfocusedAnchor = nil
            currentFocusAbsent = true
            target = .resolved(
                deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId,
                application: anchor.application, windowId: anchor.sessionIdentity.windowId,
                windowGeneration: anchor.sessionIdentity.windowGeneration
            )
            observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus"), eventTime: response.captureStartMs)
        } else if isUnfocused {
            pendingUnfocusedAnchor = nil
            currentFocusAbsent = true
        }

        let gate = ContentGate(secure: ticket.policy.contentGateSecure, privateState: anchor.privateState, policyRevision: policyRevision)
        let emitted = emitSurfaceSnapshot(
            surface: surface,
            focusAbsent: isUnfocused,
            captureStartMs: response.captureStartMs,
            captureEndMs: response.captureEndMs,
            gate: gate
        )
        if emitted {
            lastEmittedEvidenceEndMs = max(lastEmittedEvidenceEndMs, response.captureEndMs)
            lastSurfaceChanged = true
            if isUnattended(now: clock.monotonicMs) {
                unchangedReconcileStreak = 0
            } else {
                resetIdleReconcileBackoff(accelerateIfDelayed: true)
            }
        } else {
            lastSurfaceChanged = false
        }
    }

    // MARK: - Per-Channel Emitters

    @discardableResult
    private func emitInputRecords(result: ReadResult, ticket: ReadTicket, app: ApplicationIdentity, privateState: String) -> Bool {
        guard ticket.policy.inputText == true, let identity = result.sessionIdentity else { return false }
        var emittedAny = false
        for record in (result.inputRecords ?? []).sorted(by: { $0.intervalEndMs < $1.intervalEndMs }).prefix(4) where record.isValid {
            guard record.context.target.application == app, record.context.surfaceId == identity.surfaceId,
                  record.context.target.windowId == identity.windowId, record.context.target.windowGeneration == identity.windowGeneration,
                  record.context.fieldSecurityMode == ticket.policy.fieldSecurityMode, record.context.privateState.rawValue == privateState,
                  record.context.captureEpoch == captureEpoch,
                  record.context.policyRevision == policyRevision, record.context.foregroundGeneration == foregroundGeneration,
                  record.context.focusGeneration == focusGeneration, record.context.target.deviceId == deviceId,
                  record.context.target.osSessionId == osSessionId, record.context.target.desktopId == desktopId else { continue }
            observation(record.payload(), eventTime: record.intervalEndMs, eventTarget: record.context.target.json, eventStamp: record.context.stamp)
            lastEmittedEvidenceEndMs = max(lastEmittedEvidenceEndMs, record.intervalEndMs)
            emittedAny = true
        }
        if emittedAny {
            invalidateOutstandingSurface()
        }
        return emittedAny
    }

    private func emitTextChannel(result: ReadResult, nodeId: String, gate: ContentGate) -> (cleared: Bool, emitted: Bool) {
        guard let read = result.text else {
            return (deduplicator.clearTextChannel(), false)
        }
        let monotonicNow = clock.monotonicMs
        let nextSeq = seq + 1
        let shouldEmit = deduplicator.shouldEmitText(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: currentStamp,
            nodeId: nodeId,
            fixture: fixture,
            read: read,
            captureStartMs: result.captureStartMs,
            captureEndMs: result.captureEndMs,
            monotonicMs: monotonicNow,
            gate: gate,
            buildExactMessage: {
                let payload = WireEnvelopeBuilder.textSnapshotPayload(
                    snapshotSerial: self.snapshotSerial,
                    nodeId: nodeId,
                    fixture: self.fixture,
                    read: read,
                    captureStartMs: result.captureStartMs,
                    captureEndMs: result.captureEndMs,
                    gate: gate
                )
                return WireEnvelopeBuilder.observationMessage(
                    instanceId: self.instanceId,
                    seq: nextSeq,
                    eventTimeMs: result.captureEndMs,
                    monotonicMs: monotonicNow,
                    target: self.target.json,
                    stamp: self.currentStamp.json,
                    payload: payload
                )
            }
        )
        if shouldEmit {
            let payload = WireEnvelopeBuilder.textSnapshotPayload(
                snapshotSerial: snapshotSerial,
                nodeId: nodeId,
                fixture: fixture,
                read: read,
                captureStartMs: result.captureStartMs,
                captureEndMs: result.captureEndMs,
                gate: gate
            )
            observation(payload, eventTime: result.captureEndMs)
            lastEmittedEvidenceEndMs = max(lastEmittedEvidenceEndMs, result.captureEndMs)
            invalidateOutstandingSurface()
            return (false, true)
        }
        return (false, false)
    }

    private func emitSurfaceSnapshot(
        surface: SurfaceReadResult,
        focusAbsent: Bool,
        captureStartMs: Int64,
        captureEndMs: Int64,
        gate: ContentGate
    ) -> Bool {
        let monotonicNow = clock.monotonicMs
        let nextSeq = seq + 1
        switch deduplicator.decideSurface(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: currentStamp,
            focusAbsent: focusAbsent,
            fixture: fixture,
            surface: surface,
            captureStartMs: captureStartMs,
            captureEndMs: captureEndMs,
            monotonicMs: monotonicNow,
            gate: gate,
            motionActive: monotonicNow < motionQuietUntilMs,
            buildExactMessage: {
                let payload = WireEnvelopeBuilder.surfaceSnapshotPayload(
                    surface: surface,
                    fixture: self.fixture,
                    captureStartMs: captureStartMs,
                    captureEndMs: captureEndMs,
                    gate: gate,
                    rebaseDiffToFull: false
                )
                return WireEnvelopeBuilder.observationMessage(
                    instanceId: self.instanceId,
                    seq: nextSeq,
                    eventTimeMs: captureEndMs,
                    monotonicMs: monotonicNow,
                    target: self.target.json,
                    stamp: self.currentStamp.json,
                    payload: payload
                )
            }
        ) {
        case .skip:
            return false
        case .emit(let rebaseDiffToFull):
            let payload = WireEnvelopeBuilder.surfaceSnapshotPayload(
                surface: surface,
                fixture: fixture,
                captureStartMs: captureStartMs,
                captureEndMs: captureEndMs,
                gate: gate,
                rebaseDiffToFull: rebaseDiffToFull
            )
            observation(payload, eventTime: captureEndMs)
            return true
        }
    }

    private func emitSurfaceChannel(result: ReadResult, ticket: ReadTicket, isFastOnly: Bool, gate: ContentGate) -> Bool {
        guard let surface = result.surface, result.validSurface(policy: ticket.policy) else {
            if !isFastOnly { return deduplicator.clearSurfaceChannel() }
            return false
        }
        if emitSurfaceSnapshot(
            surface: surface,
            focusAbsent: result.focusAbsent == true,
            captureStartMs: result.captureStartMs,
            captureEndMs: result.captureEndMs,
            gate: gate
        ) {
            lastEmittedEvidenceEndMs = max(lastEmittedEvidenceEndMs, result.captureEndMs)
        }
        return false
    }

    private func emitSelectionChannel(result: ReadResult, ticket: ReadTicket, isFastOnly: Bool, gate: ContentGate) -> (cleared: Bool, emitted: Bool) {
        guard let selection = result.selection, let identity = result.sessionIdentity,
              ticket.policy.selectionCapture == true,
              selection.text.utf16.count <= ticket.policy.maxTextCodeUnits,
              selection.rangeStart >= 0 else {
            if !isFastOnly { return (deduplicator.clearSelectionChannel(), false) }
            return (false, false)
        }
        let monotonicNow = clock.monotonicMs
        let nextSeq = seq + 1
        let shouldEmit = deduplicator.shouldEmitSelection(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: currentStamp,
            surfaceId: identity.surfaceId,
            fixture: fixture,
            selection: selection,
            captureStartMs: result.captureStartMs,
            captureEndMs: result.captureEndMs,
            monotonicMs: monotonicNow,
            gate: gate,
            buildExactMessage: {
                let payload = WireEnvelopeBuilder.selectionSnapshotPayload(
                    surfaceId: identity.surfaceId,
                    fixture: self.fixture,
                    selection: selection,
                    captureStartMs: result.captureStartMs,
                    captureEndMs: result.captureEndMs,
                    gate: gate
                )
                return WireEnvelopeBuilder.observationMessage(
                    instanceId: self.instanceId,
                    seq: nextSeq,
                    eventTimeMs: result.captureEndMs,
                    monotonicMs: monotonicNow,
                    target: self.target.json,
                    stamp: self.currentStamp.json,
                    payload: payload
                )
            }
        )
        if shouldEmit {
            let payload = WireEnvelopeBuilder.selectionSnapshotPayload(
                surfaceId: identity.surfaceId,
                fixture: fixture,
                selection: selection,
                captureStartMs: result.captureStartMs,
                captureEndMs: result.captureEndMs,
                gate: gate
            )
            observation(payload, eventTime: result.captureEndMs)
            lastEmittedEvidenceEndMs = max(lastEmittedEvidenceEndMs, result.captureEndMs)
            invalidateOutstandingSurface()
            return (false, true)
        }
        return (false, false)
    }

    // MARK: - Unavailable & Observation Helpers

    private func reportUnavailable(_ result: ReadResult, unresolved: String, gapReason: String, providerApplicationId: String?) {
        browserExcludedReportedEpoch = nil
        // Compare before advancing a real unresolved boundary. Otherwise our own
        // per-poll focusGeneration increment would manufacture a state change.
        if deduplicator.isDuplicateUnavailable(
            target: target, stamp: currentStamp, result: result,
            unresolved: unresolved, providerApplicationId: providerApplicationId
        ) { return }
        deduplicator.clearUnavailable()
        let changed = target.unresolvedReason != unresolved
        if changed {
            focusGeneration += 1
            target = .unresolved(reason: unresolved)
        }
        // Cache the published stamp, not its pre-context predecessor. Establish
        // before emit so a synchronous dirty/backpressure/boundary clears it.
        deduplicator.rememberUnavailable(
            target: target, stamp: currentStamp, result: result,
            unresolved: unresolved, providerApplicationId: providerApplicationId
        )
        if changed {
            observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"), preservingUnavailableState: true)
        }
        gap(gapReason, diagnostic: result.diagnostic, providerApplicationId: providerApplicationId, preservingUnavailableState: true)
    }

    public func reportBackpressure() {
        backpressureDuringComplete = true
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
        deduplicator.clearSnapshots()
        gap("backpressure")
    }

    private func gap(_ reason: String, diagnostic: ReadDiagnostic? = nil, providerApplicationId: String? = nil, preservingUnavailableState: Bool = false) {
        observation(
            WireEnvelopeBuilder.gapPayload(reason: reason, diagnostic: diagnostic, providerApplicationId: providerApplicationId),
            preservingUnavailableState: preservingUnavailableState
        )
    }

    private func observation(_ payload: JSONValue, eventTime: Int64? = nil, eventTarget: JSONValue? = nil, eventStamp: JSONValue? = nil, preservingUnavailableState: Bool = false) {
        if !preservingUnavailableState {
            deduplicator.clearUnavailable()
            browserExcludedReportedEpoch = nil
        }
        seq += 1
        let message = WireEnvelopeBuilder.observationMessage(
            instanceId: instanceId,
            seq: seq,
            eventTimeMs: eventTime ?? clock.unixMs,
            monotonicMs: clock.monotonicMs,
            target: eventTarget ?? target.json,
            stamp: eventStamp ?? currentStamp.json,
            payload: payload
        )
        emit(message)
    }
}
