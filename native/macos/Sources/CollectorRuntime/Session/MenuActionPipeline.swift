import Foundation
import AppKit
import ApplicationServices
import Carbon
import CollectorCore

/// Isolated foreground top menu bar tracking and commit pipeline owned by
/// `AXWorkerSession`. Reuses `AXMetadataBatch.readLight` and `AXValueCodec` so
/// menu inspection shares the exact same type-checked AX decoding and privacy
/// suppression rules as surface capture.
final class MenuActionPipeline {
    struct Context {
        let currentTicket: () -> ReadTicket?
        let boundApplication: () -> ApplicationIdentity?
        let observer: () -> AXObserver?
        let observerRefcon: () -> UnsafeMutableRawPointer?
        let isRetiring: () -> Bool
        let isSecureInputDetected: () -> Bool
        let desktopReadable: () -> Bool
        let suppressSecureInput: () -> Void
    }

    private let clock = SystemCollectorClock()
    private let context: Context

    private(set) var appMenuBar: AXUIElement?
    private(set) var appleMenuBarItem: AXUIElement?
    private var menuTracking = MenuTrackingStateMachine<AXUIElement, ResolvedMenuPath>(same: { CFEqual($0, $1) })
    private var menuObservers: [AXUIElement] = []
    var menuMonitor: MenuActionMonitor?
    private var pendingMenuActions: [MenuActionRecord] = []
    private var pendingMenuTracking: Bool?
    private var lastReportedMenuTracking = false

    var hasMenuBar: Bool { appMenuBar != nil }
    var needsMenuBarHandles: Bool { appMenuBar == nil || appleMenuBarItem == nil }
    var hasPendingFrame: Bool { !pendingMenuActions.isEmpty || pendingMenuTracking != nil }
    var hasActiveMonitor: Bool { menuMonitor?.isActive == true }
    var hasPendingDisabledGrace: Bool { menuMonitor?.isPendingDisabledGrace == true }

    init(context: Context) {
        self.context = context
    }

    deinit {
        menuMonitor?.end()
    }

    func setMenuBarHandles(menuBar: AXUIElement?, appleItem: AXUIElement?) {
        appMenuBar = menuBar
        appleMenuBarItem = appleItem
    }

    func takeMenuTracking() -> Bool? {
        let value = pendingMenuTracking
        pendingMenuTracking = nil
        return value
    }

    func takeNextMenuAction() -> MenuActionRecord? {
        pendingMenuActions.isEmpty ? nil : pendingMenuActions.removeFirst()
    }

    func poll() {
        menuMonitor?.poll()
    }

    private func noteMenuTracking(_ active: Bool) {
        guard active != lastReportedMenuTracking else { return }
        lastReportedMenuTracking = active
        pendingMenuTracking = active
    }

    func clearState(forSecureInput: Bool = false, emitStopTracking: Bool = false) {
        pendingMenuActions.removeAll()
        let reset = menuTracking.reset()
        if !context.isRetiring() { detachMenuObservers(reset.removed) }
        if emitStopTracking {
            if let changed = reset.trackingChanged { noteMenuTracking(changed) }
        } else {
            pendingMenuTracking = nil
            lastReportedMenuTracking = false
        }
        if forSecureInput {
            menuMonitor?.suppressSecureInput()
        } else {
            if !context.isRetiring() {
                menuMonitor?.poll(allowGrace: false)
            }
            menuMonitor?.end()
            if context.isRetiring() {
                menuMonitor = nil
            }
        }
    }

    func resetForObserverRelease() {
        menuObservers.removeAll()
        appMenuBar = nil
        appleMenuBarItem = nil
        let reset = menuTracking.reset()
        if let changed = reset.trackingChanged { noteMenuTracking(changed) }
    }

    func detachAllMenuObservers(from observer: AXObserver?, deadlineMs: Int64) {
        guard let observer else { return }
        for menu in menuObservers {
            _ = AXPhaseBudget.observerCall(
                nowMs: { self.clock.monotonicMs },
                deadlineMs: deadlineMs,
                setTimeout: { NativeOperation.setTimeout(menu, $0) == .success },
                perform: {
                    NativeOperation.observerRemoveNotification(
                        observer,
                        menu,
                        kAXSelectedChildrenChangedNotification as CFString
                    ) == .success
                }
            )
        }
    }

