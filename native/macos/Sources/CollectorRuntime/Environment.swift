import Foundation
import AppKit
import ApplicationServices
import Carbon
import CollectorCore

private struct WeakEnvironmentRef: @unchecked Sendable {
    weak var value: NativeEnvironment?
}

struct DesktopValidationSnapshot: Sendable {
    let assessment: DesktopAssessment
    let accessibilityTrusted: Bool
}

final class NativeEnvironment: CollectorEnvironment {
    private static let desktopPatrolIntervalMs: Int64 = 250
    static let unlockVerificationWindowMs: Int64 = 5_000

    private let fixture: Bool
    private let scenario: String
    private let worker: WorkerManager
    private let surfaceWorker: SurfaceWorkerManager?
    private let clock: CollectorClock
    private let desktopProbeQueue = DispatchQueue(label: "computer-history.desktop-patrol", qos: .utility)
    private let desktopProbeRunner: @Sendable (Bool) -> DesktopValidationSnapshot
    private let secureInputProvider: () -> Bool
    private let tccGrantedProvider: () -> Bool
    private let inputTapFactory: InputActivityMonitor.EventTapFactory
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var active = false
    private var nextCheck: Int64 = 0
    private var nextDesktopTraceSample: UInt64 = 0
    private var boundary = DesktopBoundaryLatch()
    private var monitoringGeneration: UInt64 = 0
    private var negativeBoundaryEpoch: UInt64 = 0
    private var positiveValidationEpoch: UInt64 = 0
    private var desktopSignalSeq: UInt64 = 0
    private var latestLockSignalSeq: UInt64 = 0
    private var latestWakeSignalSeq: UInt64 = 0
    private var nextDesktopProbeId: UInt64 = 0
    private var inFlightDesktopProbeId: UInt64?
    private var unlockVerificationDeadlineMs: Int64?
    private var inputMonitor: InputActivityMonitor?
    private var fixtureInput = false
    private var nextFixtureInput: Int64 = 0
    private var inputPolicy: CapturePolicy?
    private var inputActivityStarting = false
    private var capturePolicy: CapturePolicy?
    var excludedApplicationEvent: () -> Void = {}
    func configurePolicy(_ policy: CapturePolicy) { capturePolicy = policy }
    private(set) var desktopReason = "desktop-unavailable"
    private(set) var secureInputBlocked = false
    private(set) var inputActivityReason = "input-monitoring-unavailable"
    var inputActivityEvent: (InputActivitySample) -> Void = { _ in }
    var inputActivityInvalidated: () -> Void = {}
    var inputActivityDisabled: (String) -> Void = { _ in }
    var desktopEvent: (DesktopStatus, Bool) -> Void = { _, _ in }
    var secureInputEvent: () -> Void = {}
    var applicationEvent: (SourceHint) -> Void = { _ in }
    /// Reports whether the owning engine is actively running so Pipe B (`SurfaceReadWorker`)
    /// is never drained while paused or stopped.
    var isEngineRunning: () -> Bool = { true }
    /// Signals the owning event-driven daemon to re-run `step()` / re-arm timers
    /// after an async notification or event-tap callback mutates engine state.
    var onWakeup: () -> Void = {}

    init(
        fixture: Bool,
        scenario: String,
        worker: WorkerManager,
        surfaceWorker: SurfaceWorkerManager? = nil,
        clock: CollectorClock = SystemCollectorClock(),
        desktopProbeRunner: @escaping @Sendable (Bool) -> DesktopValidationSnapshot = NativeEnvironment.probeDesktop,
        secureInputProvider: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        tccGrantedProvider: @escaping () -> Bool = { CGPreflightListenEventAccess() },
        inputTapFactory: @escaping InputActivityMonitor.EventTapFactory = { mask, runLoop, handler in
            PassiveEventTap.create(eventsOfInterest: mask, runLoop: runLoop, handler: handler)
                .map { $0 as any EventTapControlling }
        }
    ) {
        self.fixture = fixture
        self.scenario = scenario
        self.worker = worker
        self.surfaceWorker = surfaceWorker
        self.clock = clock
        self.desktopProbeRunner = desktopProbeRunner
        self.secureInputProvider = secureInputProvider
        self.tccGrantedProvider = tccGrantedProvider
        self.inputTapFactory = inputTapFactory
    }

