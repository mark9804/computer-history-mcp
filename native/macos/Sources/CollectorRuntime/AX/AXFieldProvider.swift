import Foundation
import AppKit
import ApplicationServices
import CollectorCore
import Darwin
import Carbon

struct AXBoundaryDiagnostic {
    private var evidence = SurfaceReadDiagnostics()
    private(set) var deadlineExceeded = false
    var failure: SurfaceReadFailure? { evidence.failure }

    func failureIfRejected(_ accepted: Bool) -> SurfaceReadFailure? {
        accepted ? nil : failure ?? .boundaryUnverified
    }

    mutating func note(_ failure: SurfaceReadFailure, deadlineExceeded: Bool = false) {
        guard failure.isRequiredBoundaryFailure else { return }
        evidence.note(failure)
        self.deadlineExceeded = self.deadlineExceeded || deadlineExceeded
    }

    mutating func noteComparison<Value: Equatable>(_ actual: Value?, expected: Value) {
        if let actual, actual != expected { note(.boundaryMismatch) }
    }

    mutating func noteAXStatus(_ status: AXError) {
        switch status {
        case .success, .noValue, .attributeUnsupported: break
        default: note(.boundaryAXFailed)
        }
    }

    mutating func noteAttribute<Value>(_ read: AXMetadataBatch.AttributeRead<Value>) {
        switch read {
        case .apiFailure(let error): noteAXStatus(error)
        case .null, .malformed: note(.boundaryAXFailed)
        case .value, .attributeUnsupported, .noValue, .notRead: break
        }
    }
}

/// Worker-process AX client implementing focused-field reading, unfocused window
/// anchoring, and selection reads. Per-surface traversal state lives in a scoped
/// `AXSurfaceBackendSession` created only for the duration of `readSurface`.
final class AXFieldProvider: TextFieldProvider {
    enum AnchorState {
        case unresolved
        case focused(field: AXUIElement, window: AXUIElement, topLevelOwnership: Bool)
        case unfocusedWindow(window: AXUIElement, requiresAbsentFocus: Bool)
    }

    let expected: ApplicationIdentity
    let policy: CapturePolicy
    let adapter: any AppAdapter
    let privateState: String
    var debugReadId: Int64 = 0
    var recoverableFocusDeadline: Int64?
    private let timeout: Float
    var app: AXUIElement?
    private(set) var anchor: AnchorState = .unresolved
    private let preverifiedNormalBrowserWindow: AXUIElement?
    private var verifiedNormalBrowserWindows: [AXUIElement] = []
    private(set) var focusObservation: FocusElementRead<AXUIElement> = .failure
    private(set) var privateWindowBlocked = false
    private(set) var sensitiveWindowBlocked = false
    /// Window metadata snapshot captured during resolution (for browsers and
    /// unfocused windows), allowing `SurfaceReadAnchor` creation with zero extra IPC.
    private(set) var lastWindowMetadata: AXMetadataBatch.Snapshot?
    private var windowBoundaryFailed = false
    private var ownershipBoundaryFailed = false
    private var surfaceFailures = SurfaceReadDiagnostics()
    private struct VerifiedApplicationKey: Equatable {
        let processId: pid_t
        let bundleId: String
        let launchTimeInterval: TimeInterval
    }

    var requiredSurfaceBoundary = false
    private var boundaryDiagnostic: AXBoundaryDiagnostic?
    private var verifiedApplicationKey: VerifiedApplicationKey?

    var field: AXUIElement? {
        if case .focused(let element, _, _) = anchor { return element }
        return nil
    }

    var window: AXUIElement? {
        switch anchor {
        case .focused(_, let win, _), .unfocusedWindow(let win, _): return win
        case .unresolved: return nil
        }
    }

    var isWindowOnly: Bool {
        if case .unfocusedWindow = anchor { return true }
        return false
    }

    private var topLevelOwnership: Bool {
        if case .focused(_, _, let topLevel) = anchor { return topLevel }
        return false
    }

    var canFallbackToUnfocusedWindow: Bool {
        guard !windowBoundaryFailed, !privateWindowBlocked, !sensitiveWindowBlocked, !secureInputObserved, surfaceFailure != .securityExcluded else { return false }
        if focusObservation.isExplicitlyAbsent { return true }
        return lastFocusResolveStatus != .notPermitted && !lastFocusResolveDeadlineExceeded
    }

    var deadlineMonotonicMs: Int64 = Int64.max
    private var sampleTextBudget = ReadBudget(maxTextUnits: 8192)
    private var activeBudget: ReadBudget?
    private weak var activeSurfaceSession: AXSurfaceBackendSession?
    private(set) var surfaceReadUnits = 0

    var surfaceFailure: SurfaceReadFailure? { surfaceFailures.failure }
    func noteSurfaceFailure(_ failure: SurfaceReadFailure) { surfaceFailures.note(failure) }
    var actualTextReadUnits: Int { sampleTextBudget.textUnits }
    var sampleTextBudgetViolated: Bool { sampleTextBudget.textViolated }
    var remainingSampleTextUnits: Int { sampleTextBudget.remainingTextUnits }

    init(
        expected: ApplicationIdentity,
        timeoutMs: Int,
        policy: CapturePolicy? = nil,
        adapter: (any AppAdapter)? = nil,
        privateState: String? = nil,
        preverifiedNormalBrowserWindow: AXUIElement? = nil
    ) {
        self.expected = expected
        self.policy = policy ?? CapturePolicy(allowedApplicationIds: [expected.applicationId])
        self.adapter = adapter ?? AppAdapterRegistry.shared.adapter(for: expected.applicationId)
        self.timeout = Float(max(1, min(timeoutMs, 5_000))) / 1_000
        self.privateState = privateState ?? AppIdentityGate.privateState(for: expected)
        self.preverifiedNormalBrowserWindow = preverifiedNormalBrowserWindow
        self.verifiedNormalBrowserWindows = preverifiedNormalBrowserWindow.map { [$0] } ?? []
    }

    func captureBoundaryDiagnostic<Value>(_ check: () -> Value) -> (Value, AXBoundaryDiagnostic) {
        let outer = boundaryDiagnostic
        boundaryDiagnostic = AXBoundaryDiagnostic()
        defer { boundaryDiagnostic = outer }
        let result = check()
        return (result, boundaryDiagnostic ?? AXBoundaryDiagnostic())
    }

    @discardableResult
    private func checkRequiredBoundary(_ check: () -> Bool) -> Bool {
        let (accepted, evidence) = captureBoundaryDiagnostic(check)
        if !accepted {
            surfaceFailures.noteRequiredBoundaryFailure(evidence: evidence.failure)
            if let failure = evidence.failure {
                boundaryDiagnostic?.note(failure, deadlineExceeded: evidence.deadlineExceeded)
            }
        }
        return accepted
    }

    func noteBoundaryDiagnostic(_ failure: SurfaceReadFailure, deadlineExceeded: Bool = false) {
        boundaryDiagnostic?.note(failure, deadlineExceeded: deadlineExceeded)
    }

