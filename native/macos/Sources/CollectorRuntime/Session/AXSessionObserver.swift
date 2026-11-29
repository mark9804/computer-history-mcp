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
        /// Reserved for PR 4 per-adapter `extraObservedNotifications`; callbacks
        /// strictly set dirty bits and never read AX values or titles.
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
    private(set) var state = "unavailable"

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
        let sameApp = observedApp.map { CFEqual($0, target.application) } == true
        let sameWindow = (observedWindow == nil && target.window == nil) ||
            observedWindow.flatMap { old in target.window.map { CFEqual(old, $0) } } == true
        let sameField = (observedField == nil && target.field == nil) ||
            observedField.flatMap { old in target.field.map { CFEqual(old, $0) } } == true

        if sameApp, sameWindow, sameField, observedMenuActions == target.menuActionsEnabled,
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
        notifications += target.extraNotifications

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
            callbacks.onObserverReleased()
        })
        // Terminal retirement deliberately retains observer/registration handles.
        // SessionTransport holds this session until the ACK drains, then _exit
        // releases process-owned resources without provider IPC or ARC teardown.
    }

    private func handleCallback(element: AXUIElement, notification: String) {
        switch notification {
        case kAXMenuOpenedNotification:
            callbacks.onMenuOpened(element)
        case kAXMenuClosedNotification:
            callbacks.onMenuClosed(element)
        case kAXSelectedChildrenChangedNotification:
            callbacks.onMenuSelectionChanged(element)
        default:
            // Callback carries no value/title/text. Only dirty and boundary bits.
            callbacks.onInvalidate(
                notification == kAXFocusedUIElementChangedNotification ||
                notification == kAXFocusedWindowChangedNotification
            )
        }
    }
}
