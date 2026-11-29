import Foundation
import CoreGraphics

/// RAII owner for a listen-only `CGEventTap` and its `CFRunLoopSource`.
/// Disables the tap, detaches the run loop source, and invalidates both in
/// `deinit`, structurally eliminating `Unmanaged.passUnretained` UAF risks.
final class PassiveEventTap {
    enum CreationError: Error, Equatable {
        case tapCreateFailed
        case runLoopSourceCreateFailed
        case tapNotEnabled
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var handler: ((CGEventType, CGEvent) -> Void)?

    var isValidAndEnabled: Bool {
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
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