    func ensureMenuMonitor(_ ticket: ReadTicket) {
        guard ticket.policy.menuActions == true, !context.isRetiring(), !context.isSecureInputDetected() else { return }
        if let existing = menuMonitor {
            if !existing.isActive { _ = existing.begin() }
            return
        }
        let monitor = MenuActionMonitor(
            isMenuOpen: { [weak self] in self?.menuTracking.isTracking ?? false },
            onCommit: { [weak self] in self?.handleMenuCommit() },
            onCancel: { [weak self] in self?.handleMenuCancel() },
            onSecureInput: { [weak self] in self?.context.suppressSecureInput() }
        )
        if monitor.begin() {
            menuMonitor = monitor
        }
    }

    func fetchMenuBarHandles(
        application: AXUIElement,
        expectedPid: Int32,
        deadlineMs: Int64
    ) -> (menuBar: AXUIElement?, appleItem: AXUIElement?) {
        guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
              NativeOperation.setTimeout(application, timeout) == .success else { return (nil, nil) }
        var barRef: CFTypeRef?
        let barStatus = NativeOperation.copyValue(application, kAXMenuBarAttribute as CFString, &barRef)
        guard barStatus == .success, let menuBar = AXValueCodec.element(barRef) else { return (nil, nil) }
        var barPid: pid_t = 0
        guard let pidTimeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
              NativeOperation.setTimeout(menuBar, pidTimeout) == .success,
              NativeOperation.getPid(menuBar, &barPid) == .success,
              barPid == expectedPid else { return (nil, nil) }
        // Read ONLY index 0 (Apple menu item) without enumerating menu bar children.
        var firstSlice: CFArray?
        var appleItem: AXUIElement?
        if let childTimeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
           NativeOperation.setTimeout(menuBar, childTimeout) == .success,
           NativeOperation.copyValues(menuBar, kAXChildrenAttribute as CFString, 0, 1, &firstSlice) == .success,
           let array = firstSlice, CFArrayGetCount(array) == 1,
           let firstElement = AXValueCodec.arrayElement(array, at: 0) {
            appleItem = AXValueCodec.element(firstElement)
        }
        return (menuBar, appleItem)
    }

    private func currentFrontmostApplication(_ expected: ApplicationIdentity, policy: CapturePolicy) -> NSRunningApplication? {
        guard let running = WorkerProgress.withValue(api: .frontmostApplication, { NSWorkspace.shared.frontmostApplication }),
              let identity = WorkerProgress.withValue(api: .applicationIdentity, { AppIdentityGate.identity(running) }),
              identity == expected,
              ApplicationPolicy.allows(identity.applicationId, policy: policy),
              AppIdentityGate.permittedApplication(running, policy: policy) else { return nil }
        return running
    }

    private func browserWindowPermitsMenuRead(
        running: NSRunningApplication,
        expected: ApplicationIdentity,
        policy: CapturePolicy,
        deadlineMs: Int64
    ) -> Bool {
        let adapter = AppAdapterRegistry.shared.adapter(for: expected.applicationId)
        let isBrowserCandidate = !AppIdentityGate.permittedNonBrowser(running)
        let application = AXUIElementCreateApplication(expected.processId)

        func readWindow(_ attr: CFString) -> BrowserWindowReference<AXUIElement> {
            guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
                  NativeOperation.setTimeout(application, timeout) == .success else { return .failure }
            var value: CFTypeRef?
            switch NativeOperation.copyValue(application, attr, &value) {
            case .success:
                guard let win = AXValueCodec.element(value) else { return .failure }
                return .window(win)
            case .noValue, .attributeUnsupported:
                return .absent
            default:
                return .failure
            }
        }

        func readWindowCount() -> BrowserWindowCountRead {
            guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
                  NativeOperation.setTimeout(application, timeout) == .success else { return .failure }
            var rawCount: CFIndex = 0
            let status = NativeOperation.getCount(application, kAXWindowsAttribute as CFString, &rawCount)
            guard status == .success, rawCount >= 0 else { return .failure }
            return .count(Int(rawCount))
        }

        func inspect(_ window: AXUIElement) -> BrowserWindowInspection {
            var winPid: pid_t = 0
            guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
                  NativeOperation.setTimeout(window, timeout) == .success,
                  NativeOperation.getPid(window, &winPid) == .success,
                  winPid == expected.processId else { return .failure }
            let facts = AXMetadataBatch.read(element: window, permit: {
                guard let t = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: self.clock.monotonicMs, deadlineMs: deadlineMs) else { return false }
                return NativeOperation.setTimeout(window, t) == .success
            })
            guard facts.status == .success else { return .failure }
            if facts.role == "AXWindow", !facts.hasSensitiveEvidence,
               let title = facts.safeTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !BrowserGate.isPrivateWindowTitle(title) {
                guard BrowserChromeInspector.inspect(
                    window: window,
                    expectedPid: expected.processId,
                    timeoutSeconds: 0.05,
                    deadlineMs: deadlineMs
                ) == .verifiedNormal else { return .failure }
            }
            return .inspected(role: facts.role, hasSensitiveEvidence: facts.hasSensitiveEvidence, safeTitle: facts.safeTitle)
        }

