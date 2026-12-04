import Foundation
import AppKit
import CoreGraphics
import Carbon
import CollectorCore

/// Pure sampling-window filter that skips redundant OS queries for rapid
/// same-PID drag/scroll callbacks without ever admitting unverified events.
struct InputActivityCoarseThrottle {
    let windowNanoseconds: UInt64
    private var lastPid: Int64 = 0
    private var lastAdmittedNanoseconds: UInt64 = 0

    init(windowNanoseconds: UInt64 = 40_000_000) {
        self.windowNanoseconds = windowNanoseconds
    }

    /// Returns `true` only when a continuous drag/scroll event for the same PID
    /// falls inside the active throttle window and should be dropped prior to
    /// running heavy desktop/foreground OS probes.
    func shouldDrop(category: InputActivityCategory, targetPid: Int64, nowNanoseconds: UInt64) -> Bool {
        guard category == .dragSample || category == .scrollSample else { return false }
        guard targetPid > 1, targetPid == lastPid, lastAdmittedNanoseconds > 0,
              nowNanoseconds >= lastAdmittedNanoseconds else { return false }
        return nowNanoseconds - lastAdmittedNanoseconds < windowNanoseconds
    }

    mutating func recordAdmitted(category: InputActivityCategory, targetPid: Int64, nowNanoseconds: UInt64) {
        guard category == .dragSample || category == .scrollSample else { return }
        lastPid = targetPid
        lastAdmittedNanoseconds = nowNanoseconds
    }

    mutating func reset() {
        lastPid = 0
        lastAdmittedNanoseconds = 0
    }
}

/// Sliding-window budget bounding automatic `.tapDisabledByTimeout` re-enables
/// for the coarse `InputActivityMonitor`. User-input disables never use this.
struct TapTimeoutRecoveryBudget {
    let maxRecoveries: Int
    let windowNanoseconds: UInt64
    private var attempts: [UInt64] = []

    init(maxRecoveries: Int = 3, windowNanoseconds: UInt64 = 60_000_000_000) {
        self.maxRecoveries = maxRecoveries
        self.windowNanoseconds = windowNanoseconds
    }

    mutating func allowRecovery(nowNanoseconds: UInt64) -> Bool {
        attempts.removeAll { nowNanoseconds < $0 || nowNanoseconds - $0 >= windowNanoseconds }
        guard attempts.count < maxRecoveries else { return false }
        attempts.append(nowNanoseconds)
        return true
    }

    mutating func reset() {
        attempts.removeAll()
    }
}

/// Opt-in passive listener. Constructing this object performs no OS inspection.
/// CGEvent objects never escape the synchronous callback and are never serialized.
final class InputActivityMonitor {
    typealias EventTapFactory = (
        CGEventMask,
        CFRunLoop,
        @escaping (CGEventType, CGEvent) -> Void
    ) -> Result<any EventTapControlling, PassiveEventTap.CreationError>

    private let policy: CapturePolicy
    private let desktopUnlocked: () -> Bool
    private let clock: CollectorClock
    private let tccGranted: () -> Bool
    private let secureInputProvider: () -> Bool
    private let tapFactory: EventTapFactory
    private var tap: (any EventTapControlling)?
    private var active = false
    private var acceptAfterNanoseconds: UInt64 = 0
    private var coarseThrottle = InputActivityCoarseThrottle()
    private var timeoutRecoveryBudget = TapTimeoutRecoveryBudget()
    private var disabledGrace = TapDisabledGraceWindow()
    private var turnObserver: RunLoopTurnObserver?
    private(set) var reason = "input-monitoring-unavailable"
    var sample: (InputActivitySample) -> Void = { _ in }
    var invalidated: () -> Void = {}
    var disabled: (String) -> Void = { _ in }
    var secureInput: () -> Void = {}

    var isHealthy: Bool {
        guard active, let tap else { return false }
        return tap.isValidAndEnabled
    }

    var pendingDisabledDeadlineMs: Int64? {
        active ? disabledGrace.nextWakeDeadlineMs : nil
    }

    private func suppressForSecureInput() {
        invalidateEpoch()
        invalidated()
        // Resolve fresh desktop/AX boundary priority (`locked > desktop/AX > secure-input`)
        // before reporting Secure Input so a lock screen (which also enables Secure Input)
        // or concurrent AX revocation never gets shadowed during `.readRecovery`.
        _ = desktopUnlocked()
        guard active else { return }
        reason = "secure-input-active"
        end()
        secureInput()
    }

    private func secureInputActive() -> Bool {
        guard secureInputProvider() else { return false }
        suppressForSecureInput()
        return true
    }

