import Foundation
import AppKit
import ApplicationServices
import Carbon
import CollectorCore

private struct WeakEnvironmentRef: @unchecked Sendable {
    weak var value: NativeEnvironment?
}

final class NativeEnvironment: CollectorEnvironment {
    private let fixture: Bool
    private let scenario: String
    private let worker: WorkerManager
    private let clock: CollectorClock
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var active = false
    private var nextCheck: Int64 = 0
    private var nextDesktopTraceSample: UInt64 = 0
    private var boundary = DesktopBoundaryLatch()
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
    /// Signals the owning event-driven daemon to re-run `step()` / re-arm timers
    /// after an async notification or event-tap callback mutates engine state.
    var onWakeup: () -> Void = {}

    init(fixture: Bool, scenario: String, worker: WorkerManager, clock: CollectorClock = SystemCollectorClock()) {
        self.fixture = fixture; self.scenario = scenario; self.worker = worker; self.clock = clock
    }

    /// Next monotonic millisecond deadline at which the event-driven daemon must
    /// wake to service desktop monitoring, fixture input, or worker deadlines.
    var nextWakeDeadlineMs: Int64? {
        var next = worker.nextWakeDeadlineMs
        func consider(_ deadline: Int64) {
            if let existing = next { next = min(existing, deadline) } else { next = deadline }
        }
        if active && !fixture {
            consider(nextCheck)
        }
        if fixtureInput && active {
            let remainingUnixMs = max(1, nextFixtureInput - clock.unixMs)
            consider(clock.monotonicMs + remainingUnixMs)
        }
        return next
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
            for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    dispatchPrecondition(condition: .onQueue(.main))
                    guard let self = weakEnv.value, self.active else { return }
                    CollectorDebugTrace.record("desktop-boundary-signal", numbers: ["phase": name == NSWorkspace.screensDidSleepNotification ? 3 : 2])
                    self.boundary.block(); self.secureInputBlocked = false; self.desktopReason = "desktop-lock-transition"; self.desktopEvent(.unknown, false)
                    self.onWakeup()
                }
                observers.append((center, token))
            }
            let distributed = DistributedNotificationCenter.default()
            // A lock/sleep notification is sticky. Compatibility polling cannot
            // erase it; explicit resume/start is required, followed by fresh gates.
            let lock = distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
                dispatchPrecondition(condition: .onQueue(.main))
                guard let self = weakEnv.value, self.active else { return }
                CollectorDebugTrace.record("desktop-boundary-signal", numbers: ["phase": 4])
                self.boundary.block(); self.secureInputBlocked = false; self.desktopReason = "screen-locked"; self.desktopEvent(.locked, false)
                self.onWakeup()
            }
            observers.append((distributed, lock))
        }
        nextCheck = clock.monotonicMs + 250
        boundary.resetForUserAction() // beginMonitoring requires user start/resume.
        return validateBeforeAccept()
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
        if fixtureInput, active {
            let now = clock.unixMs
            if now >= nextFixtureInput {
                nextFixtureInput = (now / 1_000 + 1) * 1_000
                inputActivityEvent(InputActivitySample(application: ApplicationIdentity(applicationId: "test.allowed", processId: 4242, processStartTime: "fixture-birth-1"),
                                                      category: .pointerRelease, callbackTimeMs: now))
            }
        }
        guard active, !fixture else { return }
        guard clock.monotonicMs >= nextCheck else { return }
        let fresh = validateBeforeAccept()
        // Advance `nextCheck` AFTER `validateBeforeAccept()` returns so a slow
        // WindowServer/AX probe (>= 250ms) never schedules an immediate 1ms retry.
        nextCheck = clock.monotonicMs + 250
        desktopEvent(fresh.desktop, fresh.accessibility)
        // Includes the desktopEvent callback; not isolated OS-query latency.
        if CollectorDebugTrace.enabled { desktopMs = clock.monotonicMs - phaseAt }
    }

    func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool) {
        guard active else { return (.unknown, false) }
        if fixture { return (scenario == "locked" ? .locked : scenario == "unknown" ? .unknown : .unlocked, true) }
        // Sample only timing diagnostics. Secure Input is independently checked
        // before/after this desktop+AX gate; neither result is a cached permit.
        var sampleStages = false
        if CollectorDebugTrace.enabled {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextDesktopTraceSample {
                nextDesktopTraceSample = now + 30_000_000_000
                sampleStages = true
            }
        }
        let secureBefore = IsSecureEventInputEnabled()
        let desktop = currentDesktop(traceStages: true, sampleStages: sampleStages)
        func accessibilityTrusted() -> Bool {
            guard CollectorDebugTrace.enabled else { return AXIsProcessTrusted() }
            let started = DispatchTime.now().uptimeNanoseconds
            let trusted = AXIsProcessTrusted()
            let elapsedMs = Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            if sampleStages || elapsedMs >= 50 {
                CollectorDebugTrace.record("desktop-validation-phase", numbers: ["phase": 6, "elapsedMs": elapsedMs], strings: ["stage": "accessibility"])
            }
            return trusted
        }
        let markerOnly = desktop == .unknown && desktopReason == "secure-input-indicated" && !boundary.isLatched
        let accessibility = (desktop == .unlocked || markerOnly) && accessibilityTrusted()
        let secureAfter = IsSecureEventInputEnabled()
        secureInputBlocked = markerOnly || desktop == .unlocked && (secureBefore || secureAfter)
        return (desktop, accessibility)
    }

    private func currentDesktop(traceStages: Bool = false, sampleStages: Bool = false) -> DesktopStatus {
        guard active else { return .unknown }
        guard !boundary.isLatched else { secureInputBlocked = false; return .unknown }
        let assessment = desktopAssessment(traceStages: traceStages, sampleStages: sampleStages); desktopReason = assessment.reason
        return boundary.observe(assessment)
    }

    func inputMonitoringGranted() -> Bool { fixture || CGPreflightListenEventAccess() }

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
        let monitor = InputActivityMonitor(policy: policy, desktopUnlocked: { [weak self] in
            guard let self else { return false }
            let fresh = self.validateBeforeAccept()
            if !self.inputActivityStarting && (fresh.desktop != .unlocked || !fresh.accessibility || self.secureInputBlocked) {
                self.desktopEvent(fresh.desktop, fresh.accessibility)
                self.onWakeup()
            }
            return fresh.desktop == .unlocked && fresh.accessibility && !self.secureInputBlocked
        })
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
            self?.secureInputEvent()
            self?.onWakeup()
        }
        guard monitor.begin() else {
            inputActivityReason = secureInputBlocked && monitor.reason == "input-monitoring-unavailable" ? "secure-input-active" : monitor.reason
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
        active = false; secureInputBlocked = false
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    func launch(_ ticket: ReadTicket) { worker.launch(ticket) }
    func cancelRead() { worker.cancel() }
    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup { worker.abortTimedOutRead(ticket) }
    func timedOutReadCleanup() -> ReadTimeoutCleanup { worker.timedOutReadCleanup() }
    var inputActivityHealthy: Bool { fixture ? fixtureInput : inputMonitor?.isHealthy == true }
    func retireRead() { worker.retire() }
    func readyForRead() -> Bool { worker.readyForRead }
}