    private func sameBoundaryHandle(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool {
        let equal = CFEqual(lhs, rhs)
        if !equal { boundaryDiagnostic?.note(.boundaryMismatch) }
        return equal
    }

    var currentDeadlineMs: Int64 {
        if let ctx = activeSurfaceSession?.activeSurfaceContext { return min(deadlineMonotonicMs, ctx.effectiveDeadlineMs) }
        if let budget = activeBudget { return min(deadlineMonotonicMs, budget.activeDeadlineMs) }
        return deadlineMonotonicMs
    }

    func boundaryBeforeDeadline(deadlineMs: Int64? = nil) -> Bool {
        let stageDeadline = currentDeadlineMs
        let cutoff = deadlineMs.map { min(stageDeadline, $0) } ?? stageDeadline
        let now = SystemCollectorClock().monotonicMs
        if now < cutoff { return true }
        // Only record a stage boundary timeout when the real stage deadline has
        // expired; tighter optional caller sub-deadlines (e.g. 20ms geometry)
        // must not pollute required boundary diagnostics.
        if now >= stageDeadline {
            boundaryDiagnostic?.note(.boundaryIncomplete, deadlineExceeded: true)
        }
        return false
    }

    func chargeTextUnits(_ units: Int, requested: Int? = nil) -> Bool {
        let okSample = sampleTextBudget.consumeText(units, requested: requested)
        let okContext = activeSurfaceSession?.activeSurfaceContext?.recordBackendText(units, requested: requested) ?? true
        return okSample && okContext && !sampleTextBudget.textViolated
    }

    private func accountText(_ value: String?, requested: Int? = nil) -> String? {
        if let value {
            _ = chargeTextUnits(value.utf16.count, requested: requested)
        }
        return sampleTextBudget.textViolated ? nil : value
    }

    var secureInput: () -> Void = {}
    private(set) var secureInputObserved = false
    var isOwnershipBoundaryFailed: Bool { ownershipBoundaryFailed }
    var isWindowBoundaryFailed: Bool { windowBoundaryFailed }

    func checkApplication() -> TextFieldApplicationCheck {
        guard !secureInputObserved else { return .secureInput }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            secureInputObserved = true
            secureInput()
            return .secureInput
        }
        guard let current = WorkerProgress.withValue(api: .frontmostApplication, { NSWorkspace.shared.frontmostApplication }) else {
            return .unavailable
        }
        if let verified = verifiedApplicationKey,
           current.processIdentifier == verified.processId,
           current.bundleIdentifier == verified.bundleId,
           current.launchDate?.timeIntervalSince1970 == verified.launchTimeInterval {
            return .available(expected)
        }
        guard let bundleId = current.bundleIdentifier else {
            return .unavailable
        }
        if case let .denied(reason, code) = ApplicationPolicy.evaluate(bundleId, policy: policy) {
            return .denied(reason: reason, code: code)
        }
        guard AppIdentityGate.permittedApplication(current, policy: policy) else {
            return .denied(reason: "policy-boundary", code: .browserExcluded)
        }
        guard let identity = WorkerProgress.withValue(api: .applicationIdentity, { AppIdentityGate.identity(current) }) else {
            return .unavailable
        }
        guard identity == expected else {
            boundaryDiagnostic?.note(.boundaryMismatch)
            return .focusChanged
        }
        if let launchDate = current.launchDate {
            verifiedApplicationKey = VerifiedApplicationKey(
                processId: current.processIdentifier,
                bundleId: bundleId,
                launchTimeInterval: launchDate.timeIntervalSince1970
            )
        }
        return .available(expected)
    }

    func application() -> ApplicationIdentity? {
        if case .available(let resolved) = checkApplication() {
            return resolved
        }
        return nil
    }

    func permitCall(_ attributeCost: Int = 1, deadlineMs: Int64? = nil) -> Bool {
        guard attributeCost > 0 else { return false }
        let stageDeadline = currentDeadlineMs
        let now = SystemCollectorClock().monotonicMs
        guard boundaryBeforeDeadline(deadlineMs: deadlineMs) else {
            if now >= stageDeadline, activeSurfaceSession?.activeSurfaceContext != nil || activeBudget != nil {
                noteSurfaceFailure(.timeBudget)
            }
            return false
        }
        if sampleTextBudget.textViolated { return false }
        if let ctx = activeSurfaceSession?.activeSurfaceContext {
            let allowed = ctx.recordBackendCalls(attributeCost)
            if !allowed {
                boundaryDiagnostic?.note(.boundaryIncomplete)
                noteSurfaceFailure(.callBudget)
            }
            return allowed
        }
        if activeBudget != nil {
            let allowed = activeBudget!.consumeCalls(attributeCost, nowMs: now)
            if !allowed {
                boundaryDiagnostic?.note(.boundaryIncomplete)
                noteSurfaceFailure(.callBudget)
            }
            return allowed
        }
        return true
    }

    func permitCall(
        on element: AXUIElement,
        attributeCost: Int = 1,
        deadlineMs: Int64? = nil,
        onFailure: ((AXError?) -> Void)? = nil
    ) -> Bool {
        guard permitCall(attributeCost, deadlineMs: deadlineMs) else { onFailure?(nil); return false }
        let now = SystemCollectorClock().monotonicMs
        let stageDeadline = currentDeadlineMs
        let cutoff = deadlineMs.map { min(stageDeadline, $0) } ?? stageDeadline
        guard let seconds = AXPhaseBudget.messagingTimeout(configuredSeconds: timeout, nowMs: now, deadlineMs: cutoff) else {
            if now >= stageDeadline { boundaryDiagnostic?.note(.boundaryIncomplete, deadlineExceeded: true) }
            onFailure?(nil)
            return false
        }
        let status = NativeOperation.setTimeout(element, seconds)
        guard status == .success else {
            boundaryDiagnostic?.note(.boundaryAXFailed)
            onFailure?(status)
            return false
        }
        guard boundaryBeforeDeadline(deadlineMs: deadlineMs) else { onFailure?(nil); return false }
        return true
    }

    private func recordMetadataDiagnostics(_ snapshot: AXMetadataBatch.Snapshot) {
        if requiredSurfaceBoundary && snapshot.hasSensitiveEvidence {
            noteSurfaceFailure(.securityExcluded)
        }
        switch snapshot.status {
        case .apiFailure(let error): boundaryDiagnostic?.noteAXStatus(error)
        case .malformed: boundaryDiagnostic?.note(.boundaryAXFailed)
        case .notPermitted, .success: break
        }
        boundaryDiagnostic?.noteAttribute(snapshot.roleStatus)
        boundaryDiagnostic?.noteAttribute(snapshot.subroleStatus)
        boundaryDiagnostic?.noteAttribute(snapshot.protectedStatus)
        if snapshot.hasSensitiveEvidence { boundaryDiagnostic?.note(.securityExcluded) }
    }

    func metadata(_ element: AXUIElement) -> AXMetadataBatch.Snapshot {
        let snapshot = AXMetadataBatch.read(element: element, permit: {
            self.permitCall(on: element, attributeCost: AXMetadataBatch.requestCost)
        })
        recordMetadataDiagnostics(snapshot)
        return snapshot
    }

    func securityMetadata(_ element: AXUIElement) -> AXMetadataBatch.Snapshot {
        let snapshot = AXMetadataBatch.readSecurity(element: element, permit: {
            self.permitCall(on: element, attributeCost: AXMetadataBatch.requestCost)
        })
        recordMetadataDiagnostics(snapshot)
        return snapshot
    }

    var shouldBlockPrivateWindows: Bool {
        BrowserGate.shouldBlockPrivateWindows(
            applicationId: expected.applicationId,
            spec: adapter.spec,
            isBrowserCandidate: privateState == "user-authorized"
        )
    }

    func markPrivateWindowBlocked() {
        privateWindowBlocked = true
        boundaryDiagnostic?.note(.securityExcluded)
        noteSurfaceFailure(.securityExcluded)
    }