        return BrowserMenuWindowGate.allowsMenuRead(
            applicationId: expected.applicationId,
            isBrowserCandidate: isBrowserCandidate,
            spec: adapter.spec,
            policy: policy,
            same: { CFEqual($0, $1) },
            focusedWindow: { readWindow(kAXFocusedWindowAttribute as CFString) },
            mainWindow: { readWindow(kAXMainWindowAttribute as CFString) },
            windowCount: readWindowCount,
            inspectWindow: inspect
        )
    }

    private func inspectMenuNode(_ element: AXUIElement, isLeaf: Bool, expectedPid: Int32, deadlineMs: Int64) -> MenuNodeMetadata? {
        guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
              NativeOperation.setTimeout(element, timeout) == .success else { return nil }
        var pid: pid_t = 0
        guard NativeOperation.getPid(element, &pid) == .success else { return nil }
        let facts = AXMetadataBatch.readLight(element: element, permit: {
            guard let batchTimeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: self.clock.monotonicMs, deadlineMs: deadlineMs) else { return false }
            return NativeOperation.setTimeout(element, batchTimeout) == .success
        })
        guard facts.status == .success else { return nil }

        let role = facts.role
        let subrole = facts.subroleRead
        let protectedContent = facts.protectedRead
        let enabled = facts.menuEnabled
        let safe = pid == expectedPid && !facts.hasSensitiveEvidence &&
            TextSecurityGate.mayTraverse(subrole: subrole, protectedContent: protectedContent)
        let title: String? = safe ? facts.safeTitle : nil
        let description: String? = safe ? facts.safeDescription : nil

        var childCount: Int? = nil
        if isLeaf && safe && role == "AXMenuItem" && enabled != false {
            guard let countTimeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
                  NativeOperation.setTimeout(element, countTimeout) == .success else { return nil }
            var rawCount: CFIndex = 0
            let countStatus = NativeOperation.getCount(element, kAXChildrenAttribute as CFString, &rawCount)
            switch countStatus {
            case .success: childCount = max(0, Int(rawCount))
            case .noValue, .attributeUnsupported: childCount = 0
            default: childCount = nil
            }
        }
        return MenuNodeMetadata(
            pid: pid,
            role: role,
            subrole: subrole,
            protectedContent: protectedContent,
            enabled: enabled,
            title: title,
            description: description,
            childCount: childCount
        )
    }

    private func readMenuParent(_ element: AXUIElement, deadlineMs: Int64) -> AXUIElement? {
        guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
              NativeOperation.setTimeout(element, timeout) == .success else { return nil }
        var value: CFTypeRef?
        guard NativeOperation.copyValue(element, kAXParentAttribute as CFString, &value) == .success else { return nil }
        return AXValueCodec.element(value)
    }

    private func detachMenuObservers(_ menus: [AXUIElement]) {
        guard !menus.isEmpty else { return }
        let cutoff = clock.monotonicMs + 20
        for menu in menus {
            if let observer = context.observer() {
                _ = AXPhaseBudget.observerCall(
                    nowMs: { self.clock.monotonicMs },
                    deadlineMs: cutoff,
                    setTimeout: { NativeOperation.setTimeout(menu, $0) == .success },
                    perform: {
                        NativeOperation.observerRemoveNotification(
                            observer,
                            menu,
                            kAXSelectedChildrenChangedNotification as CFString
                        ) == .success
                    }
                )
            }
            menuObservers.removeAll { CFEqual($0, menu) }
        }
    }

    private func pruneStaleMenu(_ menu: AXUIElement) {
        let transition = menuTracking.prune(menu)
        if !transition.removed.isEmpty {
            detachMenuObservers(transition.removed)
        } else {
            detachMenuObservers([menu])
        }
        if let tracking = transition.trackingChanged {
            noteMenuTracking(tracking)
        }
    }

    func handleMenuOpened(_ element: AXUIElement) {
        guard !context.isRetiring(), !context.isSecureInputDetected(),
              let ticket = context.currentTicket(), ticket.policy.enabled, ticket.policy.menuActions == true,
              let expected = context.boundApplication(), let observer = context.observer(),
              let refcon = context.observerRefcon() else { return }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            context.suppressSecureInput(); return
        }
        let deadlineMs = clock.monotonicMs + 120
        // Pre-read privacy gate BEFORE any menu AX read, observer registration, or menuTracking update.
        guard context.desktopReadable(),
              WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }),
              let running = currentFrontmostApplication(expected, policy: ticket.policy),
              browserWindowPermitsMenuRead(running: running, expected: expected, policy: ticket.policy, deadlineMs: deadlineMs) else {
            clearState(emitStopTracking: true)
            return
        }

        if appMenuBar == nil || appleMenuBarItem == nil {
            let appEl = AXUIElementCreateApplication(expected.processId)
            let handles = fetchMenuBarHandles(application: appEl, expectedPid: expected.processId, deadlineMs: min(clock.monotonicMs + 50, deadlineMs))
            appMenuBar = handles.menuBar
            appleMenuBarItem = handles.appleItem
        }
        guard let menuBar = appMenuBar, let appleItem = appleMenuBarItem else { return }

        guard let kind = MenuPathResolver.classifyOpenedMenu(
            menu: element,
            expectedPid: expected.processId,
            appMenuBar: menuBar,
            appleMenuBarItem: appleItem,
            openMenus: menuTracking.openMenus,
            same: { CFEqual($0, $1) },
            inspect: { self.inspectMenuNode($0, isLeaf: false, expectedPid: expected.processId, deadlineMs: deadlineMs) },
            parent: { self.readMenuParent($0, deadlineMs: deadlineMs) },
            shouldContinue: { !self.context.isRetiring() && !self.context.isSecureInputDetected() && self.clock.monotonicMs < deadlineMs }
        ) else { return }

        let transition = menuTracking.menuOpened(element, isTopLevel: kind == .topLevel)
        detachMenuObservers(transition.removed)
        if let tracking = transition.trackingChanged {
            noteMenuTracking(tracking)
        }

        if !menuObservers.contains(where: { CFEqual($0, element) }) {
            guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
                  NativeOperation.setTimeout(element, timeout) == .success else {
                pruneStaleMenu(element); return
            }
            let status = NativeOperation.observerAddNotification(
                observer,
                element,
                kAXSelectedChildrenChangedNotification as CFString,
                refcon
            )
            switch status {
            case .success, .notificationAlreadyRegistered:
                menuObservers.append(element)
            case .invalidUIElement, .cannotComplete:
                pruneStaleMenu(element)
            default:
                pruneStaleMenu(element)
            }
        }
    }

    func handleMenuClosed(_ element: AXUIElement) {
        guard !context.isRetiring() else { return }
        let transition = menuTracking.menuClosed(element)
        if !transition.removed.isEmpty {
            detachMenuObservers(transition.removed)
        } else if menuObservers.contains(where: { CFEqual($0, element) }) {
            detachMenuObservers([element])
        }
        if let tracking = transition.trackingChanged {
            noteMenuTracking(tracking)
        }
    }

    func handleMenuSelectionChanged(_ menu: AXUIElement) {
        guard !context.isRetiring(), !context.isSecureInputDetected(),
              let ticket = context.currentTicket(), ticket.policy.enabled, ticket.policy.menuActions == true,
              let expected = context.boundApplication(),
              let menuBar = appMenuBar, let appleItem = appleMenuBarItem,
              menuTracking.isTracking else { return }
        let deadlineMs = clock.monotonicMs + 120
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            context.suppressSecureInput(); return
        }
        guard context.desktopReadable(),
              WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }),
              let running = currentFrontmostApplication(expected, policy: ticket.policy) else {
            menuTracking.cancel(); return
        }
        // Pre-read privacy gate for browsers: never read menu item titles on a private window.
        guard browserWindowPermitsMenuRead(running: running, expected: expected, policy: ticket.policy, deadlineMs: deadlineMs) else {
            clearState(emitStopTracking: true)
            return
        }
        guard let timeout = AXPhaseBudget.messagingTimeout(configuredSeconds: 0.05, nowMs: clock.monotonicMs, deadlineMs: deadlineMs),
              NativeOperation.setTimeout(menu, timeout) == .success else {
            menuTracking.cancel(); return
        }
        var selectedRef: CFTypeRef?
        let status = NativeOperation.copyValue(menu, kAXSelectedChildrenAttribute as CFString, &selectedRef)
        if status == .invalidUIElement || status == .cannotComplete {
            pruneStaleMenu(menu)
            return
        }
        guard status == .success, let array = AXValueCodec.array(selectedRef),
              CFArrayGetCount(array) == 1,
              let leaf = AXValueCodec.arrayElement(array, at: 0).flatMap({ AXValueCodec.element($0) }) else {
            // Empty or malformed selection: clear highlight so clicking outside never commits.
            menuTracking.cancel(); return
        }

        let resolved = MenuPathResolver.resolve(
            leaf: leaf,
            expectedPid: expected.processId,
            appMenuBar: menuBar,
            appleMenuBarItem: appleItem,
            same: { CFEqual($0, $1) },
            inspect: { self.inspectMenuNode($0, isLeaf: $1, expectedPid: expected.processId, deadlineMs: deadlineMs) },
            parent: { self.readMenuParent($0, deadlineMs: deadlineMs) },
            shouldContinue: { !self.context.isRetiring() && !self.context.isSecureInputDetected() && self.clock.monotonicMs < deadlineMs }
        )
        // Post-read dual gate before caching volatile highlight.
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            context.suppressSecureInput(); return
        }
        guard context.desktopReadable(),
              WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }),
              currentFrontmostApplication(expected, policy: ticket.policy) != nil else {
            menuTracking.cancel(); return
        }
        menuTracking.updateSelection(resolved, from: menu, nowMs: clock.monotonicMs)
    }

    private func handleMenuCancel() {
        menuTracking.cancel()
    }

    private func handleMenuCommit() {
        guard !context.isRetiring(), !context.isSecureInputDetected(),
              let ticket = context.currentTicket(), ticket.policy.enabled, ticket.policy.menuActions == true,
              let expected = context.boundApplication() else {
            menuTracking.cancel(); return
        }
        // Consume volatile highlight once so duplicate triggers can never double-fire.
        guard let resolved = menuTracking.commit(nowMs: clock.monotonicMs) else { return }
        let deadlineMs = clock.monotonicMs + 80
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            context.suppressSecureInput(); return
        }
        guard context.desktopReadable(),
              WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }),
              let running = currentFrontmostApplication(expected, policy: ticket.policy) else { return }
        guard browserWindowPermitsMenuRead(running: running, expected: expected, policy: ticket.policy, deadlineMs: deadlineMs) else {
            clearState(emitStopTracking: true)
            return
        }
        let privateState = AppIdentityGate.privateState(for: running)
        guard privateState == "normal" || (ticket.policy.applicationScope == "denylist" && ticket.policy.allowBrowserContent == true) else { return }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            context.suppressSecureInput(); return
        }
        guard context.desktopReadable() else { return }
        let record = MenuActionRecord(
            application: expected,
            path: resolved.path,
            truncated: resolved.truncated,
            observedAtMs: clock.unixMs,
            privateState: privateState,
            captureEpoch: ticket.captureEpoch,
            foregroundGeneration: ticket.foregroundGeneration ?? 0,
            focusGeneration: ticket.focusGeneration ?? 0,
            policyRevision: ticket.policyRevision,
            fieldSecurity: ticket.policy.fieldSecurityMode
        )
        guard record.isValid else { return }
        if pendingMenuActions.count >= MenuPathLimits.maxPendingRecords {
            pendingMenuActions.removeFirst()
        }
        pendingMenuActions.append(record)
    }
}
