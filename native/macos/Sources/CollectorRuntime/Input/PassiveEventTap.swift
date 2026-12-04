import Foundation
import CoreGraphics

/// Bounds how long `poll()` defers faulting a `CFMachPort`-valid but disabled
/// `CGEventTap` so the owning `CFRunLoop` can deliver the queued OS reason
/// (`.tapDisabledByTimeout` vs `.tapDisabledByUserInput`) instead of racing it.
struct TapDisabledGraceWindow {
    enum Decision: Equatable {
        case started(nextWakeMs: Int64)
        case waiting(nextWakeMs: Int64)
        case expired
    }

    let graceMs: Int64
    let hardCeilingMs: Int64
    private var softDeadlineMs: Int64?
    private var hardDeadlineMs: Int64?
    private var beforeWaitingCount = 0
    private var lastAfterWaitingMs: Int64?

    init(graceMs: Int64 = 50, hardCeilingMs: Int64 = 500) {
        self.graceMs = graceMs
        self.hardCeilingMs = hardCeilingMs
    }

    var isPending: Bool { softDeadlineMs != nil }
    var nextWakeDeadlineMs: Int64? { softDeadlineMs }

    /// Requires the owning `CFRunLoop` to have actually entered `mach_msg` wait
    /// (via `kCFRunLoopBeforeWaiting` / `kCFRunLoopAfterWaiting`) rather than
    /// merely executing an eager `CFRunLoopPerformBlock` before Source1 polling.
    private var hasCompletedRunLoopService: Bool {
        guard let soft = softDeadlineMs else { return false }
        if beforeWaitingCount >= 2 { return true }
        if beforeWaitingCount >= 1, let afterMs = lastAfterWaitingMs, afterMs >= soft {
            return true
        }
        return false
    }

    mutating func observeDisabled(nowMs: Int64) -> Decision {
        if let soft = softDeadlineMs, let hard = hardDeadlineMs {
            if nowMs >= hard || (hasCompletedRunLoopService && nowMs >= soft) {
                reset()
                return .expired
            }
            if !hasCompletedRunLoopService && nowMs >= soft {
                let next = min(hard, nowMs + graceMs)
                softDeadlineMs = next
                return .waiting(nextWakeMs: next)
            }
            return .waiting(nextWakeMs: soft)
        }
        let soft = nowMs + graceMs
        let hard = nowMs + hardCeilingMs
        softDeadlineMs = soft
        hardDeadlineMs = hard
        beforeWaitingCount = 0
        lastAfterWaitingMs = nil
        return .started(nextWakeMs: soft)
    }

    mutating func noteBeforeWaiting() {
        guard softDeadlineMs != nil else { return }
        beforeWaitingCount += 1
    }

    mutating func noteAfterWaiting(nowMs: Int64) {
        guard softDeadlineMs != nil, beforeWaitingCount >= 1 else { return }
        lastAfterWaitingMs = nowMs
    }

    mutating func reset() {
        softDeadlineMs = nil
        hardDeadlineMs = nil
        beforeWaitingCount = 0
        lastAfterWaitingMs = nil
    }
}

/// RAII wrapper around a `CFRunLoopObserver` tracking `beforeWaiting` and
/// `afterWaiting` transitions on the owning `CFRunLoop` thread.
final class RunLoopTurnObserver {
    private var observer: CFRunLoopObserver?
    private var runLoop: CFRunLoop?

    init?(
        runLoop targetRunLoop: CFRunLoop,
        onBeforeWaiting: @escaping () -> Void,
        onAfterWaiting: @escaping () -> Void
    ) {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        guard let created = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities,
            true,
            0,
            { _, activity in
                if activity.contains(.beforeWaiting) {
                    onBeforeWaiting()
                }
                if activity.contains(.afterWaiting) {
                    onAfterWaiting()
                }
            }
        ) else {
            return nil
        }
        observer = created
        runLoop = targetRunLoop
        CFRunLoopAddObserver(targetRunLoop, created, .commonModes)
    }

    func invalidate() {
        if let observer, let runLoop {
            CFRunLoopRemoveObserver(runLoop, observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
        }
        observer = nil
        runLoop = nil
    }

    deinit {
        invalidate()
    }
}

/// Minimal control surface of a passive `CGEventTap`, enabling hermetic unit
/// tests of tap-disable and Secure Input races without live OS permissions.
protocol EventTapControlling: AnyObject {
    var status: PassiveEventTap.Status { get }
    @discardableResult func reenable() -> Bool
    func invalidate()
}

extension EventTapControlling {
    var isValidAndEnabled: Bool { status == .active }
}

/// RAII owner for a listen-only `CGEventTap` and its `CFRunLoopSource`.
/// Disables the tap, detaches the run loop source, and invalidates both in
/// `deinit`, structurally eliminating `Unmanaged.passUnretained` UAF risks.
final class PassiveEventTap: EventTapControlling {
    enum Status: Equatable {
        case active
        case disabled
        case invalid
    }

    enum CreationError: Error, Equatable {
        case tapCreateFailed
        case runLoopSourceCreateFailed
        case tapNotEnabled
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var handler: ((CGEventType, CGEvent) -> Void)?

    var status: Status {
        guard let tap, CFMachPortIsValid(tap) else { return .invalid }
        return CGEvent.tapIsEnabled(tap: tap) ? .active : .disabled
    }

    private init() {}

    static func create(
        eventsOfInterest mask: CGEventMask,
        runLoop targetRunLoop: CFRunLoop,
        handler: @escaping (CGEventType, CGEvent) -> Void
    ) -> Result<PassiveEventTap, CreationError> {
        let owner = PassiveEventTap()
        owner.handler = handler
        guard let created = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    Unmanaged<PassiveEventTap>.fromOpaque(context).takeUnretainedValue().receive(type, event)
                }
                // A listen-only tap never changes, consumes, posts or redirects an event.
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(owner).toOpaque()
        ) else {
            owner.handler = nil
            return .failure(.tapCreateFailed)
        }
        guard let createdSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0) else {
            owner.handler = nil
            CFMachPortInvalidate(created)
            return .failure(.runLoopSourceCreateFailed)
        }
        owner.tap = created
        owner.source = createdSource
        owner.runLoop = targetRunLoop
        CFRunLoopAddSource(targetRunLoop, createdSource, .commonModes)
        guard CGEvent.tapIsEnabled(tap: created) else {
            owner.invalidate()
            return .failure(.tapNotEnabled)
        }
        return .success(owner)
    }

    @discardableResult
    func reenable() -> Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func invalidate() {
        handler = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source, let runLoop {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        runLoop = nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        handler?(type, event)
    }

    deinit {
        invalidate()
    }
}
