import Foundation
import ApplicationServices
import CollectorCore

/// Owns the worker's `AXObserver`, its runloop source (always attached to and
/// detached from `CFRunLoopGetCurrent()`), and budgeted notification registration.
/// Receives an explicit `Target` value rather than reaching into `AXFieldProvider` internals.
final class AXSessionObserver {
    struct Target {
        let pid: pid_t
        let application: AXUIElement
        let window: AXUIElement?
        let field: AXUIElement?
        let menuActionsEnabled: Bool
        /// Per-adapter `extraObservedNotifications`; callbacks strictly set
        /// dirty bits under the shared observer budget and never read AX values.
        let extraNotifications: [(AXUIElement, CFString)]

        init(
            pid: pid_t,
            application: AXUIElement,
            window: AXUIElement?,
            field: AXUIElement?,
            menuActionsEnabled: Bool,
            extraNotifications: [(AXUIElement, CFString)] = []
        ) {
            self.pid = pid
            self.application = application
            self.window = window
            self.field = field
            self.menuActionsEnabled = menuActionsEnabled
            self.extraNotifications = extraNotifications
        }
    }

    struct Callbacks {
        let markOperation: (WorkerOperation, Int64) -> Void
        let onInvalidate: (_ focusChanged: Bool) -> Void
        let onMenuOpened: (AXUIElement) -> Void
        let onMenuClosed: (AXUIElement) -> Void
        let onMenuSelectionChanged: (AXUIElement) -> Void
        let fetchMenuBarHandles: (_ application: AXUIElement, _ pid: Int32, _ deadlineMs: Int64) -> (menuBar: AXUIElement?, appleItem: AXUIElement?)
        let hasMenuBar: () -> Bool
        let needsMenuBarHandles: () -> Bool
        let setMenuBarHandles: (_ menuBar: AXUIElement?, _ appleItem: AXUIElement?) -> Void
        let detachMenuObservers: (_ observer: AXObserver?, _ deadlineMs: Int64) -> Void
        let onObserverReleased: () -> Void
    }

    private let clock = SystemCollectorClock()
    private let callbacks: Callbacks

    private(set) var observer: AXObserver?
    private var runLoop: CFRunLoop?
    private var registrations: [(AXUIElement, CFString)] = []
    private var observedApp: AXUIElement?
    private var observedField: AXUIElement?
    private var observedWindow: AXUIElement?
    private var observedMenuActions = false
    private var observedExtraNotifications: [(AXUIElement, CFString)] = []
    private(set) var state = "unavailable"

    static func resolveExtraNotifications<Element>(
        from specs: [ObservedAXNotification],
        application: Element,
        window: Element?,
        field: Element?,
        equal: (Element, Element) -> Bool
    ) -> [(Element, String)] {
        var resolved: [(Element, String)] = []
        for spec in specs {
            guard AppAdapterSpec.isValidExtraNotificationName(spec.name) else {
                continue
            }
            let target: Element?
            switch spec.scope {
            case .application: target = application
            case .window: target = window
            case .focusedField: target = field
            }
            guard let target else { continue }
            if !resolved.contains(where: { equal($0.0, target) && $0.1 == spec.name }) {
                resolved.append((target, spec.name))
                if resolved.count >= AppAdapterSpec.maxExtraObservedNotifications { break }
            }
        }
        return resolved
    }

    static func resolveExtraNotifications(
        from specs: [ObservedAXNotification],
        application: AXUIElement,
        window: AXUIElement?,
        field: AXUIElement?
    ) -> [(AXUIElement, CFString)] {
        resolveExtraNotifications(
            from: specs,
            application: application,
            window: window,
            field: field,
            equal: { CFEqual($0, $1) }
        ).map { ($0.0, $0.1 as CFString) }
    }

    private static func sanitizeExtraRegistrations(
        _ raw: [(AXUIElement, CFString)]
    ) -> [(AXUIElement, CFString)] {
        var sanitized: [(AXUIElement, CFString)] = []
        for (element, name) in raw {
            let nameString = name as String
            guard AppAdapterSpec.isValidExtraNotificationName(nameString) else {
                continue
            }
            if !sanitized.contains(where: { CFEqual($0.0, element) && CFEqual($0.1, name) }) {
                sanitized.append((element, name))
                if sanitized.count >= AppAdapterSpec.maxExtraObservedNotifications { break }
            }
        }
        return sanitized
    }