    /// Evaluates whether a browser window must be blocked as private/incognito.
    /// When blocked, latches `privateWindowBlocked` and records `.securityExcluded`
    /// on both `boundaryDiagnostic` and `surfaceFailures` in one place.
    func rejectIfPrivateWindow(_ windowElement: AXUIElement, facts: AXMetadataBatch.Snapshot) -> Bool {
        guard shouldBlockPrivateWindows else { return false }
        // Fail closed when a browser window title cannot be read or is empty (matching BrowserMenuWindowGate).
        guard let title = facts.safeTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            markPrivateWindowBlocked()
            return true
        }
        if BrowserGate.isPrivateWindowTitle(title) {
            markPrivateWindowBlocked()
            return true
        }
        if verifiedNormalBrowserWindows.contains(where: { CFEqual($0, windowElement) }) {
            return false
        }
        switch BrowserChromeInspector.inspect(
            window: windowElement,
            expectedPid: expected.processId,
            timeoutSeconds: timeout,
            deadlineMs: currentDeadlineMs
        ) {
        case .verifiedNormal:
            if verifiedNormalBrowserWindows.count < 4 {
                verifiedNormalBrowserWindows.append(windowElement)
            }
            return false
        case .privateDetected, .inconclusive:
            markPrivateWindowBlocked()
            return true
        }
    }

    private func activeWindowAttribute(_ application: AXUIElement, allowMainFallback: Bool) -> AXUIElement? {
        switch windowReference(application, kAXFocusedWindowAttribute as CFString) {
        case .value(let win):
            return win
        case .absent where allowMainFallback:
            return elementAttribute(application, kAXMainWindowAttribute as CFString)
        case .absent, .rejected:
            return nil
        }
    }

    private func focusWindowWithFallback(
        _ application: AXUIElement,
        allowMainFallback: Bool,
        onFailure: @escaping FocusResolveFailure
    ) -> AXUIElement? {
        switch windowReference(application, kAXFocusedWindowAttribute as CFString, onFailure: onFailure) {
        case .value(let win):
            return win
        case .absent where allowMainFallback:
            guard let mainWindow = focusWindowRead(application, kAXMainWindowAttribute as CFString, onFailure: onFailure) else {
                return nil
            }
            guard verifyOwnershipWindow(mainWindow, fatalOnFailure: false) else {
                onFailure(.unavailable, nil)
                return nil
            }
            return mainWindow
        case .absent, .rejected:
            return nil
        }
    }

    func attribute(_ element: AXUIElement, _ name: CFString, deadlineMs: Int64? = nil) -> CFTypeRef? {
        guard permitCall(on: element, deadlineMs: deadlineMs) else { return nil }
        var value: CFTypeRef?
        let status = NativeOperation.copyValue(element, name, &value)
        guard status == .success else {
            boundaryDiagnostic?.noteAXStatus(status)
            return nil
        }
        if value == nil { boundaryDiagnostic?.note(.boundaryAXFailed) }
        return value
    }

    func elementAttribute(_ element: AXUIElement, _ name: CFString) -> AXUIElement? {
        guard let value = attribute(element, name) else { return nil }
        guard let typed = AXValueCodec.element(value) else {
            boundaryDiagnostic?.note(.boundaryAXFailed)
            return nil
        }
        return typed
    }

    private enum FocusResolveStage: String {
        case application, focusedElement = "focused-element", focusedWindow = "focused-window"
        case elementWindow = "element-window", windowMatch = "window-match", fieldPID = "field-pid"
    }
    enum FocusResolveStatus: String {
        case unavailable, notPermitted = "not-permitted", noValue = "no-value", unsupported
        case apiError = "api-error", malformed, mismatch
        static func axFailure(_ error: AXError) -> Self {
            switch error { case .noValue: return .noValue; case .attributeUnsupported: return .unsupported; default: return .apiError }
        }
    }
    private typealias FocusResolveFailure = (FocusResolveStatus, AXError?) -> Void

    private func focusedElementRead(
        _ application: AXUIElement,
        onFailure: FocusResolveFailure? = nil,
        recoverableDeadline: Int64? = nil
    ) -> FocusElementRead<AXUIElement> {
        guard permitCall(on: application, onFailure: { onFailure?($0 == nil ? .notPermitted : .apiError, $0) }) else { return .failure }
        var value: CFTypeRef?
        let copy = { NativeOperation.copyValue(application, kAXFocusedUIElementAttribute as CFString, &value) }
        let status = recoverableDeadline.map { WorkerProgress.initialFocus(deadlineMs: $0, copy) } ?? copy()
        switch status {
        case .success:
            guard let typed = AXValueCodec.element(value) else {
                boundaryDiagnostic?.note(.boundaryAXFailed)
                onFailure?(.malformed, status)
                return .malformed
            }
            return .element(typed)
        case .noValue:
            onFailure?(.noValue, status); return .noValue
        case .attributeUnsupported:
            onFailure?(.unsupported, status); return .attributeUnsupported
        default:
            boundaryDiagnostic?.noteAXStatus(status)
            onFailure?(.apiError, status)
            return .failure
        }
    }

    private func focusWindowRead(_ element: AXUIElement, _ name: CFString, onFailure: @escaping FocusResolveFailure) -> AXUIElement? {
        guard permitCall(on: element, onFailure: { onFailure($0 == nil ? .notPermitted : .apiError, $0) }) else { return nil }
        var value: CFTypeRef?
        let status = NativeOperation.copyValue(element, name, &value)
        guard status == .success else {
            boundaryDiagnostic?.noteAXStatus(status)
            onFailure(.axFailure(status), status)
            return nil
        }
        guard let typed = AXValueCodec.element(value) else {
            boundaryDiagnostic?.note(.boundaryAXFailed)
            onFailure(.malformed, status)
            return nil
        }
        return typed
    }

    private func windowReference(_ element: AXUIElement, _ name: CFString, onFailure: FocusResolveFailure? = nil) -> WindowReference<AXUIElement> {
        guard permitCall(on: element, onFailure: { onFailure?($0 == nil ? .notPermitted : .apiError, $0) }) else { return .rejected }
        var value: CFTypeRef?
        let status = NativeOperation.copyValue(element, name, &value)
        switch status {
        case .success:
            guard let typed = AXValueCodec.element(value) else {
                boundaryDiagnostic?.note(.boundaryAXFailed)
                onFailure?(.malformed, status)
                return .rejected
            }
            return .value(typed)
        case .noValue, .attributeUnsupported:
            onFailure?(.axFailure(status), status)
            return .absent
        default:
            boundaryDiagnostic?.noteAXStatus(status)
            onFailure?(.apiError, status)
            return .rejected
        }
    }

    private func parentChainElement(_ element: AXUIElement, onFailure: FocusResolveFailure? = nil) -> AXUIElement? {
        guard permitCall(on: element, onFailure: { onFailure?($0 == nil ? .notPermitted : .apiError, $0) }) else { return nil }
        var value: CFTypeRef?
        let status = NativeOperation.copyValue(element, kAXParentAttribute as CFString, &value)
        switch status {
        case .success:
            guard let typed = AXValueCodec.element(value) else {
                boundaryDiagnostic?.note(.boundaryAXFailed)
                onFailure?(.malformed, status)
                return nil
            }
            return typed
        case .noValue, .attributeUnsupported:
            onFailure?(.axFailure(status), status)
            return nil
        default:
            boundaryDiagnostic?.noteAXStatus(status)
            onFailure?(.apiError, status)
            return nil
        }
    }

    private func matchesWindow(
        _ element: AXUIElement,
        _ expectedWindow: AXUIElement,
        allowTopLevel: Bool,
        fatalOnTopLevelFailure: Bool = true,
        onFailure: FocusResolveFailure? = nil
    ) -> WindowOwnership.Route? {
        WindowOwnership.match(
            expectedWindow: expectedWindow,
            allowTopLevel: allowTopLevel,
            direct: { self.windowReference(element, kAXWindowAttribute as CFString, onFailure: onFailure) },
            topLevel: { self.windowReference(element, kAXTopLevelUIElementAttribute as CFString, onFailure: onFailure) },
            same: {
                let same = self.sameBoundaryHandle($0, $1)
                if !same { onFailure?(.mismatch, nil) }
                return same
            },
            verifyTopLevelWindow: {
                let valid = self.verifyOwnershipWindow($0, fatalOnFailure: fatalOnTopLevelFailure)
                if !valid { onFailure?(.unavailable, nil) }
                return valid
            },
            shouldContinue: { !self.ownershipBoundaryFailed && self.boundaryBeforeDeadline() },
            parentChain: {
                WindowOwnership.walkParentChain(
                    from: element,
                    expectedWindow: expectedWindow,
                    parent: { self.parentChainElement($0, onFailure: onFailure) },
                    same: { CFEqual($0, $1) },
                    verifyHop: { ancestor in
                        guard let pid = self.readBoundaryPID(ancestor) else {
                            onFailure?(.unavailable, nil)
                            return false
                        }
                        guard self.boundaryPIDMatches(pid) else {
                            onFailure?(pid > 1 ? .mismatch : .malformed, nil)
                            return false
                        }
                        return true
                    },
                    shouldContinue: { !self.ownershipBoundaryFailed && self.boundaryBeforeDeadline() }
                )
            }
        )
    }

    /// Reads the local `pid_t` stored in an `AXUIElement` handle without Mach IPC.
    /// Exempt from `ReadBudget` call charges and `AXUIElementSetMessagingTimeout`
    /// while still enforcing stage deadlines and text-budget aborts.
    private func readBoundaryPID(_ element: AXUIElement) -> pid_t? {
        let stageDeadline = currentDeadlineMs
        let now = SystemCollectorClock().monotonicMs
        guard boundaryBeforeDeadline() else {
            if now >= stageDeadline, activeSurfaceSession?.activeSurfaceContext != nil || activeBudget != nil {
                noteSurfaceFailure(.timeBudget)
            }
            return nil
        }
        guard !sampleTextBudget.textViolated, activeSurfaceSession?.activeSurfaceContext?.isAborted != true else {
            return nil
        }
        var pid: pid_t = 0
        let status = NativeOperation.getPid(element, &pid)
        guard status == .success else {
            boundaryDiagnostic?.note(.boundaryAXFailed)
            return nil
        }
        return pid
    }

    private func boundaryPIDMatches(_ pid: pid_t) -> Bool {
        if pid != expected.processId {
            boundaryDiagnostic?.note(pid > 1 ? .boundaryMismatch : .boundaryAXFailed)
            return false
        }
        return true
    }

    func boundaryRole(_ role: String?, matches expected: String) -> Bool {
        if let role, role != expected {
            boundaryDiagnostic?.note(role.isEmpty || expected.isEmpty ? .boundaryAXFailed : .boundaryMismatch)
        }
        return role == expected
    }

    private func verifyOwnershipWindow(_ element: AXUIElement, fatalOnFailure: Bool = true) -> Bool {
        let accepted = checkRequiredBoundary {
            guard application() != nil, let pid = readBoundaryPID(element), boundaryPIDMatches(pid) else { return false }
            let facts = shouldBlockPrivateWindows ? metadata(element) : securityMetadata(element)
            if facts.hasSensitiveEvidence {
                noteSurfaceFailure(.securityExcluded)
                return false
            }
            if rejectIfPrivateWindow(element, facts: facts) { return false }
            return boundaryRole(facts.role, matches: "AXWindow") &&
                TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead)
        }
        if !accepted && fatalOnFailure { ownershipBoundaryFailed = true }
        return accepted
    }

    private(set) var lastFocusResolveStatus: FocusResolveStatus?
    private(set) var lastFocusResolveDeadlineExceeded = false

    func resolveFocusedField() -> Bool {
        let (resolved, evidence) = captureBoundaryDiagnostic { resolveFocusedFieldCore() }
        lastFocusResolveDeadlineExceeded = !resolved && evidence.deadlineExceeded
        return resolved
    }

    private func mainBrowserWindowBlocked(application: AXUIElement, excluding windowElement: AXUIElement) -> Bool {
        guard shouldBlockPrivateWindows else { return false }
        // Mirror BrowserMenuWindowGate: a non-private dialog/sheet over an
        // Incognito AXMainWindow must fail closed for both focused and unfocused reads.
        switch windowReference(application, kAXMainWindowAttribute as CFString) {
        case .value(let mainWindow):
            guard !CFEqual(mainWindow, windowElement) else { return false }
            let mainFacts = metadata(mainWindow)
            if mainFacts.hasSensitiveEvidence {
                noteSurfaceFailure(.securityExcluded)
                return true
            }
            return rejectIfPrivateWindow(mainWindow, facts: mainFacts)
        case .absent:
            return false
        case .rejected:
            markPrivateWindowBlocked()
            return true
        }
    }

    enum SelfFocusedWindowDecision: Equatable {
        case fallbackToUnfocusedWindow
        case sensitiveBlocked
        case boundaryFailed(status: FocusResolveStatus, surfaceFailure: SurfaceReadFailure, error: AXError?)
    }

    /// Evaluates whether a window reporting `AXFocusedUIElement == AXFocusedWindow`
    /// may safely route to unfocused-window capture or must fail closed on a
    /// sensitive/unverifiable window boundary.
    static func evaluateSelfFocusedWindow(
        expectedPID: pid_t,
        windowPID: pid_t?,
        preverifiedBrowserWindow: Bool,
        securitySnapshot: () -> AXMetadataBatch.Snapshot
    ) -> SelfFocusedWindowDecision {
        guard let windowPID else {
            return .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryAXFailed, error: nil)
        }
        guard windowPID == expectedPID else {
            return .boundaryFailed(
                status: windowPID > 1 ? .mismatch : .malformed,
                surfaceFailure: windowPID > 1 ? .boundaryMismatch : .boundaryAXFailed,
                error: nil
            )
        }
        if preverifiedBrowserWindow {
            return .fallbackToUnfocusedWindow
        }
        let facts = securitySnapshot()
        if facts.hasSensitiveEvidence {
            return .sensitiveBlocked
        }
        if facts.status == .notPermitted {
            return .boundaryFailed(status: .notPermitted, surfaceFailure: .boundaryIncomplete, error: nil)
        }
        guard facts.status == .success,
              facts.role == "AXWindow",
              TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
            return .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryUnverified, error: facts.status.axError)
        }
        return .fallbackToUnfocusedWindow
    }

    private func resolveFocusedFieldCore() -> Bool {
        anchor = .unresolved
        verifiedNormalBrowserWindows = preverifiedNormalBrowserWindow.map { [$0] } ?? []
        privateWindowBlocked = false
        lastWindowMetadata = nil
        windowBoundaryFailed = false
        focusObservation = .failure
        ownershipBoundaryFailed = false
        var resolved = false
        var failure: (stage: FocusResolveStage, status: FocusResolveStatus, error: AXError?) = (.application, .unavailable, nil)
        func failed(_ stage: FocusResolveStage) -> FocusResolveFailure {
            { status, error in failure = (stage, status, error) }
        }
        defer {
            lastFocusResolveStatus = resolved ? nil : (boundaryDiagnostic?.failure == .boundaryMismatch ? .mismatch : failure.status)
        }
        guard application() != nil else { return false }
        let application = AXUIElementCreateApplication(expected.processId)
        app = application
        focusObservation = focusedElementRead(application, onFailure: failed(.focusedElement), recoverableDeadline: recoverableFocusDeadline)
        guard case let .element(focused) = focusObservation else { return false }
        let allowTopLevel = policy.captureScope == "window" && adapter.spec.windowAnchor.allowsTopLevelFallback
        guard let focusedWindow = focusWindowWithFallback(application, allowMainFallback: allowTopLevel, onFailure: failed(.focusedWindow)) else { return false }
        var resolvedWindowFacts: AXMetadataBatch.Snapshot?
        if shouldBlockPrivateWindows {
            let windowFacts = metadata(focusedWindow)
            if windowFacts.hasSensitiveEvidence {
                noteSurfaceFailure(.securityExcluded)
                return false
            }
            if rejectIfPrivateWindow(focusedWindow, facts: windowFacts) { return false }
            if mainBrowserWindowBlocked(application: application, excluding: focusedWindow) {
                return false
            }
            resolvedWindowFacts = windowFacts
        }
        // When an app reports the AXWindow itself as AXFocusedUIElement (common in
        // GPU-drawn toolkits such as Blender GHOST, SDL/GLFW, and CAD viewports),
        // there is no focused child control. Verify PID and non-sensitive window
        // security before short-circuiting so non-window scopes and sensitive
        // non-browser windows still fail closed, while safe windows route straight
        // to the unfocused-window surface path without attaching an input context.
        if CFEqual(focused, focusedWindow) {
            switch Self.evaluateSelfFocusedWindow(
                expectedPID: expected.processId,
                windowPID: readBoundaryPID(focusedWindow),
                preverifiedBrowserWindow: resolvedWindowFacts != nil,
                securitySnapshot: { self.securityMetadata(focusedWindow) }
            ) {
            case .fallbackToUnfocusedWindow:
                failure = (.elementWindow, .noValue, nil)
                return false
            case .sensitiveBlocked:
                markSensitiveWindowBlocked()
                failure = (.elementWindow, .unavailable, nil)
                return false
            case let .boundaryFailed(status, surfaceFailure, error):
                markWindowBoundaryFailed(surfaceFailure, deadlineExceeded: status == .notPermitted)
                failure = (.elementWindow, status, error)
                return false
            }
        }
        guard let route = matchesWindow(focused, focusedWindow, allowTopLevel: allowTopLevel, onFailure: failed(.elementWindow)) else { return false }
        var fieldPID: pid_t = 0
        guard permitCall(on: focused, onFailure: { failure = (.fieldPID, $0 == nil ? .notPermitted : .apiError, $0) }) else { return false }
        let pidStatus = NativeOperation.getPid(focused, &fieldPID)
        guard pidStatus == .success else { failure = (.fieldPID, .apiError, pidStatus); return false }
        guard boundaryPIDMatches(fieldPID) else {
            failure = (.fieldPID, fieldPID > 1 ? .mismatch : .malformed, pidStatus)
            return false
        }
        lastWindowMetadata = resolvedWindowFacts
        anchor = .focused(field: focused, window: focusedWindow, topLevelOwnership: route == .topLevel || route == .parentChain)
        resolved = true
        return true
    }

    enum BrowserWindowPrivacyStatus: Equatable {
        case verifiedNormal
        case privateOrSensitive(isPrivate: Bool)
        case inconclusive
    }

    /// Read-only foreground browser window privacy verification used when no
    /// focused field was resolved in `focused`/`region` scope (or when an
    /// unfocused-window read failed before surface capture). Never mutates
    /// `surfaceFailures` on non-privacy boundary errors so `isTypedNegativeFocus`
    /// and surface gap diagnostics stay unpolluted.
    func checkForegroundBrowserWindowPrivacy() -> BrowserWindowPrivacyStatus {
        if privateWindowBlocked { return .privateOrSensitive(isPrivate: true) }
        if surfaceFailure == .securityExcluded { return .privateOrSensitive(isPrivate: false) }
        guard shouldBlockPrivateWindows else { return .verifiedNormal }
        guard boundaryBeforeDeadline() else { return .inconclusive }
        guard let appElement = app, application() != nil else { return .inconclusive }

        func inspectCandidate(_ window: AXUIElement) -> BrowserWindowPrivacyStatus {
            guard let pid = readBoundaryPID(window), pid == expected.processId else { return .inconclusive }
            let facts = metadata(window)
            guard facts.status == .success else { return .inconclusive }
            if facts.hasSensitiveEvidence { return .privateOrSensitive(isPrivate: false) }
            guard facts.role == "AXWindow",
                  TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
                return .inconclusive
            }
            guard boundaryBeforeDeadline() else { return .inconclusive }
            if rejectIfPrivateWindow(window, facts: facts) { return .privateOrSensitive(isPrivate: true) }
            return .verifiedNormal
        }

        switch windowReference(appElement, kAXFocusedWindowAttribute as CFString) {
        case .rejected:
            guard boundaryBeforeDeadline() else { return .inconclusive }
            markPrivateWindowBlocked()
            return .privateOrSensitive(isPrivate: true)
        case .value(let focusedWindow):
            let focusedStatus = inspectCandidate(focusedWindow)
            if case .privateOrSensitive = focusedStatus { return focusedStatus }
            switch windowReference(appElement, kAXMainWindowAttribute as CFString) {
            case .rejected:
                guard boundaryBeforeDeadline() else { return .inconclusive }
                markPrivateWindowBlocked()
                return .privateOrSensitive(isPrivate: true)
            case .value(let mainWindow) where !CFEqual(mainWindow, focusedWindow):
                let mainStatus = inspectCandidate(mainWindow)
                if case .privateOrSensitive = mainStatus { return mainStatus }
                return focusedStatus == .verifiedNormal && mainStatus == .verifiedNormal ? .verifiedNormal : .inconclusive
            case .value, .absent:
                return focusedStatus
            }
        case .absent:
            switch windowReference(appElement, kAXMainWindowAttribute as CFString) {
            case .rejected:
                guard boundaryBeforeDeadline() else { return .inconclusive }
                markPrivateWindowBlocked()
                return .privateOrSensitive(isPrivate: true)
            case .value(let mainWindow):
                return inspectCandidate(mainWindow)
            case .absent:
                return .inconclusive
            }
        }
    }

    private func readAbsentBoundaryFocus(_ application: AXUIElement) -> FocusElementRead<AXUIElement> {
        let observed = focusedElementRead(application)
        if case .element = observed { boundaryDiagnostic?.note(.boundaryMismatch) }
        return observed
    }

    func markSensitiveWindowBlocked() {
        sensitiveWindowBlocked = true
        noteSurfaceFailure(.securityExcluded)
        boundaryDiagnostic?.note(.securityExcluded)
    }

    func markWindowBoundaryFailed(_ failure: SurfaceReadFailure, deadlineExceeded: Bool = false) {
        windowBoundaryFailed = true
        noteSurfaceFailure(failure)
        boundaryDiagnostic?.note(failure, deadlineExceeded: deadlineExceeded)
    }

    func resolveUnfocusedWindow() -> Bool {
        lastWindowMetadata = nil
        guard policy.captureScope == "window",
              adapter.spec.windowAnchor.allowsUnfocusedWindow,
              canFallbackToUnfocusedWindow,
              field == nil, let app else { return false }
        activeBudget = ReadBudget(
            deadlineMs: deadlineMonotonicMs,
            finalValidationReserveMs: 0,
            maxCalls: 768,
            validationReserveCalls: 32,
            maxTextUnits: min(8192, policy.maxTextCodeUnits)
        )
        if case .element(let focused) = focusObservation {
            let focusedFacts = securityMetadata(focused)
            if focusedFacts.hasSensitiveEvidence {
                noteSurfaceFailure(.securityExcluded)
                activeBudget = nil
                return false
            }
            // Fail closed if the focused element's security metadata or role could not
            // be proven safe (e.g. cross-process AutoFill/password helper view).
            guard focusedFacts.status == .success,
                  let focusedRole = focusedFacts.role, !focusedRole.isEmpty,
                  TextSecurityGate.mayTraverse(subrole: focusedFacts.subroleRead, protectedContent: focusedFacts.protectedRead) else {
                activeBudget = nil
                return false
            }
        }
        noteSurfaceFailure(.anchorUnavailable)
        let allowMainFallback = adapter.spec.windowAnchor.allowsTopLevelFallback
        let shouldContinueWindowCheck: () -> Bool = {
            guard self.boundaryBeforeDeadline() else { return false }
            guard (self.activeBudget?.remainingCalls ?? 0) > 0 else {
                self.boundaryDiagnostic?.note(.boundaryIncomplete)
                return false
            }
            return true
        }
        let requiresAbsent = focusObservation.isExplicitlyAbsent
        let (candidate, evidence) = captureBoundaryDiagnostic { () -> AXUIElement? in
            if requiresAbsent {
                return WindowFocusAnchor.resolve(
                    policy: policy,
                    expectedApplication: expected,
                    application: { self.application() },
                    focus: { self.readAbsentBoundaryFocus(app) },
                    window: { self.activeWindowAttribute(app, allowMainFallback: allowMainFallback) },
                    inspectWindow: { self.validUnfocusedWindow($0) },
                    sameWindow: { self.sameBoundaryHandle($0, $1) },
                    shouldContinue: shouldContinueWindowCheck
                )
            }
            // Fallback for windows whose focused element cannot be resolved to a
            // text field while the foreground window itself is valid and non-sensitive.
            guard shouldContinueWindowCheck(), application() == expected,
                  shouldContinueWindowCheck(),
                  let first = activeWindowAttribute(app, allowMainFallback: allowMainFallback),
                  shouldContinueWindowCheck(),
                  validUnfocusedWindow(first),
                  shouldContinueWindowCheck(),
                  let final = activeWindowAttribute(app, allowMainFallback: allowMainFallback),
                  shouldContinueWindowCheck(),
                  sameBoundaryHandle(first, final),
                  shouldContinueWindowCheck(),
                  application() == expected else { return nil }
            return first
        }
        guard let resolved = candidate else {
            if let failure = evidence.failure { noteSurfaceFailure(failure) }
            activeBudget = nil
            lastWindowMetadata = nil
            anchor = .unresolved
            return false
        }
        surfaceFailures = SurfaceReadDiagnostics()
        anchor = .unfocusedWindow(window: resolved, requiresAbsentFocus: requiresAbsent)
        return true
    }

    func finishWindowSampling() {
        activeBudget = nil
    }

    /// Transitions window-sampling budget from the optional phase into hard
    /// final validation so the reserved 350ms hard deadline applies while
    /// preserving cumulative call accounting across anchor + surface reads.
    func beginFinalWindowValidation(hardDeadlineMs: Int64) {
        deadlineMonotonicMs = hardDeadlineMs
        activeBudget = activeBudget?.transitioningToFinalValidation(hardDeadlineMs: hardDeadlineMs)
    }

    private func validUnfocusedWindow(_ element: AXUIElement) -> Bool {
        inspectValidUnfocusedWindow(element).valid
    }

    func inspectValidUnfocusedWindow(_ element: AXUIElement) -> (valid: Bool, rect: SurfaceAbsoluteRect?) {
        var safeRect: SurfaceAbsoluteRect?
        let accepted = checkRequiredBoundary {
            guard !windowBoundaryFailed, !privateWindowBlocked, !sensitiveWindowBlocked, application() != nil,
                  let pid = readBoundaryPID(element), boundaryPIDMatches(pid) else { return false }
            let facts = metadata(element)
            if facts.hasSensitiveEvidence {
                markSensitiveWindowBlocked()
                return false
            }
            if rejectIfPrivateWindow(element, facts: facts) { return false }
            if shouldBlockPrivateWindows {
                guard let app else {
                    markPrivateWindowBlocked()
                    return false
                }
                if mainBrowserWindowBlocked(application: app, excluding: element) {
                    return false
                }
            }
            guard boundaryRole(facts.role, matches: "AXWindow"),
                  TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
                return false
            }
            lastWindowMetadata = facts
            safeRect = facts.safeRect
            return true
        }
        if !accepted && isWindowOnly { windowBoundaryFailed = true }
        return (accepted, accepted ? safeRect : nil)
    }

    // MARK: - Explicit-Element AX Accessors (No Instance-Field Mutation)

    func role(of element: AXUIElement) -> String? {
        guard let value = attribute(element, kAXRoleAttribute as CFString) else { return nil }
        guard let role = AXValueCodec.string(value) else { boundaryDiagnostic?.note(.boundaryAXFailed); return nil }
        if role == "AXSecureTextField" {
            boundaryDiagnostic?.note(.securityExcluded)
            if requiredSurfaceBoundary { noteSurfaceFailure(.securityExcluded) }
        }
        return role
    }

    func role() -> String? {
        field.flatMap(role(of:))
    }

    func finalSurfaceRole(onBoundaryFailure: (SurfaceReadFailure) -> Void) -> String? {
        let (role, evidence) = captureBoundaryDiagnostic { self.role() }
        if let failure = evidence.failureIfRejected(role != nil) { onBoundaryFailure(failure) }
        return role
    }

    func finalSurfaceSecurity(onBoundaryFailure: (SurfaceReadFailure) -> Void) -> SecureStatus {
        let (security, evidence) = captureBoundaryDiagnostic { secureStatus() }
        if security == .sensitive { onBoundaryFailure(.securityExcluded) }
        else if let failure = evidence.failureIfRejected(policy.allows(security)) { onBoundaryFailure(failure) }
        return security
    }

    func secureStatus(of element: AXUIElement) -> SecureStatus {
        secureStatus(securityMetadata(element), on: element)
    }

    func secureStatus() -> SecureStatus {
        guard let field else { return .unknown }
        return secureStatus(of: field)
    }

    func inputEligibility() -> TextSecurityGate.InputEligibility {
        guard let field else { return .unknown }
        let facts = securityMetadata(field)
        return TextSecurityGate.classifyInputMetadata(
            role: facts.role,
            subrole: facts.subroleRead,
            protectedContent: facts.protectedRead,
            policy: policy
        ) {
            let security = self.strictSecurityStatus(on: field, role: facts.role ?? "", subrole: facts.subroleRead)
            guard self.policy.allows(security) else { return security }
            let finalRole = self.role(of: field)
            if finalRole == "AXSecureTextField" { return .sensitive }
            guard finalRole == facts.role else { return .unknown }
            return security
        }
    }

    func secureStatus(_ facts: AXMetadataBatch.Snapshot, on element: AXUIElement) -> SecureStatus {
        if facts.hasSensitiveEvidence {
            if requiredSurfaceBoundary { noteSurfaceFailure(.securityExcluded) }
            return .sensitive
        }
        guard let role = facts.role else { return .unknown }
        let status = TextSecurityGate.classifyMetadata(
            role: role,
            subrole: facts.subroleRead,
            protectedContent: facts.protectedRead,
            policy: policy
        ) {
            self.strictSecurityStatus(on: element, role: role, subrole: facts.subroleRead)
        }
        if status == .sensitive && requiredSurfaceBoundary { noteSurfaceFailure(.securityExcluded) }
        return status
    }

    func fieldMetadataMatches(_ expectedRole: String, on element: AXUIElement) -> Bool {
        let facts = securityMetadata(element)
        return boundaryRole(facts.role, matches: expectedRole) && policy.allows(secureStatus(facts, on: element))
    }

    private func boundaryAXSucceeded(_ status: AXError) -> Bool {
        if status != .success { boundaryDiagnostic?.noteAXStatus(status) }
        return status == .success
    }

    func strictSecurityStatus(on element: AXUIElement, role: String, subrole: TextSecurityGate.SubroleRead) -> SecureStatus {
        if case .value(let subrole) = subrole {
            if !subrole.isEmpty { return TextSecurityGate.classify(role: role, subrole: subrole) }
            guard ["AXTextField", "AXTextArea"].contains(role),
                  let editable = attribute(element, "AXEditable" as CFString) else { return .unknown }
            guard let isEditable = AXValueCodec.bool(editable) else { boundaryDiagnostic?.note(.boundaryAXFailed); return .unknown }
            guard isEditable else { return .unknown }
            var parameters: CFArray?
            guard permitCall(on: element), boundaryAXSucceeded(NativeOperation.parameterizedNames(element, &parameters)) else { return .unknown }
            guard let parameters = parameters as? [String] else { boundaryDiagnostic?.note(.boundaryAXFailed); return .unknown }
            guard parameters.contains(kAXStringForRangeParameterizedAttribute as String), numberOfCharacters(of: element) != nil else { return .unknown }
            return TextSecurityGate.classifyEmptySubrole(role: role, editable: true, boundedRangeAdvertised: true, characterCountKnown: true)
        }
        guard subrole == .attributeUnsupported else { return .unknown }
        var attributes: CFArray?
        var parameterized: CFArray?
        guard permitCall(on: element), boundaryAXSucceeded(NativeOperation.copyNames(element, &attributes)) else { return .unknown }
        guard let names = attributes as? [String] else { boundaryDiagnostic?.note(.boundaryAXFailed); return .unknown }
        guard permitCall(on: element), boundaryAXSucceeded(NativeOperation.parameterizedNames(element, &parameterized)) else { return .unknown }
        guard let ranges = parameterized as? [String] else { boundaryDiagnostic?.note(.boundaryAXFailed); return .unknown }
        return TextSecurityGate.classify(
            role: role,
            subrole: nil,
            subroleUnsupported: true,
            attributeListKnown: true,
            subroleAdvertised: names.contains(kAXSubroleAttribute as String),
            boundedRangeAdvertised: ranges.contains(kAXStringForRangeParameterizedAttribute as String),
            characterCountKnown: numberOfCharacters(of: element) != nil
        )
    }

    func numberOfCharacters(of element: AXUIElement) -> Int? {
        guard let value = attribute(element, kAXNumberOfCharactersAttribute as CFString) else { return nil }
        guard let count = AXValueCodec.safeNonNegativeInt(value) else {
            boundaryDiagnostic?.note(.boundaryAXFailed)
            return nil
        }
        return count
    }

    func numberOfCharacters() -> Int? {
        field.flatMap(numberOfCharacters(of:))
    }

    func stringForRange(start: Int, length: Int) -> String? {
        guard let field else { return nil }
        return stringForRangeWithStatus(on: field, start: start, length: length).value
    }

    func stringForRangeWithStatus(on element: AXUIElement, start: Int, length: Int) -> (value: String?, status: AXError?) {
        var range = CFRange(location: start, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return (nil, nil) }
        var value: CFTypeRef?
        guard permitCall(on: element) else { return (nil, nil) }
        let status = NativeOperation.parameterizedValue(element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value)
        guard status == .success else { return (nil, status) }
        return (accountText(AXValueCodec.string(value), requested: length), status)
    }

    func leafStillOwned() -> Bool {
        guard !ownershipBoundaryFailed, let field, let window, application() != nil else { return false }
        guard let pid = readBoundaryPID(field), boundaryPIDMatches(pid) else { return false }
        return matchesWindow(field, window, allowTopLevel: topLevelOwnership) != nil
    }

    func markerStringForRange(start: Int, length: Int) -> String? {
        markerStringForRange(start: start, length: length, boundaryFailed: { _ in })
    }

    private func markerStringForRange(start: Int, length: Int, boundaryFailed: (SurfaceReadFailure) -> Void) -> String? {
        guard policy.textMarkers == true, let field else { return nil }
        func verifyBoundary() -> Bool {
            let (verified, evidence) = captureBoundaryDiagnostic {
                remainsSameFocusAndWindow() && leafStillOwned() && policy.allows(secureStatus())
            }
            if let failure = evidence.failureIfRejected(verified) { boundaryFailed(failure) }
            return verified
        }
        guard verifyBoundary() else { return nil }
        return TextMarkerBridge.shared.string(
            field: field,
            start: start,
            length: length,
            permit: { self.permitCall(on: field) },
            permitText: {
                guard verifyBoundary() else { return false }
                return self.permitCall(on: field)
            },
            received: { units in
                self.chargeTextUnits(units, requested: length)
            }
        )
    }

    func boundedKnownLengthValue(of element: AXUIElement) -> String? {
        accountText(AXValueCodec.string(attribute(element, kAXValueAttribute as CFString)))
    }

    func boundedKnownLengthValue() -> String? {
        field.flatMap(boundedKnownLengthValue(of:))
    }

    func visibleRange() -> TextSelection? {
        guard let field, let value = attribute(field, kAXVisibleCharacterRangeAttribute as CFString) else { return nil }
        return AXValueCodec.textRange(value)
    }

    func selectedRange() -> TextSelection? {
        guard let field, let value = attribute(field, kAXSelectedTextRangeAttribute as CFString) else { return nil }
        return AXValueCodec.textRange(value)
    }

    func surfaceRect(of element: AXUIElement, deadlineMs: Int64? = nil) -> SurfaceAbsoluteRect? {
        let baseDeadline = deadlineMs ?? currentDeadlineMs
        let rectDeadline = min(baseDeadline, SystemCollectorClock().monotonicMs + 20)
        guard let point = AXValueCodec.cgPoint(attribute(element, kAXPositionAttribute as CFString, deadlineMs: rectDeadline)),
              let extent = AXValueCodec.cgSize(attribute(element, kAXSizeAttribute as CFString, deadlineMs: rectDeadline)) else {
            return nil
        }
        return SurfaceAbsoluteRect(
            x: Double(point.x),
            y: Double(point.y),
            width: Double(extent.width),
            height: Double(extent.height)
        )
    }

    func elementOwnedByWindow(_ element: AXUIElement, isRoot: Bool) -> Bool {
        guard !ownershipBoundaryFailed, let window else { return false }
        if !isRoot {
            // Non-root descendants come from walking kAXChildrenAttribute of an
            // already-verified root window; verify local PID match without
            // redundant per-child window/workspace IPCs.
            guard !secureInputObserved, !privateWindowBlocked, !sensitiveWindowBlocked else { return false }
            guard let pid = readBoundaryPID(element), boundaryPIDMatches(pid) else { return false }
            return true
        }
        guard application() != nil else { return false }
        guard let pid = readBoundaryPID(element), boundaryPIDMatches(pid) else { return false }
        if CFEqual(element, window) {
            return true
        }
        let allowTopLevel = topLevelOwnership || (policy.captureScope == "window" && adapter.spec.windowAnchor.allowsTopLevelFallback)
        return matchesWindow(element, window, allowTopLevel: allowTopLevel, fatalOnTopLevelFailure: true) != nil
    }

    // MARK: - Surface & Selection Entrypoints

    func readSurface(scope: String, maxNodes: Int, maxText: Int) -> AXSurfaceCapture? {
        surfaceReadUnits = 0
        if !ownershipBoundaryFailed { surfaceFailures = SurfaceReadDiagnostics() }
        let targetWindow: AXUIElement
        let focusedAnchor: AXUIElement?
        let rootElement: AXUIElement
        switch anchor {
        case .focused(let focusedElement, let focusedWindow, _):
            targetWindow = focusedWindow
            focusedAnchor = focusedElement
            rootElement = scope == "window" ? focusedWindow : focusedElement
        case .unfocusedWindow(let unfocusedWindow, _) where scope == "window":
            targetWindow = unfocusedWindow
            focusedAnchor = nil
            rootElement = unfocusedWindow
        case .unresolved, .unfocusedWindow:
            noteSurfaceFailure(.anchorUnavailable)
            return nil
        }

        // Reserve calls for Session.readUnfocusedWindow's outer hard-phase
        // `remainsSameFocusAndWindow` check (7-11 calls) so a saturated surface
        // traversal can neither exceed 768 total calls nor starve final validation.
        let outerFinalReserveCalls = isWindowOnly ? 24 : 0
        let preEntryUsedCalls = isWindowOnly ? (activeBudget?.calls ?? 0) : 0
        let preEntryRemaining = 768 - preEntryUsedCalls - outerFinalReserveCalls
        guard preEntryRemaining > ReadBudget.defaultFinalValidationReserveCalls,
              ReadBudget(
                  deadlineMs: deadlineMonotonicMs,
                  finalValidationReserveMs: ReadBudget.defaultFinalValidationReserveMs,
                  maxCalls: preEntryRemaining,
                  validationReserveCalls: ReadBudget.defaultFinalValidationReserveCalls,
                  maxTextUnits: maxText
              ).hasExplorationHeadroom(nowMs: SystemCollectorClock().monotonicMs) else {
            noteSurfaceFailure(.notStartedBudget)
            return nil
        }

        // Scope `requiredSurfaceBoundary` strictly to entry boundary checks so
        // pruning non-root sensitive descendants during traversal never poisons
        // `surfaceFailures` with `.securityExcluded`.
        requiredSurfaceBoundary = true
        defer {
            requiredSurfaceBoundary = false
            activeSurfaceSession = nil
        }

        guard checkRequiredBoundary({ remainsSameFocusAndWindow() }) else { return nil }
        if shouldBlockPrivateWindows {
            let windowFacts = metadata(targetWindow)
            if windowFacts.hasSensitiveEvidence {
                markSensitiveWindowBlocked()
                return nil
            }
            if rejectIfPrivateWindow(targetWindow, facts: windowFacts) { return nil }
        }
        let beforeSurfaceSampleUnits = sampleTextBudget.textUnits
        let (focusedRole, initialRoleEvidence) = captureBoundaryDiagnostic { focusedAnchor.flatMap(role(of:)) }
        let focusedIsText = ["AXTextField", "AXTextArea", "AXStaticText"].contains(focusedRole)
        if let focusedAnchor {
            let (security, initialSecurityEvidence) = captureBoundaryDiagnostic { secureStatus(of: focusedAnchor) }
            guard security != .sensitive, !focusedIsText || policy.allows(security),
                  scope == "window" || focusedIsText else {
                if security == .sensitive { noteSurfaceFailure(.securityExcluded) }
                else if focusedRole == nil { surfaceFailures.noteRequiredBoundaryFailure(evidence: initialRoleEvidence.failure) }
                else if focusedIsText { surfaceFailures.noteRequiredBoundaryFailure(evidence: initialSecurityEvidence.failure) }
                else { noteSurfaceFailure(.boundaryUnverified) }
                return nil
            }
        }
        requiredSurfaceBoundary = false

        // Re-snapshot `activeBudget.calls` AFTER entry checks so pre-traversal
        // calls are deducted accurately and total window-sampling calls stay <= 768.
        let usedCallsAfterEntry = isWindowOnly ? (activeBudget?.calls ?? 0) : 0
        let availableSurfaceCalls = 768 - usedCallsAfterEntry - outerFinalReserveCalls
        guard availableSurfaceCalls > ReadBudget.defaultFinalValidationReserveCalls else {
            noteSurfaceFailure(.notStartedBudget)
            return nil
        }
        let surfaceBudget = ReadBudget(
            deadlineMs: deadlineMonotonicMs,
            finalValidationReserveMs: ReadBudget.defaultFinalValidationReserveMs,
            maxCalls: availableSurfaceCalls,
            validationReserveCalls: ReadBudget.defaultFinalValidationReserveCalls,
            maxTextUnits: maxText
        )
        guard surfaceBudget.hasExplorationHeadroom(nowMs: SystemCollectorClock().monotonicMs) else {
            noteSurfaceFailure(.notStartedBudget)
            return nil
        }

        let session = AXSurfaceBackendSession(
            provider: self,
            window: targetWindow,
            rootElement: rootElement,
            focusedAnchor: focusedAnchor,
            focusRole: focusedRole,
            focusIsText: focusedIsText,
            initialRoleFailure: initialRoleEvidence.failure
        )
        activeSurfaceSession = session
        var reconciledSampleText = false
        defer {
            let spent = max(session.totalUsedCalls, session.activeSurfaceContext?.budget.calls ?? 0)
            activeBudget?.recordExternalCalls(spent)
            if !reconciledSampleText {
                let spentText = max(session.totalUsedTextUnits, session.activeSurfaceContext?.budget.textUnits ?? 0)
                let alreadyAccounted = max(0, sampleTextBudget.textUnits - beforeSurfaceSampleUnits)
                let unaccounted = max(0, spentText - alreadyAccounted)
                if unaccounted > 0 {
                    _ = sampleTextBudget.consumeText(unaccounted)
                }
            }
        }
        let focusIndex = (scope == "window" ? focusedAnchor : nil).flatMap { session.internHandle($0) }

        let outcome = SurfaceCaptureRunner.run(
            adapter: adapter,
            application: expected,
            policy: policy,
            scope: scope,
            maxOutputNodes: maxNodes,
            focus: focusIndex.map(AXNodeHandle.init(index:)),
            budget: surfaceBudget,
            clock: SystemCollectorClock(),
            backend: session,
            isBrowserCandidate: privateState == "user-authorized"
        )

        switch outcome {
        case .failure(let failure):
            noteSurfaceFailure(failure)
            return nil
        case .success(let captured):
            guard !privateWindowBlocked, !sensitiveWindowBlocked else {
                noteSurfaceFailure(.securityExcluded)
                return nil
            }
            surfaceReadUnits = captured.nodes.reduce(0) { $0 + ($1.text?.utf16.count ?? 0) }
            let totalSurfaceTextUnits = max(surfaceReadUnits, session.totalUsedTextUnits)
            let alreadyAccounted = max(0, sampleTextBudget.textUnits - beforeSurfaceSampleUnits)
            let unaccountedUnits = max(0, totalSurfaceTextUnits - alreadyAccounted)
            reconciledSampleText = true
            if unaccountedUnits > 0 {
                guard sampleTextBudget.consumeText(unaccountedUnits) else {
                    noteSurfaceFailure(.boundaryUnverified)
                    return nil
                }
            }
            surfaceFailures = SurfaceReadDiagnostics()
            guard let references = session.resolveReferences(captured.handles, expectedCount: captured.nodes.count) else {
                noteSurfaceFailure(.providerUnavailable)
                return nil
            }
            return AXSurfaceCapture(
                nodes: captured.nodes,
                truncated: captured.truncated,
                reasons: captured.reasons,
                complete: captured.complete,
                geometry: captured.geometry,
                adapterId: captured.adapterId,
                references: references
            )
        }
    }

    func readSelection(maxUnits: Int) -> SelectionReadResult? {
        guard maxUnits > 0, policy.allows(secureStatus()), let range = selectedRange(),
              let total = numberOfCharacters(), range.start >= 0, range.length >= 0,
              range.start <= total, range.length <= total - range.start, remainsSameFocusAndWindow() else { return nil }
        let requested = min(range.length, maxUnits)
        var source = "ax.range"
        guard remainsSameFocusAndWindow(), leafStillOwned(), policy.allows(secureStatus()) else { return nil }
        var text = requested == 0 ? "" : stringForRange(start: range.start, length: requested)
        if text == nil, policy.textMarkers == true {
            source = "ax.marker"
            text = markerStringForRange(start: range.start, length: requested)
        }
        guard let text, text.utf16.count <= requested, selectedRange() == range,
              numberOfCharacters() == total, remainsSameFocusAndWindow(), leafStillOwned(), policy.allows(secureStatus()) else { return nil }
        var reasons = ["selection-only", "non-atomic"]
        if range.length > requested { reasons.append("text-budget") }
        if text.utf16.count < requested { reasons.append("range-short-read") }
        return .init(
            text: text,
            source: source,
            rangeStart: range.start,
            truncated: range.length > requested || text.utf16.count < requested,
            missingReasons: reasons
        )
    }

    func remainsSameFocusAndWindow(onBoundaryFailure: (SurfaceReadFailure) -> Void) -> Bool {
        let (accepted, evidence) = captureBoundaryDiagnostic { remainsSameFocusAndWindow() }
        if let failure = evidence.failureIfRejected(accepted) { onBoundaryFailure(failure) }
        return accepted
    }

    func remainsSameFocusAndWindow() -> Bool {
        let allowMainFallback = policy.captureScope == "window" && adapter.spec.windowAnchor.allowsTopLevelFallback
        switch anchor {
        case .unresolved:
            if privateWindowBlocked || sensitiveWindowBlocked { boundaryDiagnostic?.note(.securityExcluded) }
            return false
        case .unfocusedWindow(let window, let requiresAbsentFocusAnchor):
            guard !windowBoundaryFailed, !privateWindowBlocked, !sensitiveWindowBlocked, let app else {
                if privateWindowBlocked || sensitiveWindowBlocked { boundaryDiagnostic?.note(.securityExcluded) }
                windowBoundaryFailed = true
                return false
            }
            let valid: Bool
            if requiresAbsentFocusAnchor {
                valid = WindowFocusAnchor.validate(
                    window: window,
                    policy: policy,
                    expectedApplication: expected,
                    application: { self.application() },
                    focus: { self.readAbsentBoundaryFocus(app) },
                    window: { self.activeWindowAttribute(app, allowMainFallback: allowMainFallback) },
                    inspectWindow: { self.validUnfocusedWindow($0) },
                    sameWindow: { self.sameBoundaryHandle($0, $1) },
                    shouldContinue: { !self.windowBoundaryFailed && !self.privateWindowBlocked && !self.sensitiveWindowBlocked && self.boundaryBeforeDeadline() }
                )
            } else {
                // Revalidate unfocused fallback window and fail closed if focus read fails
                // or focused element cannot be proven non-sensitive and traversable.
                valid = {
                    guard self.boundaryBeforeDeadline(), self.application() == self.expected else { return false }
                    switch self.focusedElementRead(app) {
                    case .noValue, .attributeUnsupported:
                        break
                    case .element(let currentFocus):
                        let facts = self.securityMetadata(currentFocus)
                        if facts.hasSensitiveEvidence {
                            self.noteSurfaceFailure(.securityExcluded)
                            return false
                        }
                        guard facts.status == .success,
                              let role = facts.role, !role.isEmpty,
                              TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
                            return false
                        }
                    case .failure, .malformed:
                        return false
                    }
                    guard self.boundaryBeforeDeadline(),
                          let freshWindow = self.activeWindowAttribute(app, allowMainFallback: allowMainFallback),
                          self.sameBoundaryHandle(window, freshWindow),
                          self.validUnfocusedWindow(freshWindow),
                          self.boundaryBeforeDeadline(),
                          self.application() == self.expected else { return false }
                    return true
                }()
            }
            if !valid {
                windowBoundaryFailed = true
                noteSurfaceFailure(.boundaryUnverified)
            }
            return valid
        case .focused(let field, let window, let topLevel):
            if privateWindowBlocked || sensitiveWindowBlocked {
                boundaryDiagnostic?.note(.securityExcluded)
                return false
            }
            guard !ownershipBoundaryFailed, application() != nil, let app,
                  let freshField = elementAttribute(app, kAXFocusedUIElementAttribute as CFString),
                  let freshWindow = activeWindowAttribute(app, allowMainFallback: allowMainFallback),
                  sameBoundaryHandle(field, freshField), sameBoundaryHandle(window, freshWindow) else { return false }
            return matchesWindow(freshField, window, allowTopLevel: topLevel) != nil
        }
    }
}
