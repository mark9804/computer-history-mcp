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
    private var unchangedReconcileStreak = 0
    private var inputActivitySinceReadLaunch = false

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
                consider(min(recovery.started + ReadRecoveryController.reapTimeoutMs, clock.monotonicMs + 25))
            }
        }
        if lifecycle.isSecureInputPaused, let started = secureInputTimeoutReapStartedMs {
            consider(min(started + ReadRecoveryController.reapTimeoutMs, clock.monotonicMs + 25))
        }
        if let ticket = outstanding {
            consider(ticket.deadlineMonotonicMs)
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
                let requiresResume = policy?.inputActivity == true || policy?.inputText == true
                lifecycle = .paused(requiresResume ? .latched(primaryReason: nil) : .transientDesktop(primaryReason: nil))
                stateMessage(request, desktop != .unlocked ? environment.desktopReason : "permission-denied"); return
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
                    if reason == "desktop-unavailable" {
                        desktop = environment.desktopReason == "screen-locked" ? .locked : .unknown
                        stateMessage(request, environment.desktopReason); return
                    }
                    if reason == "permission-denied" {
                        stateMessage(request, "permission-denied"); return
                    }
                    stateMessage(request, reason); return
                }
                inputListenerActive = true
            }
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
        observedApplication = nil
        if retireInput {
            if retiringTicket == nil { retiringTicket = outstanding }
        } else {
            retiringTicket = nil
        }
        nextRead = nil; pendingHint = nil; outstanding = nil; workerIdentity = nil; dirtySince = nil; captureDiagnostics = nil
        nextReadFastOnly = false; pendingSubmitFastRead = false; menuTrackingUntilMs = nil
        secureInputTimeoutReapStartedMs = nil; pendingSecureInputTimeoutGap = false
        unchangedReconcileStreak = 0; inputActivitySinceReadLaunch = false
        deduplicator.clearSnapshots()
        captureEpoch += 1; focusGeneration += 1
        target = .unresolved(reason: unresolved)
        discardQueuedObservations()
        if let ticket { return environment.abortTimedOutRead(ticket) }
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
        boundary("policy-boundary"); environment.endMonitoring(); desktop = .unknown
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

        if lifecycle.isSecureInputPaused, (policy?.inputActivity == true || policy?.inputText == true), !environment.inputMonitoringGranted() {
            lifecycle = .paused(.latched(primaryReason: nil))
            boundary("policy-boundary")
            stateMessage("input", "input-monitoring-required"); return
        }
        if environment.secureInputBlocked && accessibility {
            secureInputDetected(); return
        }
        if lifecycle.isSecureInputPaused, secureInputTimeoutReapStartedMs != nil, newStatus == .unlocked, accessibility {
            if !resolveSecureInputTimeoutReap() { return }
        }
        if lifecycle.isSecureInputPaused && !environment.readyForRead(), newStatus == .unlocked, accessibility { return }

        if newStatus != .unlocked || !accessibility {
            let wasSecure = lifecycle.isSecureInputPaused
            let wasRunning = lifecycle.isRunning
            let requiresResume = wasSecure || policy?.inputActivity == true || policy?.inputText == true
            if wasSecure {
                lifecycle = .paused(.latched(primaryReason: nil))
            } else if wasRunning {
                lifecycle = .paused(requiresResume ? .latched(primaryReason: nil) : .transientDesktop(primaryReason: nil))
            }
            if wasSecure || changed || wasRunning {
                boundary("desktop-unavailable")
                stateMessage("desktop", newStatus != .unlocked ? environment.desktopReason : "permission-denied")
            }
        } else if lifecycle.isSecureInputPaused && clock.monotonicMs < leaseUntil && environment.readyForRead() {
            if let policy, policy.inputActivity == true, !inputListenerActive {
                guard environment.beginInputActivity(policy: policy) else {
                    guard !shouldExit, lifecycle.isSecureInputPaused else { return }
                    guard clock.monotonicMs < leaseUntil else { stop("lease-expired", requestId: "lease"); return }
                    let reason = environment.inputActivityReason
                    if reason == "secure-input-active" { return }
                    if reason == "desktop-unavailable" || reason == "permission-denied" {
                        if reason == "desktop-unavailable" {
                            desktop = environment.desktopReason == "screen-locked" ? .locked : .unknown
                        }
                        lifecycle = .paused(.latched(primaryReason: nil))
                        boundary("desktop-unavailable")
                        stateMessage("desktop", reason == "desktop-unavailable" ? environment.desktopReason : "permission-denied")
                        return
                    }
                    inputActivityUnavailable(reason)
                    return
                }
                guard !shouldExit, lifecycle.isSecureInputPaused else {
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
            // Retire completed before this fresh result; drop all pre/end-of-interval
            // buckets, dedup baselines and timestamp fences before the new read.
            boundary("not-observed", endInput: false)
            inputSessionEstablished = false
            lifecycle = .running; schedule()
            stateMessage("secure-input", "secure-input-cleared")
            if emitTimeoutGap {
                gap("timeout", diagnostic: ReadDiagnostic(code: .readDeadline))
            }
            CollectorDebugTrace.record("collector-secure-input", flags: ["blocked": false])
        } else if case .paused(.transientDesktop) = lifecycle, policy?.inputActivity != true && policy?.inputText != true {
            boundary("not-observed"); lifecycle = .running; schedule()
            stateMessage("desktop", "desktop-unlocked")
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
        boundary("policy-boundary", endInput: false, retireInput: inputSessionEstablished && policy?.inputText == true)
        foregroundGeneration += 1; schedule()
    }

    public func applicationEvent(_ hint: SourceHint) {
        guard lifecycle.isRunning, desktop == .unlocked else { return }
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
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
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

    private func resetIdleReconcileBackoff(accelerateIfDelayed: Bool) {
        let wasBackedOff = unchangedReconcileStreak >= 2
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
        let appTarget = WireTarget.application(deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId, application: record.application)
        observation(
            record.payload(fixture: fixture),
            eventTime: record.observedAtMs,
            eventTarget: appTarget.json,
            eventStamp: record.stamp
        )
        resetIdleReconcileBackoff(accelerateIfDelayed: true)
    }

    /// Worker observer notifications contain no content and only advance an
    /// already-running schedule. Debounce is bounded by maxWait, not endless.
    public func workerDirty() {
        guard lifecycle.isRunning, let policy, policy.usesSessionWorker else { return }
        deduplicator.clearUnavailable()
        resetIdleReconcileBackoff(accelerateIfDelayed: false)
        let now = clock.monotonicMs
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
        resetIdleReconcileBackoff(accelerateIfDelayed: false)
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
            let cleanup = environment.abortTimedOutRead(ticket)
            guard lifecycle.isSecureInputPaused else { return }
            switch cleanup {
            case .reaped:
                _ = recoveryController.beginAttempt(now: now, reconciliationSpacing: reconciliationSpacing, requestId: ticket.debugRequestId)
                inputSessionEstablished = false
                readOnlyAXEnablement = true
                // Defer gap emission until `secure-input-cleared` reopens Host dispatch.
                pendingSecureInputTimeoutGap = true
            case .awaitingExit:
                _ = recoveryController.beginAttempt(now: now, reconciliationSpacing: reconciliationSpacing, requestId: ticket.debugRequestId)
                inputSessionEstablished = false
                readOnlyAXEnablement = true
                secureInputTimeoutReapStartedMs = now
            case .ineligible, .unconfirmed:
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
        let now = clock.monotonicMs
        switch environment.timedOutReadCleanup() {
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
                CollectorDebugTrace.record("engine-read-timeout", numbers: numbers, flags: ["completion": reason != "timeout"], stack: true)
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
                guard lifecycle.readRecovery != nil else { return }
                blockReadRecovery("limit", reason: "read-timeout-exhausted", recovery); return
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
            guard lifecycle.readRecovery != nil else { return }
            if cleanup == .reaped || cleanup == .awaitingExit {
                stateMessage("read-recovery", "read-timeout-recovering")
                ReadRecoveryController.trace("waiting", "cooldown", recovery, now: clock.monotonicMs, delay: delay)
            }
            _ = updateReadCleanup(cleanup, recovery)
            return
        }
        outstanding = nil; nextReadFastOnly = false; pendingSubmitFastRead = false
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
        flushInputActivity()
        guard !isMenuTrackingActive else { return }
        guard lifecycle.isRunning, desktop == .unlocked, outstanding == nil,
              let due = nextRead, clock.monotonicMs >= due, let policy, policy.enabled, environment.readyForRead() else { return }
        var ticket = ReadTicket(token: UUID().uuidString, policyRevision: policyRevision, captureEpoch: captureEpoch, policy: policy, hint: pendingHint,
                                deadlineMonotonicMs: clock.monotonicMs + Int64(policy.readTimeoutMs), deviceId: deviceId, osSessionId: osSessionId, desktopId: desktopId, foregroundGeneration: foregroundGeneration, focusGeneration: focusGeneration)
        if readOnlyAXEnablement { ticket.readOnlyAXEnablement = true }
        if nextReadFastOnly {
            ticket.focusedFastOnly = true
            nextReadFastOnly = false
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
        guard privateWindowActivitySuppressed else { return }
        privateWindowActivitySuppressed = false
        clearInputActivity()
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
            deduplicator.clearSnapshots(); clearInputActivity(); workerIdentity = nil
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
            boundary("focus-unavailable", endInput: false, retireInput: ticket.policy.inputText == true); schedule(); return
        }
        if result.reason == "application-excluded" {
            // Advance captureEpoch through boundary() so a subsequent allowed app
            // never inherits the prior app's applicationAnchor epoch without
            // emitting any context.changed or gap observation for the excluded app.
            boundary("policy-boundary", endInput: false, retireInput: ticket.policy.inputText == true)
            nextRead = clock.monotonicMs + reconciliationSpacing
            return // Blacklisted apps produce no context or attributed gap.
        }
        if let enablement = result.enablement {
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
            deduplicator.clearSnapshots(); clearInputActivity(); workerIdentity = nil
            pendingHint = nil; dirtySince = nil
            reportUnavailable(result, unresolved: "policy-boundary", gapReason: "policy-boundary",
                              providerApplicationId: diagnosticProviderApplicationId(for: result, ticket: ticket))
            return
        }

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
              result.validWindowOnlyChannels(policy: ticket.policy),
              result.text.map({ validRead($0, policy: ticket.policy) }) != false,
              result.text != nil || result.surface != nil || result.selection != nil || !(result.inputRecords ?? []).isEmpty || (ticket.policy.inputText == true && result.sessionIdentity != nil),
              ticket.hint == nil || ticket.hint?.application == app else {
            deduplicator.clearSnapshots()
            let reason = result.reason ?? "read-error"
            if reason == "policy-boundary" && result.diagnostic?.code == .browserExcluded {
                // Seal the prior application/worker epoch cleanly (retiring any
                // input-bearing session worker via ACK handshake rather than SIGKILL
                // on the next epoch mismatch) so a missed NSWorkspace activation into
                // an Incognito browser cannot let clicks falsely switch off the prior
                // app and clear suppression.
                let due = nextRead
                boundary("policy-boundary", endInput: false, retireInput: ticket.policy.inputText == true)
                privateWindowActivitySuppressed = true
                nextRead = due
                observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"))
                gap("policy-boundary", diagnostic: result.diagnostic, providerApplicationId: providerAppId)
                return
            }
            if isVerifiedNonPrivateResult(result, policy: ticket.policy, ticket: ticket) {
                clearPrivateWindowActivitySuppression()
            }
            if reason == "focus-unavailable" || reason == "policy-boundary" {
                workerIdentity = nil
                focusGeneration += 1
                target = .unresolved(reason: reason == "policy-boundary" ? "policy-boundary" : "focus-unavailable")
                observation(WireEnvelopeBuilder.contextChangedPayload(reason: "focus-unavailable"))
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

        // Stable identities are accepted only from the same worker-owned AX
        // equality epoch while target remains resolved. Legacy one-shot workers always rebaseline.
        let seqBefore = seq
        let changed = result.sessionIdentity == nil || result.sessionIdentity != workerIdentity || !target.isResolved
        if changed { deduplicator.clearSnapshots(); foregroundGeneration += 1; focusGeneration += 1 }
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
        guard ["normal", "user-authorized"].contains(privateState),
              privateState != "user-authorized" || (ticket.policy.applicationScope == "denylist" && ticket.policy.allowBrowserContent == true) else {
            deduplicator.clearSnapshots(); return
        }
        clearPrivateWindowActivitySuppression()
        let gate = ContentGate(secure: ticket.policy.contentGateSecure, privateState: privateState, policyRevision: policyRevision)

        emitInputRecords(result: result, ticket: ticket, app: app, privateState: privateState)
        let clearedText = emitTextChannel(result: result, nodeId: nodeId, gate: gate)
        let clearedSurface = emitSurfaceChannel(result: result, ticket: ticket, isFastOnly: isFastOnly, gate: gate)
        let clearedSelection = emitSelectionChannel(result: result, ticket: ticket, isFastOnly: isFastOnly, gate: gate)
        reportSurfaceFailure()
        if result.focusAbsent == true && result.surface == nil {
            // Only emit focused-field-unavailable when window surface capture also
            // failed; a successful window-only snapshot is normal.
            gap("read-error", diagnostic: ReadDiagnostic(code: .focusedFieldUnavailable), providerApplicationId: providerAppId)
        }
        if ticket.policy.inputText == true {
            for raw in (result.inputGaps ?? []).prefix(4) {
                guard let reason = InputTextGapReason(rawValue: raw) else { continue }
                gap(reason.gapReason, diagnostic: reason.diagnostic, providerApplicationId: providerAppId)
            }
        }
        let emittedAnyObservation = seq > seqBefore
        let clearedAnyChannel = clearedText || clearedSurface || clearedSelection
        let canStepUpIdleBackoff = !fixture &&
            ticket.policy.usesSessionWorker &&
            !isFastOnly &&
            !pendingSubmitFastRead &&
            !nextReadFastOnly &&
            !changed &&
            !emittedAnyObservation &&
            !clearedAnyChannel &&
            !inputActivitySinceReadLaunch &&
            result.reason == nil &&
            result.surfaceFailure == nil &&
            (result.inputRecords ?? []).isEmpty &&
            (result.inputGaps ?? []).isEmpty &&
            lifecycle.isRunning
        if canStepUpIdleBackoff {
            unchangedReconcileStreak = min(4, priorUnchangedStreak + 1)
            nextRead = clock.monotonicMs + idleReconciliationSpacing
        }
    }

    // MARK: - Per-Channel Emitters

    private func emitInputRecords(result: ReadResult, ticket: ReadTicket, app: ApplicationIdentity, privateState: String) {
        guard ticket.policy.inputText == true, let identity = result.sessionIdentity else { return }
        for record in (result.inputRecords ?? []).sorted(by: { $0.intervalEndMs < $1.intervalEndMs }).prefix(4) where record.isValid {
            guard record.context.target.application == app, record.context.surfaceId == identity.surfaceId,
                  record.context.target.windowId == identity.windowId, record.context.target.windowGeneration == identity.windowGeneration,
                  record.context.fieldSecurityMode == ticket.policy.fieldSecurityMode, record.context.privateState.rawValue == privateState,
                  record.context.captureEpoch == captureEpoch,
                  record.context.policyRevision == policyRevision, record.context.foregroundGeneration == foregroundGeneration,
                  record.context.focusGeneration == focusGeneration, record.context.target.deviceId == deviceId,
                  record.context.target.osSessionId == osSessionId, record.context.target.desktopId == desktopId else { continue }
            observation(record.payload(), eventTime: record.intervalEndMs, eventTarget: record.context.target.json, eventStamp: record.context.stamp)
        }
    }

    private func emitTextChannel(result: ReadResult, nodeId: String, gate: ContentGate) -> Bool {
        guard let read = result.text else {
            return deduplicator.clearTextChannel()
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
        }
        return false
    }

    private func emitSurfaceChannel(result: ReadResult, ticket: ReadTicket, isFastOnly: Bool, gate: ContentGate) -> Bool {
        guard let surface = result.surface, result.validSurface(policy: ticket.policy) else {
            if !isFastOnly { return deduplicator.clearSurfaceChannel() }
            return false
        }
        let monotonicNow = clock.monotonicMs
        let nextSeq = seq + 1
        switch deduplicator.decideSurface(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: currentStamp,
            focusAbsent: result.focusAbsent == true,
            fixture: fixture,
            surface: surface,
            captureStartMs: result.captureStartMs,
            captureEndMs: result.captureEndMs,
            monotonicMs: monotonicNow,
            gate: gate,
            buildExactMessage: {
                let payload = WireEnvelopeBuilder.surfaceSnapshotPayload(
                    surface: surface,
                    fixture: self.fixture,
                    captureStartMs: result.captureStartMs,
                    captureEndMs: result.captureEndMs,
                    gate: gate,
                    rebaseDiffToFull: false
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
        ) {
        case .skip:
            break
        case .emit(let rebaseDiffToFull):
            let payload = WireEnvelopeBuilder.surfaceSnapshotPayload(
                surface: surface,
                fixture: fixture,
                captureStartMs: result.captureStartMs,
                captureEndMs: result.captureEndMs,
                gate: gate,
                rebaseDiffToFull: rebaseDiffToFull
            )
            observation(payload, eventTime: result.captureEndMs)
        }
        return false
    }

    private func emitSelectionChannel(result: ReadResult, ticket: ReadTicket, isFastOnly: Bool, gate: ContentGate) -> Bool {
        guard let selection = result.selection, let identity = result.sessionIdentity,
              ticket.policy.selectionCapture == true,
              selection.text.utf16.count <= ticket.policy.maxTextCodeUnits,
              selection.rangeStart >= 0 else {
            if !isFastOnly { return deduplicator.clearSelectionChannel() }
            return false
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
        }
        return false
    }

    // MARK: - Unavailable & Observation Helpers

    private func reportUnavailable(_ result: ReadResult, unresolved: String, gapReason: String, providerApplicationId: String?) {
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
        unchangedReconcileStreak = 0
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
        if !preservingUnavailableState { deduplicator.clearUnavailable() }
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