    deinit {
        endMonitoring()
    }

    /// Next monotonic millisecond deadline at which the event-driven daemon must
    /// wake to service desktop monitoring, disabled-tap grace expiry, fixture
    /// input, or worker deadlines.
    var nextWakeDeadlineMs: Int64? {
        var next = worker.nextWakeDeadlineMs
        func consider(_ deadline: Int64) {
            if let existing = next { next = min(existing, deadline) } else { next = deadline }
        }
        let now = clock.monotonicMs
        if active && !fixture && inFlightDesktopProbeId == nil && (!boundary.isLatched || isUnlockVerificationActive(at: now)) {
            consider(nextCheck)
        }
        if let disabledDeadline = inputMonitor?.pendingDisabledDeadlineMs {
            consider(disabledDeadline)
        }
        if let surfaceDeadline = surfaceWorker?.nextWakeDeadlineMs {
            consider(surfaceDeadline)
        }
        if fixtureInput && active {
            let remainingUnixMs = max(1, nextFixtureInput - clock.unixMs)
            consider(clock.monotonicMs + remainingUnixMs)
        }
        return next
    }

    private func isUnlockVerificationActive(at now: Int64) -> Bool {
        guard boundary.isLatched, let deadline = unlockVerificationDeadlineMs else { return false }
        return now < deadline
    }

    func noteDesktopLockBoundary(reason: String, status: DesktopStatus, phase: Int64) {
        guard active else { return }
        CollectorDebugTrace.record("desktop-boundary-signal", numbers: ["phase": phase])
        desktopSignalSeq &+= 1
        latestLockSignalSeq = desktopSignalSeq
        negativeBoundaryEpoch &+= 1
        unlockVerificationDeadlineMs = nil
        boundary.block()
        secureInputBlocked = false
        desktopReason = reason
        desktopEvent(status, false)
        onWakeup()
    }

    func noteDesktopWakeOrUnlockSignal(phase: Int64) {
        guard active else { return }
        CollectorDebugTrace.record("desktop-unlock-signal", numbers: ["phase": phase])
        desktopSignalSeq &+= 1
        latestWakeSignalSeq = desktopSignalSeq
        guard boundary.isLatched else { return }
        let now = clock.monotonicMs
        unlockVerificationDeadlineMs = now + Self.unlockVerificationWindowMs
        nextCheck = now
        onWakeup()
    }

