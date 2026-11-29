import Foundation
import CoreGraphics
import Carbon
import CollectorCore

/// Isolated worker-only passive CGEventTap used solely to distinguish commit
/// (left mouse release or Return/KP Enter) vs cancel (Escape) while an AXMenu
/// under the foreground app's top menu bar is open. Never reads coordinates,
/// Unicode strings, or arbitrary keycodes, and degrades silently if Input
/// Monitoring permission is absent.
final class MenuActionMonitor {
    private static let returnKeyCode: Int64 = 36
    private static let kpEnterKeyCode: Int64 = 76
    private static let escapeKeyCode: Int64 = 53

    private let isMenuOpen: () -> Bool
    private let onCommit: () -> Void
    private let onCancel: () -> Void
    private let onSecureInput: () -> Void

    private var tap: PassiveEventTap?
    private var active = false
    private var secureInputBlocked = false
    private var disabledByTapFault = false
    private var acceptAfterNanoseconds: UInt64 = 0
    private var timeoutRecoveryBudget = TapTimeoutRecoveryBudget()

    var isActive: Bool {
        guard active, !secureInputBlocked, !disabledByTapFault, let tap else { return false }
        return tap.isValidAndEnabled
    }

    init(
        isMenuOpen: @escaping () -> Bool,
        onCommit: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onSecureInput: @escaping () -> Void
    ) {
        self.isMenuOpen = isMenuOpen
        self.onCommit = onCommit
        self.onCancel = onCancel
        self.onSecureInput = onSecureInput
    }

    deinit { end() }

    @discardableResult
    func begin() -> Bool {
        // Reconcile an already-active tap first so a tap disabled by macOS while
        // the worker was blocked in AX IPC latches `disabledByTapFault` instead
        // of being silently recreated and resetting `timeoutRecoveryBudget`.
        if active { poll() }
        guard !secureInputBlocked, !disabledByTapFault else { return false }
        if isActive { return true }
        end()
        // Degrade gracefully without prompting or pausing capture when Input Monitoring is absent.
        guard CGPreflightListenEventAccess() else { return false }
        guard !IsSecureEventInputEnabled() else {
            suppressSecureInput()
            return false
        }
        let mask = (CGEventMask(1) << CGEventType.leftMouseUp.rawValue) |
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
        invalidate()
        timeoutRecoveryBudget.reset()
        active = true
        switch PassiveEventTap.create(eventsOfInterest: mask, runLoop: CFRunLoopGetCurrent(), handler: { [weak self] type, event in
            self?.receive(type, event)
        }) {
        case .success(let created):
            tap = created
            return true
        case .failure:
            active = false
            return false
        }
    }

    func end() {
        active = false
        tap?.invalidate()
        tap = nil
    }

    func invalidate() {
        acceptAfterNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    func suppressSecureInput() {
        end()
        if !secureInputBlocked {
            secureInputBlocked = true
            onSecureInput()
        }
    }

    func poll() {
        guard active else { return }
        if IsSecureEventInputEnabled() {
            suppressSecureInput()
            return
        }
        // Check TCC before tap health so temporary Input Monitoring revocation
        // never gets misclassified as a sticky `disabledByTapFault`.
        guard CGPreflightListenEventAccess() else {
            end()
            return
        }
        guard let tap, tap.isValidAndEnabled else {
            // Stay dormant for the remainder of this worker lifecycle without faulting capture.
            disabledByTapFault = true
            end()
            return
        }
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard active, !secureInputBlocked, !disabledByTapFault else { return }
        if type == .tapDisabledByUserInput {
            disabledByTapFault = true
            end()
            return
        }
        if type == .tapDisabledByTimeout {
            if IsSecureEventInputEnabled() {
                suppressSecureInput()
                return
            }
            guard CGPreflightListenEventAccess() else {
                end()
                return
            }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if let tap,
               timeoutRecoveryBudget.allowRecovery(nowNanoseconds: nowNanos),
               tap.reenable() {
                // Fence events timestamped during the disabled transition window,
                // then re-verify Secure Input and TCC after re-enabling.
                invalidate()
                if IsSecureEventInputEnabled() {
                    suppressSecureInput()
                    return
                }
                if !CGPreflightListenEventAccess() {
                    end()
                }
                return
            }
            disabledByTapFault = true
            end()
            return
        }
        // Fast path: do not inspect event fields when no top-menu-bar menu is open.
        guard isMenuOpen() else { return }
        guard CGPreflightListenEventAccess() else {
            end()
            return
        }
        guard let tap, tap.isValidAndEnabled else {
            disabledByTapFault = true
            end()
            return
        }
        if IsSecureEventInputEnabled() {
            suppressSecureInput()
            return
        }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let timestamp = event.timestamp
        guard InputActivityFreshness.accepts(
            timestampNanoseconds: timestamp,
            nowNanoseconds: nowNanos,
            afterNanoseconds: acceptAfterNanoseconds
        ) else {
            return
        }
        switch type {
        case .leftMouseUp:
            onCommit()
        case .keyDown:
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case Self.returnKeyCode, Self.kpEnterKeyCode:
                onCommit()
            case Self.escapeKeyCode:
                onCancel()
            default:
                break
            }
        default:
            break
        }
    }
}