    init(
        policy: CapturePolicy,
        clock: CollectorClock = SystemCollectorClock(),
        tccGranted: @escaping () -> Bool = { CGPreflightListenEventAccess() },
        secureInputProvider: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        tapFactory: @escaping EventTapFactory = { mask, runLoop, handler in
            PassiveEventTap.create(eventsOfInterest: mask, runLoop: runLoop, handler: handler)
                .map { $0 as any EventTapControlling }
        },
        desktopUnlocked: @escaping () -> Bool
    ) {
        self.policy = policy
        self.clock = clock
        self.tccGranted = tccGranted
        self.secureInputProvider = secureInputProvider
        self.tapFactory = tapFactory
        self.desktopUnlocked = desktopUnlocked
    }

    deinit { end() }

    func begin() -> Bool {
        end()
        reason = "input-monitoring-unavailable"
        guard policy.enabled, policy.inputActivity == true else { return false }
        guard tccGranted() else {
            CollectorDebugTrace.record("input-activity-permission", stack: true)
            reason = "input-monitoring-required"
            return false
        }
        guard desktopUnlocked() else { return false }
        guard !secureInputProvider() else { reason = "secure-input-active"; return false }
        let types: [CGEventType] = [
            .leftMouseUp, .rightMouseUp, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        invalidateEpoch()
        timeoutRecoveryBudget.reset()
        active = true
        switch tapFactory(mask, CFRunLoopGetMain(), { [weak self] type, event in
            self?.receive(type, event)
        }) {
        case .success(let created):
            tap = created
            if !tccGranted() {
                reason = "input-monitoring-required"
                end()
                return false
            }
            if secureInputProvider() {
                reason = "secure-input-active"
                end()
                return false
            }
            return true
        case .failure(let error):
            active = false
            if !tccGranted() {
                reason = "input-monitoring-required"
            } else if secureInputProvider() {
                reason = "secure-input-active"
            }
            switch error {
            case .tapCreateFailed:
                CollectorDebugTrace.record("input-activity-tap-create", stack: true)
            case .runLoopSourceCreateFailed:
                CollectorDebugTrace.record("input-activity-source-create", stack: true)
            case .tapNotEnabled:
                break
            }
            return false
        }
    }

    private func clearDisabledGrace() {
        disabledGrace.reset()
        turnObserver?.invalidate()
        turnObserver = nil
    }

    func end() {
        active = false
        clearDisabledGrace()
        tap?.invalidate()
        tap = nil
        coarseThrottle.reset()
        timeoutRecoveryBudget.reset()
    }

    /// Native-only fence: a recent queued event cannot be relabeled into a newer epoch.
    /// This never calls invalidated(), so the engine's clear callback cannot recurse.
    func invalidateEpoch() {
        acceptAfterNanoseconds = DispatchTime.now().uptimeNanoseconds
        coarseThrottle.reset()
    }

    private func fail(_ reason: String) {
        CollectorDebugTrace.record("input-activity-failed", flags: ["required": reason == "input-monitoring-required", "disabled": reason == "input-monitoring-disabled"], stack: true)
        self.reason = reason
        end(); invalidated(); disabled(reason)
    }

    /// Called by the control tick even if no input reaches the callback.
    func poll() {
        guard active, let tap else { return }
        if !tccGranted() { fail("input-monitoring-required"); return }
        switch tap.status {
        case .active:
            clearDisabledGrace()
            _ = secureInputActive()
        case .invalid:
            fail("input-monitoring-disabled")
        case .disabled:
            // Immediately fence and clear any buffered bucket while the tap is disabled.
            invalidateEpoch()
            invalidated()
            guard !secureInputProvider() else {
                suppressForSecureInput()
                return
            }
            switch disabledGrace.observeDisabled(nowMs: clock.monotonicMs) {
            case .started:
                turnObserver?.invalidate()
                turnObserver = RunLoopTurnObserver(
                    runLoop: CFRunLoopGetMain(),
                    onBeforeWaiting: { [weak self] in
                        guard let self, self.active else { return }
                        self.disabledGrace.noteBeforeWaiting()
                    },
                    onAfterWaiting: { [weak self] in
                        guard let self, self.active else { return }
                        self.disabledGrace.noteAfterWaiting(nowMs: self.clock.monotonicMs)
                    }
                )
                CollectorDebugTrace.record("input-activity-tap-disabled-grace")
            case .waiting:
                break
            case .expired:
                fail("input-monitoring-disabled")
            }
        }
    }

    private func foreground() -> ApplicationIdentity? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let identity = AppIdentityGate.identity(app),
              ApplicationPolicy.allows(identity.applicationId, policy: policy),
              AppIdentityGate.permittedApplication(app, policy: policy) else { return nil }
        return identity
    }

    /// Not a field-safety assertion: only global Secure Input + desktop + exact app metadata.
    /// Used at bucket flush time by `CollectorEngine.flushInputActivity()`.
    func validate(application: ApplicationIdentity) -> Bool {
        guard active, let tap, tap.isValidAndEnabled else { return false }
        guard tccGranted() else { fail("input-monitoring-required"); return false }
        guard !secureInputActive(), desktopUnlocked(),
              foreground() == application, !secureInputActive(), active else { invalidated(); return false }
        return true
    }