    func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool) {
        if fixture {
            active = true
            return (scenario == "locked" ? .locked : (scenario == "unknown" ? .unknown : .unlocked), true)
        }
        if !active {
            active = true
            // NSWorkspace is touched for the first time here, after start, not
            // from constructors, hello, configure or executable argument parsing.
            let center = NSWorkspace.shared.notificationCenter
            let weakEnv = WeakEnvironmentRef(value: self)
            let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
                dispatchPrecondition(condition: .onQueue(.main))
                guard let self = weakEnv.value, self.active else { return }
                let when = self.clock.unixMs
                let application: (application: NSRunningApplication, applicationId: String)
                switch ApplicationAvailability.application(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                    bundleIdentifier: { $0.bundleIdentifier }) {
                case .success(let observed): application = observed
                case .failure(let rejection):
                    ApplicationAvailability.record(rejection == .applicationMissing ? .activationApplicationMissing : rejection, phase: .activation)
                    self.excludedApplicationEvent(); self.onWakeup(); return
                }
                let app = application.application, id = application.applicationId
                guard let policy = self.capturePolicy,
                      ApplicationPolicy.allows(id, policy: policy), BrowserGate.allows(id, policy: policy) else {
                    self.excludedApplicationEvent(); self.onWakeup(); return
                }
                let identity: ApplicationIdentity
                switch AppIdentityGate.identityObservation(app) {
                case .success(let observed): identity = observed
                case .failure(let rejection):
                    ApplicationAvailability.record(rejection, phase: .activation)
                    // Missing app birth/PID is an unattributed application boundary,
                    // not evidence that the OS desktop or AX permission changed.
                    // Clear/retire the old context; a fresh read must resolve its
                    // own identity. Never fill this event from a later frontmost app.
                    self.excludedApplicationEvent(); self.onWakeup(); return
                }
                self.applicationEvent(SourceHint(application: identity, eventTimeMs: when))
                self.onWakeup()
            }
            observers.append((center, token))
            let lockTransitions: [(Notification.Name, Int64)] = [
                (NSWorkspace.sessionDidResignActiveNotification, 2),
                (NSWorkspace.screensDidSleepNotification, 3),
                (NSWorkspace.willSleepNotification, 5),
            ]
            for (name, phase) in lockTransitions {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    dispatchPrecondition(condition: .onQueue(.main))
                    guard let self = weakEnv.value else { return }
                    self.noteDesktopLockBoundary(reason: "desktop-lock-transition", status: .unknown, phase: phase)
                }
                observers.append((center, token))
            }
            // Wake/active notifications never mark the desktop unlocked on their own;
            // they only arm a bounded off-main verification window so DarkWake stays 0 Hz.
            let wakeSignals: [(Notification.Name, Int64)] = [
                (NSWorkspace.didWakeNotification, 10),
                (NSWorkspace.screensDidWakeNotification, 11),
                (NSWorkspace.sessionDidBecomeActiveNotification, 12),
            ]
            for (name, phase) in wakeSignals {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    dispatchPrecondition(condition: .onQueue(.main))
                    guard let self = weakEnv.value else { return }
                    self.noteDesktopWakeOrUnlockSignal(phase: phase)
                }
                observers.append((center, token))
            }
            let distributed = DistributedNotificationCenter.default()
            // Lock notifications latch immediately; unlock notifications only trigger
            // bounded SkyLight/IOKit verification rather than trusting the broadcast.
            let lock = distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
                dispatchPrecondition(condition: .onQueue(.main))
                guard let self = weakEnv.value else { return }
                self.noteDesktopLockBoundary(reason: "screen-locked", status: .locked, phase: 4)
            }
            observers.append((distributed, lock))
            let unlock = distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
                dispatchPrecondition(condition: .onQueue(.main))
                guard let self = weakEnv.value else { return }
                self.noteDesktopWakeOrUnlockSignal(phase: 13)
            }
            observers.append((distributed, unlock))
        }
        monitoringGeneration &+= 1
        negativeBoundaryEpoch &+= 1
        desktopSignalSeq &+= 1
        latestLockSignalSeq = desktopSignalSeq
        latestWakeSignalSeq = 0
        inFlightDesktopProbeId = nil
        unlockVerificationDeadlineMs = nil
        boundary.resetForUserAction() // beginMonitoring requires user start/resume.
        let fresh = validateBeforeAccept()
        nextCheck = clock.monotonicMs + Self.desktopPatrolIntervalMs
        return fresh
    }

    func poll() {
        // DEBUG timestamps surround existing work only. Emit after all original
        // checks, never before reading a ready Worker response or a safety gate.
        let started = CollectorDebugTrace.enabled ? clock.monotonicMs : 0
        var workerMs: Int64 = 0, activityMs: Int64 = 0, desktopMs: Int64 = 0
        var phaseAt = started
        defer {
            if CollectorDebugTrace.enabled {
                let elapsed = clock.monotonicMs - started
                if elapsed >= 50 {
                    CollectorDebugTrace.record("collector-poll-summary", numbers: [
                        "elapsedMs": elapsed, "workerMs": workerMs, "activityMs": activityMs, "desktopMs": desktopMs,
                    ])
                }
            }
        }
        worker.poll()
        if CollectorDebugTrace.enabled {
            let end = clock.monotonicMs; workerMs = end - phaseAt; phaseAt = end
        }
        inputMonitor?.poll()
        if CollectorDebugTrace.enabled {
            let end = clock.monotonicMs; activityMs = end - phaseAt; phaseAt = end
        }
        // P0-2 strict dual-pipe priority: drain Pipe B (`SurfaceReadWorker`) ONLY
        // after Pipe A (`worker`) and `inputMonitor` have drained and only while
        // the engine remains running without a latched desktop boundary.
        if active && !boundary.isLatched && isEngineRunning() {
            surfaceWorker?.poll()
        } else {
            surfaceWorker?.pollReapOnly()
        }
        if fixtureInput, active {
            let now = clock.unixMs
            if now >= nextFixtureInput {
                nextFixtureInput = (now / 1_000 + 1) * 1_000
                inputActivityEvent(InputActivitySample(application: ApplicationIdentity(applicationId: "test.allowed", processId: 4242, processStartTime: "fixture-birth-1"),
                                                      category: .pointerRelease, callbackTimeMs: now))
            }
        }
        let now = clock.monotonicMs
        if let deadline = unlockVerificationDeadlineMs,
           (!boundary.isLatched || (inFlightDesktopProbeId == nil && now >= deadline)) {
            unlockVerificationDeadlineMs = nil
        }
        guard active, !fixture, (!boundary.isLatched || isUnlockVerificationActive(at: now)) else { return }
        guard inFlightDesktopProbeId == nil, now >= nextCheck else { return }
        // Run periodic desktop patrol off the main run loop so WindowServer/IOKit
        // latency spikes cannot stall `CFRunLoopGetMain` and starve CGEventTap.
        launchBackgroundDesktopProbe()
        if CollectorDebugTrace.enabled { desktopMs = clock.monotonicMs - phaseAt }
    }

    private static func probeDesktop(sampleStages: Bool) -> DesktopValidationSnapshot {
        let assessment = desktopAssessment(traceStages: true, sampleStages: sampleStages)
        let needsAccessibility = assessment.desktopStatus == .unlocked || assessment.isSecureInputOnly
        let accessibilityTrusted: Bool
        if needsAccessibility {
            if CollectorDebugTrace.enabled {
                let started = DispatchTime.now().uptimeNanoseconds
                let trusted = AXIsProcessTrusted()
                let elapsedMs = Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
                if sampleStages || elapsedMs >= 50 {
                    CollectorDebugTrace.record("desktop-validation-phase", numbers: ["phase": 6, "elapsedMs": elapsedMs], strings: ["stage": "accessibility"])
                }
                accessibilityTrusted = trusted
            } else {
                accessibilityTrusted = AXIsProcessTrusted()
            }
        } else {
            accessibilityTrusted = false
        }
        return DesktopValidationSnapshot(assessment: assessment, accessibilityTrusted: accessibilityTrusted)
    }

    private func consumeDesktopTraceSampleFlag() -> Bool {
        guard CollectorDebugTrace.enabled else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= nextDesktopTraceSample else { return false }
        nextDesktopTraceSample = now + 30_000_000_000
        return true
    }

    private func applyDesktopProbe(
        _ snapshot: DesktopValidationSnapshot,
        secureBefore: Bool,
        secureAfter: Bool
    ) -> (desktop: DesktopStatus, accessibility: Bool) {
        guard active else { return (.unknown, false) }
        guard !boundary.isLatched else {
            secureInputBlocked = false
            return (.unknown, false)
        }
        desktopReason = snapshot.assessment.reason
        let desktop = boundary.observe(snapshot.assessment)
        if boundary.isLatched {
            unlockVerificationDeadlineMs = nil
        }
        let markerOnly = desktop == .unknown && desktopReason == "secure-input-indicated" && !boundary.isLatched
        let accessibility = (desktop == .unlocked || markerOnly) && snapshot.accessibilityTrusted
        secureInputBlocked = markerOnly || desktop == .unlocked && (secureBefore || secureAfter)
        return (desktop, accessibility)
    }

    /// Invalidates any in-flight background patrol's stale result after an
    /// external main-thread boundary (e.g. worker Secure Input notification).
    func noteExternalDesktopBoundary() {
        negativeBoundaryEpoch &+= 1
    }

    private func launchBackgroundDesktopProbe() {
        // Carbon Secure Input is queried strictly on the main thread before dispatch
        // and again upon completion, matching the synchronous acceptance bracket
        // without inverting lock/AX vs Secure Input priority.
        let secureBefore = secureInputProvider()
        nextDesktopProbeId &+= 1
        let probeId = nextDesktopProbeId
        let generation = monitoringGeneration
        let observationNegativeEpoch = negativeBoundaryEpoch
        let observationPositiveEpoch = positiveValidationEpoch
        let observationSignalSeq = desktopSignalSeq
        let sampleStages = consumeDesktopTraceSampleFlag()
        let startedNs = CollectorDebugTrace.enabled ? DispatchTime.now().uptimeNanoseconds : 0
        let runner = desktopProbeRunner
        let weakEnv = WeakEnvironmentRef(value: self)
        inFlightDesktopProbeId = probeId
        desktopProbeQueue.async {
            let snapshot = runner(sampleStages)
            let elapsedMs = CollectorDebugTrace.enabled
                ? Int64((DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000)
                : 0
            DispatchQueue.main.async {
                guard let self = weakEnv.value else { return }
                self.completeBackgroundDesktopProbe(
                    probeId: probeId,
                    generation: generation,
                    observationNegativeEpoch: observationNegativeEpoch,
                    observationPositiveEpoch: observationPositiveEpoch,
                    observationSignalSeq: observationSignalSeq,
                    snapshot: snapshot,
                    secureBefore: secureBefore,
                    elapsedMs: elapsedMs
                )
            }
        }
    }

    private func completeBackgroundDesktopProbe(
        probeId: UInt64,
        generation: UInt64,
        observationNegativeEpoch: UInt64,
        observationPositiveEpoch: UInt64,
        observationSignalSeq: UInt64,
        snapshot: DesktopValidationSnapshot,
        secureBefore: Bool,
        elapsedMs: Int64
    ) {
        if inFlightDesktopProbeId == probeId {
            inFlightDesktopProbeId = nil
        }
        guard active, generation == monitoringGeneration else { return }
        if CollectorDebugTrace.enabled, elapsedMs >= 50 {
            CollectorDebugTrace.record("desktop-patrol-slow", numbers: ["elapsedMs": elapsedMs])
        }
        let now = clock.monotonicMs
        // Advance `nextCheck` AFTER the probe completes so a slow WindowServer/AX
        // probe (>= 250ms) never schedules an immediate 1ms retry or piles up probes.
        nextCheck = now + Self.desktopPatrolIntervalMs
        if boundary.isLatched {
            let hasPendingPostProbeWake =
                latestWakeSignalSeq > observationSignalSeq && latestWakeSignalSeq > latestLockSignalSeq
            guard let deadline = unlockVerificationDeadlineMs,
                  observationNegativeEpoch == negativeBoundaryEpoch else {
                if hasPendingPostProbeWake {
                    // A newer unlock/wake signal arrived while this stale probe was in flight;
                    // refresh the bounded verification window so the post-unlock check runs immediately.
                    unlockVerificationDeadlineMs = max(
                        unlockVerificationDeadlineMs ?? 0,
                        now + Self.unlockVerificationWindowMs
                    )
                    nextCheck = now
                } else if let deadline = unlockVerificationDeadlineMs, now >= deadline {
                    unlockVerificationDeadlineMs = nil
                }
                secureInputBlocked = false
                onWakeup()
                return
            }
            let lockCleared = snapshot.assessment.desktopStatus == .unlocked || snapshot.assessment.isSecureInputOnly
            if !lockCleared {
                desktopReason = snapshot.assessment.reason
                secureInputBlocked = false
                if hasPendingPostProbeWake {
                    unlockVerificationDeadlineMs = max(deadline, now + Self.unlockVerificationWindowMs)
                    nextCheck = now
                } else if nextCheck >= deadline || now >= deadline {
                    unlockVerificationDeadlineMs = nil
                }
                onWakeup()
                return
            }
            // Fresh post-signal OS assessment proved the desktop boundary cleared.
            boundary.resetAfterVerifiedUnlock()
            unlockVerificationDeadlineMs = nil
        }
        let secureAfter = secureInputProvider()
        if !snapshot.assessment.requiresBoundaryLatch {
            // Never let a pre-boundary probe override a newer negative/Secure Input
            // boundary, while allowing clean positive sync checks (e.g. InputActivity
            // callbacks) without starving `secure-input-cleared` recovery.
            guard observationNegativeEpoch == negativeBoundaryEpoch else {
                onWakeup()
                return
            }
            let snapshotCleanPositive =
                snapshot.assessment.desktopStatus == .unlocked && snapshot.accessibilityTrusted
            if !snapshotCleanPositive && observationPositiveEpoch != positiveValidationEpoch {
                // A fresher synchronous validation proved the desktop unlocked and AX
                // trusted after this probe started. Never apply the older non-latched
                // failure over it; if Secure Input is active right now, signal it directly.
                if secureAfter {
                    negativeBoundaryEpoch &+= 1
                    secureInputEvent()
                }
                onWakeup()
                return
            }
        }
        let wasLatched = boundary.isLatched
        let fresh = applyDesktopProbe(snapshot, secureBefore: secureBefore, secureAfter: secureAfter)
        desktopEvent(fresh.desktop, fresh.accessibility)
        if !wasLatched,
           boundary.isLatched,
           latestWakeSignalSeq > observationSignalSeq,
           latestWakeSignalSeq > latestLockSignalSeq {
            // A wake/unlock notification arrived while this probe was in flight and
            // before the lock boundary latched; arm a bounded verification probe to
            // confirm live OS state instead of leaving capture stranded at 0 Hz.
            let now = clock.monotonicMs
            unlockVerificationDeadlineMs = now + Self.unlockVerificationWindowMs
            nextCheck = now
        }
        onWakeup()
    }

    func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
        guard active else { return (.unknown, false) }
        if fixture { return (scenario == "locked" ? .locked : scenario == "unknown" ? .unknown : .unlocked, true) }
        guard !boundary.isLatched else {
            secureInputBlocked = false
            return (.unknown, false)
        }
        // Sample only timing diagnostics. Secure Input is independently checked
        // before/after this desktop+AX gate; neither result is a cached permit.
        let sampleStages = consumeDesktopTraceSampleFlag()
        let secureBefore = secureInputProvider()
        let snapshot = desktopProbeRunner(sampleStages)
        let secureAfter = secureInputProvider()
        let fresh = applyDesktopProbe(snapshot, secureBefore: secureBefore, secureAfter: secureAfter)
        if fresh.desktop == .unlocked && fresh.accessibility && !secureInputBlocked {
            positiveValidationEpoch &+= 1
        } else {
            negativeBoundaryEpoch &+= 1
        }
        return fresh
    }

    func inputMonitoringGranted() -> Bool { fixture || tccGrantedProvider() }

    func beginInputActivity(policy: CapturePolicy) -> Bool {
        endInputActivity()
        inputActivityStarting = true
        defer { inputActivityStarting = false }
        inputActivityReason = "input-monitoring-unavailable"
        guard active, policy.inputActivity == true else { return false }
        inputPolicy = policy
        if fixture {
            fixtureInput = scenario == "activity"
            nextFixtureInput = 0
            return fixtureInput
        }
        var startDesktopCheck: (desktop: DesktopStatus, accessibility: Bool, secureInput: Bool)?
        let monitor = InputActivityMonitor(
            policy: policy,
            clock: clock,
            tccGranted: tccGrantedProvider,
            secureInputProvider: secureInputProvider,
            tapFactory: inputTapFactory,
            desktopUnlocked: { [weak self] in
                guard let self else { return false }
                let fresh = self.validateBeforeAccept()
                if self.inputActivityStarting {
                    startDesktopCheck = (fresh.desktop, fresh.accessibility, self.secureInputBlocked)
                } else if fresh.desktop != .unlocked || !fresh.accessibility || self.secureInputBlocked {
                    self.desktopEvent(fresh.desktop, fresh.accessibility)
                    self.onWakeup()
                }
                return fresh.desktop == .unlocked && fresh.accessibility && !self.secureInputBlocked
            }
        )
        monitor.sample = { [weak self] sample in
            self?.inputActivityEvent(sample)
            self?.onWakeup()
        }
        monitor.invalidated = { [weak self] in self?.inputActivityInvalidated() }
        monitor.disabled = { [weak self] reason in
            self?.inputActivityDisabled(reason)
            self?.onWakeup()
        }
        monitor.secureInput = { [weak self] in
            self?.negativeBoundaryEpoch &+= 1
            self?.secureInputEvent()
            self?.onWakeup()
        }
        guard monitor.begin() else {
            if monitor.reason == "input-monitoring-required" {
                inputActivityReason = "input-monitoring-required"
            } else if let check = startDesktopCheck, check.accessibility && check.secureInput {
                inputActivityReason = "secure-input-active"
            } else if let check = startDesktopCheck, check.desktop != .unlocked {
                inputActivityReason = "desktop-unavailable"
            } else if let check = startDesktopCheck, !check.accessibility {
                inputActivityReason = "permission-denied"
            } else {
                inputActivityReason = monitor.reason
            }
            return false
        }
        inputMonitor = monitor
        return true
    }

    func endInputActivity() {
        inputMonitor?.end(); inputMonitor = nil
        fixtureInput = false; nextFixtureInput = 0; inputPolicy = nil
    }

    func clearInputActivity() {
        // Aggregation belongs to CollectorEngine; only a monotonic epoch fence stays here.
        inputMonitor?.invalidateEpoch()
    }

    func validateInputActivity(application: ApplicationIdentity) -> Bool {
        if fixture {
            return active && fixtureInput && inputPolicy?.inputActivity == true &&
                inputPolicy.map { ApplicationPolicy.allows(application.applicationId, policy: $0) } == true &&
                application == ApplicationIdentity(applicationId: "test.allowed", processId: 4242, processStartTime: "fixture-birth-1")
        }
        return inputMonitor?.validate(application: application) == true
    }

    func endMonitoring() {
        endInputActivity()
        surfaceWorker?.cancel()
        active = false; secureInputBlocked = false
        monitoringGeneration &+= 1
        negativeBoundaryEpoch &+= 1
        desktopSignalSeq &+= 1
        latestLockSignalSeq = desktopSignalSeq
        latestWakeSignalSeq = 0
        inFlightDesktopProbeId = nil
        unlockVerificationDeadlineMs = nil
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    func launch(_ ticket: ReadTicket) { worker.launch(ticket) }
    func cancelRead() { worker.cancel() }
    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup { worker.abortTimedOutRead(ticket) }
    func timedOutReadCleanup() -> ReadTimeoutCleanup { worker.timedOutReadCleanup() }
    var inputActivityHealthy: Bool { fixture ? fixtureInput : inputMonitor?.isHealthy == true }
    func inputActivityDisabledGraceDeadlineMs() -> Int64? {
        guard !fixture, let monitor = inputMonitor else { return nil }
        if !monitor.isHealthy {
            let deadline = monitor.pendingDisabledDeadlineMs
            if deadline == nil || deadline! <= clock.monotonicMs {
                monitor.poll()
            }
        }
        return monitor.pendingDisabledDeadlineMs
    }
    func retireRead() { worker.retire() }
    func readyForRead() -> Bool { worker.readyForRead }
    var supportsDualSurfaceWorker: Bool { !fixture && surfaceWorker != nil }
    func readyForSurfaceRead() -> Bool { surfaceWorker?.readyForRead ?? true }
    @discardableResult
    func launchSurface(_ ticket: SurfaceReadTicket) -> SurfaceLaunchOutcome {
        surfaceWorker?.launch(ticket) ?? .failed
    }
    func cancelSurfaceRead() { surfaceWorker?.cancel() }
    func resetSurfaceWorker(for application: ApplicationIdentity, policy: CapturePolicy, policyRevision: Int64, captureEpoch: Int64) {
        surfaceWorker?.resetIfIdle(for: application, policy: policy, policyRevision: policyRevision, captureEpoch: captureEpoch)
    }
    func drainInputWorkerBeforeSurfaceAccept() {
        worker.poll()
        inputMonitor?.poll()
    }
}