    static func canReuseTarget<Element, Name>(
        observedApp: Element?,
        observedWindow: Element?,
        observedField: Element?,
        observedMenuActions: Bool,
        observedExtra: [(Element, Name)],
        targetApp: Element,
        targetWindow: Element?,
        targetField: Element?,
        targetMenuActions: Bool,
        targetExtra: [(Element, Name)],
        equalElement: (Element, Element) -> Bool,
        equalName: (Name, Name) -> Bool
    ) -> Bool {
        guard observedMenuActions == targetMenuActions,
              observedApp.map({ equalElement($0, targetApp) }) == true else {
            return false
        }
        let sameWindow = (observedWindow == nil && targetWindow == nil) ||
            observedWindow.flatMap { old in targetWindow.map { equalElement(old, $0) } } == true
        let sameField = (observedField == nil && targetField == nil) ||
            observedField.flatMap { old in targetField.map { equalElement(old, $0) } } == true
        guard sameWindow, sameField, observedExtra.count == targetExtra.count else {
            return false
        }
        return zip(observedExtra, targetExtra).allSatisfy { lhs, rhs in
            equalElement(lhs.0, rhs.0) && equalName(lhs.1, rhs.1)
        }
    }

    var refcon: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    func install(
        target: Target,
        hardDeadlineMs: Int64,
        phaseDeadlineMs: Int64
    ) {
        guard target.menuActionsEnabled || target.window != nil else { return }
        let sanitizedExtra = Self.sanitizeExtraRegistrations(target.extraNotifications)
        let reusable = Self.canReuseTarget(
            observedApp: observedApp,
            observedWindow: observedWindow,
            observedField: observedField,
            observedMenuActions: observedMenuActions,
            observedExtra: observedExtraNotifications,
            targetApp: target.application,
            targetWindow: target.window,
            targetField: target.field,
            targetMenuActions: target.menuActionsEnabled,
            targetExtra: sanitizedExtra,
            equalElement: { CFEqual($0, $1) },
            equalName: { CFEqual($0, $1) }
        )

        if reusable,
           let existing = observer, !registrations.isEmpty {
            if target.menuActionsEnabled, callbacks.needsMenuBarHandles(),
               let observerDeadline = AXPhaseBudget.observerDeadline(
                   nowMs: clock.monotonicMs,
                   hardDeadlineMs: hardDeadlineMs,
                   phaseDeadlineMs: phaseDeadlineMs
               ) {
                let hadMenuBar = callbacks.hasMenuBar()
                let handles = callbacks.fetchMenuBarHandles(target.application, target.pid, observerDeadline)
                callbacks.setMenuBarHandles(handles.menuBar, handles.appleItem)
                if !hadMenuBar, let menuBar = handles.menuBar {
                    let context = refcon
                    for name in [kAXMenuOpenedNotification as CFString, kAXMenuClosedNotification as CFString] {
                        let accepted = AXPhaseBudget.observerCall(
                            nowMs: { self.clock.monotonicMs },
                            deadlineMs: observerDeadline,
                            setTimeout: { NativeOperation.setTimeout(menuBar, $0) == .success },
                            perform: { NativeOperation.observerAddNotification(existing, menuBar, name, context) == .success }
                        )
                        if accepted { registrations.append((menuBar, name)) }
                    }
                }
            }
            return
        }

        guard let observerDeadline = AXPhaseBudget.observerDeadline(
            nowMs: clock.monotonicMs,
            hardDeadlineMs: hardDeadlineMs,
            phaseDeadlineMs: phaseDeadlineMs
        ) else {
            // Close the local source even when no optional IPC budget remains.
            remove(deadline: clock.monotonicMs)
            state = "unavailable"
            return
        }

        remove(deadline: observerDeadline)
        guard clock.monotonicMs < observerDeadline else { state = "unavailable"; return }

        var fetchedMenuBar: AXUIElement?
        var fetchedAppleItem: AXUIElement?
        if target.menuActionsEnabled {
            let handles = callbacks.fetchMenuBarHandles(target.application, target.pid, observerDeadline)
            fetchedMenuBar = handles.menuBar
            fetchedAppleItem = handles.appleItem
            guard clock.monotonicMs < observerDeadline else { state = "unavailable"; return }
        }

        callbacks.markOperation(.observerCreate, -1)
        var created: AXObserver?
        let status = NativeOperation.observerCreate(target.pid, { _, element, name, context in
            guard let context else { return }
            let owner = Unmanaged<AXSessionObserver>.fromOpaque(context).takeUnretainedValue()
            owner.handleCallback(element: element, notification: name as String)
        }, &created)
        guard status == .success, let created, clock.monotonicMs < observerDeadline else {
            state = "unavailable"
            return
        }

        let currentRunLoop = CFRunLoopGetCurrent()
        observer = created
        runLoop = currentRunLoop
        observedApp = target.application
        observedField = target.field
        observedWindow = target.window
        observedMenuActions = target.menuActionsEnabled
        observedExtraNotifications = sanitizedExtra
        callbacks.setMenuBarHandles(fetchedMenuBar, fetchedAppleItem)

        let context = refcon
        var notifications: [(AXUIElement, CFString)] = [
            (target.application, kAXFocusedUIElementChangedNotification as CFString),
            (target.application, kAXFocusedWindowChangedNotification as CFString),
        ]
        if let field = target.field {
            notifications += [
                (field, kAXValueChangedNotification as CFString),
                (field, kAXSelectedTextChangedNotification as CFString),
            ]
        }
        if target.menuActionsEnabled {
            notifications += [
                (target.application, kAXMenuOpenedNotification as CFString),
                (target.application, kAXMenuClosedNotification as CFString),
            ]
            if let fetchedMenuBar {
                notifications += [
                    (fetchedMenuBar, kAXMenuOpenedNotification as CFString),
                    (fetchedMenuBar, kAXMenuClosedNotification as CFString),
                ]
            }
        }
        for extra in sanitizedExtra where !notifications.contains(where: { CFEqual($0.0, extra.0) && CFEqual($0.1, extra.1) }) {
            notifications.append(extra)
        }

        for (index, registration) in notifications.enumerated() {
            let (element, name) = registration
            callbacks.markOperation(.observerAdd, Int64(index))
            let accepted = AXPhaseBudget.observerCall(
                nowMs: { self.clock.monotonicMs },
                deadlineMs: observerDeadline,
                setTimeout: { NativeOperation.setTimeout(element, $0) == .success },
                perform: { NativeOperation.observerAddNotification(created, element, name, context) == .success }
            )
            if accepted { registrations.append(registration) }
        }
        state = registrations.isEmpty ? "unavailable" : "best-effort"
        CFRunLoopAddSource(currentRunLoop, AXObserverGetRunLoopSource(created), .commonModes)
    }