    private func classifyEvent(_ type: CGEventType, _ event: CGEvent) -> InputActivityCategory? {
        switch type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return .pointerRelease
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return .dragSample
        case .scrollWheel:
            return .scrollSample
        case .keyDown:
            // No keycode, Unicode, keyboard layout, location, deltas or event descriptions.
            let flags = event.flags
            guard flags.contains(.maskCommand) || flags.contains(.maskControl),
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return nil }
            return .shortcutPress
        default:
            return nil
        }
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard active else { return }
        if type == .tapDisabledByUserInput {
            clearDisabledGrace()
            guard tccGranted() else { fail("input-monitoring-required"); return }
            fail("input-monitoring-disabled"); return
        }
        if type == .tapDisabledByTimeout {
            clearDisabledGrace()
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            invalidateEpoch()
            invalidated()
            guard tccGranted() else { fail("input-monitoring-required"); return }
            guard !secureInputProvider() else { suppressForSecureInput(); return }
            guard timeoutRecoveryBudget.allowRecovery(nowNanoseconds: nowNanos) else {
                fail("input-monitoring-disabled")
                return
            }
            let unlocked = desktopUnlocked()
            // `desktopUnlocked()` may synchronously fire `desktopEvent` (screen lock,
            // AX revocation, or Secure Input) which already ends this monitor and records
            // the true pause reason; never overwrite that reason with `input-monitoring-disabled`.
            guard active else { return }
            guard !secureInputProvider() else { suppressForSecureInput(); return }
            guard unlocked, let tap, tap.reenable() else {
                guard tccGranted() else { fail("input-monitoring-required"); return }
                guard !secureInputProvider() else { suppressForSecureInput(); return }
                fail("input-monitoring-disabled")
                return
            }
            // Refresh the epoch fence AFTER `desktopUnlocked()` and `tap.reenable()`
            // complete so HID events generated during the disabled transition window
            // cannot cross the re-enable boundary, then re-verify TCC & Secure Input.
            invalidateEpoch()
            guard tccGranted() else { fail("input-monitoring-required"); return }
            guard !secureInputProvider() else { suppressForSecureInput(); return }
            CollectorDebugTrace.record("input-activity-tap-reenabled")
            return
        }
        // Short-circuit on tap status before running heavy synchronous desktop/AX
        // probes: pre-queued events ahead of `.tapDisabledByTimeout` must neither
        // run redundant IPCs nor wipe the grace window; invalid ports fail immediately.
        guard let tap else {
            guard tccGranted() else { fail("input-monitoring-required"); return }
            fail("input-monitoring-disabled")
            return
        }
        switch tap.status {
        case .active:
            clearDisabledGrace()
        case .disabled:
            invalidated()
            return
        case .invalid:
            guard tccGranted() else { fail("input-monitoring-required"); return }
            fail("input-monitoring-disabled")
            return
        }
        guard let category = classifyEvent(type, event) else { return }
        // Timestamp is inspected only to reject delayed/future callbacks. It is not retained.
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let timestamp = event.timestamp
        guard InputActivityFreshness.accepts(timestampNanoseconds: timestamp, nowNanoseconds: nowNanos, afterNanoseconds: acceptAfterNanoseconds) else {
            invalidated(); return
        }
        guard !secureInputActive() else { return }
        let targetPid = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard targetPid > 1, targetPid <= Int64(Int32.max) else { invalidated(); return }
        // Pre-probe drop for rapid same-PID scroll/drag events avoids saturating
        // SkyLight/IOKit inside a 120-240Hz trackpad gesture without admitting
        // any event past a privacy gate.
        if coarseThrottle.shouldDrop(category: category, targetPid: targetPid, nowNanoseconds: nowNanos) {
            return
        }
        guard tccGranted() else { fail("input-monitoring-required"); return }
        guard desktopUnlocked(), active, let identity = foreground(),
              Int64(identity.processId) == targetPid else { invalidated(); return }
        // Post-gate check without duplicating the synchronous desktop/foreground IPCs.
        guard !secureInputActive(), active, self.tap?.isValidAndEnabled == true else { invalidated(); return }
        // Desktop and bundle metadata checks are synchronous, but not bounded OS calls.
        // Recheck age after them so a stalled callback never turns an old event into new activity.
        let postNanos = DispatchTime.now().uptimeNanoseconds
        guard InputActivityFreshness.accepts(timestampNanoseconds: timestamp, nowNanoseconds: postNanos, afterNanoseconds: acceptAfterNanoseconds) else {
            invalidated(); return
        }
        coarseThrottle.recordAdmitted(category: category, targetPid: targetPid, nowNanoseconds: postNanos)
        sample(InputActivitySample(application: identity, category: category, callbackTimeMs: clock.unixMs))
    }
}