    func remove(forProcessExit: Bool = false, deadline: Int64? = nil) {
        ObserverTeardown.perform(forProcessExit: forProcessExit, unregister: {
            if let observer {
                let cutoff = deadline ?? clock.monotonicMs // No unbudgeted remote cleanup on deinit.
                for (index, registration) in registrations.enumerated() {
                    let (element, name) = registration
                    callbacks.markOperation(.observerRemove, Int64(index))
                    _ = AXPhaseBudget.observerCall(
                        nowMs: { self.clock.monotonicMs },
                        deadlineMs: cutoff,
                        setTimeout: { NativeOperation.setTimeout(element, $0) == .success },
                        perform: { NativeOperation.observerRemoveNotification(observer, element, name) == .success }
                    )
                }
                callbacks.detachMenuObservers(observer, cutoff)
            }
        }, detach: {
            if let observer, let runLoop {
                CFRunLoopRemoveSource(runLoop, AXObserverGetRunLoopSource(observer), .commonModes)
            }
        }, release: {
            registrations.removeAll()
            observer = nil
            runLoop = nil
            observedApp = nil
            observedField = nil
            observedWindow = nil
            observedMenuActions = false
            observedExtraNotifications.removeAll()
            callbacks.onObserverReleased()
        })
        // Terminal retirement deliberately retains observer/registration handles.
        // SessionTransport holds this session until the ACK drains, then _exit
        // releases process-owned resources without provider IPC or ARC teardown.
    }

    internal func handleCallback(element: AXUIElement, notification: String) {
        switch notification {
        case kAXMenuOpenedNotification:
            if observedMenuActions { callbacks.onMenuOpened(element) }
        case kAXMenuClosedNotification:
            if observedMenuActions { callbacks.onMenuClosed(element) }
        case kAXSelectedChildrenChangedNotification:
            if observedMenuActions { callbacks.onMenuSelectionChanged(element) }
        default:
            // Callback carries no value/title/text. Only dirty and boundary bits.
            callbacks.onInvalidate(
                notification == kAXFocusedUIElementChangedNotification ||
                notification == kAXFocusedWindowChangedNotification
            )
        }
    }
}
