import Foundation

public enum AXBackendInspection {
    case allowed(
        role: String,
        subrole: TextSecurityGate.SubroleRead,
        protectedContent: TextSecurityGate.ProtectedContentRead,
        childCount: Int,
        isFocused: Bool,
        observedAtMs: Int64,
        isEnabled: Bool? = nil,
        displayText: String? = nil,
        windowTitle: String? = nil,
        absoluteRect: SurfaceAbsoluteRect? = nil,
        identifier: String? = nil,
        label: String? = nil,
        title: String? = nil,
        description: String? = nil
    )
    case pruned(WeightedSurfaceTraversalReason)
    case fatal(SurfaceReadFailure)
}

public enum AXBackendControlValueRead: Equatable {
    case value(rawValue: AXControlRawValue?, valueDescription: String?)
    case unavailable
    case pruned(WeightedSurfaceTraversalReason)
    case fatal(SurfaceReadFailure)
}

public enum AXBackendSecurityInspection {
    case allowed(
        role: String,
        subrole: TextSecurityGate.SubroleRead,
        protectedContent: TextSecurityGate.ProtectedContentRead,
        isFocused: Bool
    )
    case pruned(WeightedSurfaceTraversalReason)
    case fatal(SurfaceReadFailure)
}

public enum AXBackendTextRead {
    case text(value: String, complete: Bool, reasons: [String])
    case unavailable(reasons: [String])
    case fatal(SurfaceReadFailure)
}

/// Platform backend supplying raw element observations behind `SafeAXContext` invariants.
public protocol AXSurfaceBackend: AnyObject {
    func bindSurfaceContext(_ context: SafeAXContext?)
    func verifyDesktopAndApplication() -> SurfaceReadFailure?
    func inspectBackendNode(_ index: Int, isRoot: Bool) -> AXBackendInspection
    func inspectBackendNodeSecurity(_ index: Int, isRoot: Bool) -> AXBackendSecurityInspection
    func parentBackendNode(of index: Int) -> Int?
    func childrenBackendPage(of index: Int, expectedRole: String, offset: Int, limit: Int) -> WeightedSurfaceChildrenRead<Int>
    func readBackendNodeText(_ index: Int, expectedRole: String, maxUnits: Int, staticTextProbe: StaticTextPolicy) -> AXBackendTextRead
    func readBackendControlValue(_ index: Int, expectedRole: String, maxUnits: Int) -> AXBackendControlValueRead
    func readBackendNodeBounds(_ index: Int, windowRect: SurfaceAbsoluteRect) -> (SurfaceBounds, Int64)?
    func readBackendWindowRect() -> SurfaceAbsoluteRect?
    func verifyFinalSurfaceBoundary() -> SurfaceReadFailure?
    func resolveRegionParentRoot() -> Int?
    func classifyStrictNodeSecurity(
        _ index: Int,
        role: String,
        subrole: TextSecurityGate.SubroleRead
    ) -> SecureStatus?
}

public extension AXSurfaceBackend {
    func bindSurfaceContext(_ context: SafeAXContext?) {}
    func inspectBackendNodeSecurity(_ index: Int, isRoot: Bool) -> AXBackendSecurityInspection {
        switch inspectBackendNode(index, isRoot: isRoot) {
        case let .allowed(role, subrole, protectedContent, _, isFocused, _, _, _, _, _, _, _, _, _):
            return .allowed(
                role: role,
                subrole: subrole,
                protectedContent: protectedContent,
                isFocused: isFocused
            )
        case .pruned(let reason):
            return .pruned(reason)
        case .fatal(let failure):
            return .fatal(failure)
        }
    }
    func readBackendControlValue(_ index: Int, expectedRole: String, maxUnits: Int) -> AXBackendControlValueRead {
        .unavailable
    }
    func resolveRegionParentRoot() -> Int? { nil }
    func classifyStrictNodeSecurity(
        _ index: Int,
        role: String,
        subrole: TextSecurityGate.SubroleRead
    ) -> SecureStatus? { nil }
}

/// Kernel-enforced AX execution context. No adapter can bypass app denylist, desktop/Secure Input,
/// password/protected field blocking, or `ReadBudget` limits.
public final class SafeAXContext {
    private struct VerifiedNode {
        let role: String
        let subrole: TextSecurityGate.SubroleRead
        let safeSubrole: String?
        let protectedContent: TextSecurityGate.ProtectedContentRead
        let childCount: Int
        let isFocused: Bool
        let observedAtMs: Int64
        let isEnabled: Bool?
        let displayText: String?
        let absoluteRect: SurfaceAbsoluteRect?
        let identifier: String?
        let label: String?
        let title: String?
        let description: String?
    }

    private enum NodeGateOutcome {
        case allowed(VerifiedNode)
        case pruned(WeightedSurfaceTraversalReason)
        case aborted
    }

    private struct VerifiedNodeSecurity {
        let role: String
        let subrole: TextSecurityGate.SubroleRead
        let protectedContent: TextSecurityGate.ProtectedContentRead
        let isFocused: Bool
    }

    private enum SecurityGateOutcome {
        case allowed(VerifiedNodeSecurity)
        case pruned(WeightedSurfaceTraversalReason)
        case aborted
    }

    private enum GateCheckResult {
        case pass
        case pruned(WeightedSurfaceTraversalReason)
        case aborted
    }

    public let application: ApplicationIdentity
    public let policy: CapturePolicy
    public let spec: AppAdapterSpec
    public let scope: String
    public let maxOutputNodes: Int
    public private(set) var root: AXNodeHandle
    public let focus: AXNodeHandle?
    public private(set) var budget: ReadBudget
    public let clock: CollectorClock
    public let isBrowserCandidate: Bool

    /// Strongly held only for the active capture scope and cleared via `detachBackend()`
    /// on runner exit. `AXSurfaceBackendSession` holds `SafeAXContext` weakly, preventing cycles.
    private var backend: (any AXSurfaceBackend)?
    private var callCeilingOverride: Int?
    private var deadlineOverrideMs: Int64?
    internal private(set) var abortFailure: SurfaceReadFailure?
    internal private(set) var extraReasons = Set<String>()
    internal private(set) var inspectedNodes: [AXNodeHandle: AXNodeInfo] = [:]
    internal private(set) var sampledBounds: [AXNodeHandle: (SurfaceBounds, Int64)] = [:]
    internal private(set) var chargedDisplayText: [AXNodeHandle: String] = [:]
    private var deferredWindowDisplayText: [AXNodeHandle: String] = [:]
    private var maxChargedTextUnits: [AXNodeHandle: Int] = [:]
    private var controlLabels: [AXNodeHandle: (title: String?, description: String?)] = [:]
    internal var initialWindowRect: SurfaceAbsoluteRect?

    public init(
        application: ApplicationIdentity,
        policy: CapturePolicy,
        spec: AppAdapterSpec,
        scope: String,
        maxOutputNodes: Int = 96,
        root: AXNodeHandle = AXNodeHandle(index: 0),
        focus: AXNodeHandle? = nil,
        budget: ReadBudget,
        clock: CollectorClock,
        backend: AXSurfaceBackend,
        isBrowserCandidate: Bool = false
    ) {
        self.application = application
        self.policy = policy
        self.spec = spec
        self.scope = scope
        self.maxOutputNodes = min(96, max(1, maxOutputNodes))
        self.root = root
        self.focus = focus
        self.budget = budget
        self.clock = clock
        self.backend = backend
        self.isBrowserCandidate = isBrowserCandidate
    }

    public var isAborted: Bool { abortFailure != nil }

    public var effectiveDeadlineMs: Int64 {
        min(budget.activeDeadlineMs, deadlineOverrideMs ?? Int64.max)
    }

    public var canContinue: Bool {
        guard abortFailure == nil, !budget.textViolated, backend != nil else { return false }
        let now = clock.monotonicMs
        let limit = min(budget.activeCallLimit, callCeilingOverride ?? Int.max)
        return now < effectiveDeadlineMs && budget.calls < limit
    }

    @discardableResult
    public func recordBackendCalls(_ count: Int = 1) -> Bool {
        guard abortFailure == nil, !budget.textViolated, backend != nil else { return false }
        let now = clock.monotonicMs
        guard now < effectiveDeadlineMs else {
            if !budget.isFinalValidation { extraReasons.insert("tree-time-budget") }
            return false
        }
        if let ceiling = callCeilingOverride, budget.calls + count > ceiling {
            return false
        }
        let ok = budget.consumeCalls(count, nowMs: now)
        if !ok && !budget.isFinalValidation {
            extraReasons.insert("tree-call-budget")
        }
        return ok
    }

    @discardableResult
    public func recordBackendText(_ units: Int, requested: Int? = nil) -> Bool {
        let ok = budget.consumeText(units, requested: requested)
        if !ok { abort(.boundaryUnverified) }
        return ok
    }

    internal func detachBackend() {
        backend = nil
        inspectedNodes.removeAll()
        sampledBounds.removeAll()
        chargedDisplayText.removeAll()
        deferredWindowDisplayText.removeAll()
        maxChargedTextUnits.removeAll()
        controlLabels.removeAll()
    }

    private func verifyKernelGates() -> Bool {
        guard abortFailure == nil, !budget.textViolated, let backend else { return false }
        guard policy.enabled,
              ApplicationPolicy.allows(application.applicationId, policy: policy),
              BrowserGate.allows(application.applicationId, policy: policy, isBrowserCandidate: isBrowserCandidate) else {
            abort(.securityExcluded)
            return false
        }
        if let failure = backend.verifyDesktopAndApplication() {
            abort(failure)
            return false
        }
        return true
    }

    internal func abort(_ failure: SurfaceReadFailure) {
        var diagnostics = SurfaceReadDiagnostics()
        if let existing = abortFailure { diagnostics.note(existing) }
        diagnostics.note(failure)
        abortFailure = diagnostics.failure ?? failure
        inspectedNodes.removeAll()
        sampledBounds.removeAll()
        chargedDisplayText.removeAll()
        deferredWindowDisplayText.removeAll()
        maxChargedTextUnits.removeAll()
        controlLabels.removeAll()
    }

    internal func withPreparationWindow<T>(maxCalls: Int, maxDurationMs: Int64, _ body: () -> T) -> T {
        let savedCeiling = callCeilingOverride
        let savedDeadline = deadlineOverrideMs
        let now = clock.monotonicMs
        callCeilingOverride = min(budget.activeCallLimit, budget.calls + max(0, maxCalls))
        deadlineOverrideMs = min(budget.activeDeadlineMs, now + max(0, maxDurationMs))
        defer {
            callCeilingOverride = savedCeiling
            deadlineOverrideMs = savedDeadline
        }
        return body()
    }

    internal func promoteRegionRootIfApplicable() {
        guard scope == "region", inspectedNodes.isEmpty, verifyKernelGates(), canContinue, let backend else { return }
        let before = budget.calls
        if let parentIndex = backend.resolveRegionParentRoot() {
            if budget.calls == before { _ = recordBackendCalls(1) }
            root = AXNodeHandle(index: parentIndex)
        }
    }

    internal func sampleWindowRect() -> SurfaceAbsoluteRect? {
        guard verifyKernelGates(), canContinue, let backend else { return nil }
        let before = budget.calls
        let rect = backend.readBackendWindowRect()
        if budget.calls == before { _ = recordBackendCalls(1) }
        return abortFailure == nil ? rect : nil
    }

    internal func beginFinalValidation() {
        callCeilingOverride = nil
        deadlineOverrideMs = nil
        budget.beginFinalValidation()
    }

    /// Shared pre-read privacy and budget gate for both full node inspection
    /// and 3-attribute security re-verification.
    private func checkNodeSecurityGate(
        node: AXNodeHandle,
        isRoot: Bool,
        role: String,
        subrole: TextSecurityGate.SubroleRead,
        protectedContent: TextSecurityGate.ProtectedContentRead,
        isFocused: Bool,
        callsBefore: Int
    ) -> GateCheckResult {
        if role == "AXSecureTextField" || protectedContent == .value(true) {
            if isRoot || isFocused || node == focus {
                abort(.securityExcluded)
                return .aborted
            }
            if budget.calls == callsBefore { _ = recordBackendCalls(1) }
            return .pruned(.securityPruned)
        }
        if case .value(let sub) = subrole, TextSecurityGate.isSensitiveSubrole(sub) {
            if isRoot || isFocused || node == focus {
                abort(.securityExcluded)
                return .aborted
            }
            if budget.calls == callsBefore { _ = recordBackendCalls(1) }
            return .pruned(.securityPruned)
        }
        guard TextSecurityGate.mayTraverse(subrole: subrole, protectedContent: protectedContent) else {
            if isRoot {
                abort(.boundaryUnverified)
                return .aborted
            }
            if budget.calls == callsBefore { _ = recordBackendCalls(1) }
            return .pruned(.securityPruned)
        }
        if budget.calls == callsBefore, !recordBackendCalls(1) {
            return .pruned(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
        }
        return .pass
    }

    /// Unified kernel inspection and pre-read privacy gate shared by traversal,
    /// text reads, and future non-text control-state read primitives.
    private func fetchAndGateNode(_ node: AXNodeHandle, enforceIgnoredFilter: Bool) -> NodeGateOutcome {
        guard verifyKernelGates() else { return .aborted }
        guard canContinue else {
            return .pruned(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
        }
        guard let backend else { return .pruned(.providerRefused) }
        let isRoot = node == root
        let before = budget.calls
        let outcome = backend.inspectBackendNode(node.index, isRoot: isRoot)
        switch outcome {
        case .fatal(let failure):
            abort(failure)
            return .aborted
        case .pruned(let reason):
            if reason == .securityPruned {
                if budget.calls == before { _ = recordBackendCalls(1) }
                return .pruned(.securityPruned)
            }
            if budget.calls == before, !recordBackendCalls(1) {
                return .pruned(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
            }
            return .pruned(reason)
        case let .allowed(role, subrole, protectedContent, childCount, isFocused, observedAtMs, isEnabled, displayText, windowTitle, absoluteRect, identifier, label, title, description):
            if isRoot,
               BrowserGate.shouldBlockPrivateWindows(applicationId: application.applicationId, spec: spec, isBrowserCandidate: isBrowserCandidate),
               let title = windowTitle,
               BrowserGate.isPrivateWindowTitle(title) {
                abort(.securityExcluded)
                return .aborted
            }
            switch checkNodeSecurityGate(
                node: node,
                isRoot: isRoot,
                role: role,
                subrole: subrole,
                protectedContent: protectedContent,
                isFocused: isFocused,
                callsBefore: before
            ) {
            case .aborted: return .aborted
            case .pruned(let reason): return .pruned(reason)
            case .pass: break
            }
            let safeSubrole: String?
            if case .value(let sub) = subrole, !sub.isEmpty {
                safeSubrole = sub
            } else {
                safeSubrole = nil
            }
            if enforceIgnoredFilter, !isRoot, !isFocused,
               spec.ignoredRoles.contains(role)
                || (safeSubrole.map { spec.ignoredSubroles.contains($0) } ?? false) {
                return .pruned(.unsupportedRole)
            }
            return .allowed(VerifiedNode(
                role: role,
                subrole: subrole,
                safeSubrole: safeSubrole,
                protectedContent: protectedContent,
                childCount: childCount,
                isFocused: isFocused,
                observedAtMs: observedAtMs,
                isEnabled: isEnabled,
                displayText: displayText,
                absoluteRect: absoluteRect,
                identifier: identifier,
                label: label,
                title: title,
                description: description
            ))
        }
    }

    /// Lightweight 3-attribute security re-verification for nodes whose display
    /// metadata and bounds were already captured during traversal.
    private func fetchAndGateNodeSecurity(_ node: AXNodeHandle) -> SecurityGateOutcome {
        guard verifyKernelGates() else { return .aborted }
        guard canContinue else {
            return .pruned(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
        }
        guard let backend else { return .pruned(.providerRefused) }
        let isRoot = node == root
        let before = budget.calls
        let outcome = backend.inspectBackendNodeSecurity(node.index, isRoot: isRoot)
        switch outcome {
        case .fatal(let failure):
            abort(failure)
            return .aborted
        case .pruned(let reason):
            if reason == .securityPruned {
                if budget.calls == before { _ = recordBackendCalls(1) }
                return .pruned(.securityPruned)
            }
            if budget.calls == before, !recordBackendCalls(1) {
                return .pruned(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
            }
            return .pruned(reason)
        case let .allowed(role, subrole, protectedContent, isFocused):
            switch checkNodeSecurityGate(
                node: node,
                isRoot: isRoot,
                role: role,
                subrole: subrole,
                protectedContent: protectedContent,
                isFocused: isFocused,
                callsBefore: before
            ) {
            case .aborted: return .aborted
            case .pruned(let reason): return .pruned(reason)
            case .pass:
                return .allowed(VerifiedNodeSecurity(
                    role: role,
                    subrole: subrole,
                    protectedContent: protectedContent,
                    isFocused: isFocused
                ))
            }
        }
    }

    public func inspect(_ node: AXNodeHandle) -> AXNodeInfo? {
        switch inspectForTraversal(node) {
        case .allowed:
            return inspectedNodes[node]
        case .pruned:
            return nil
        }
    }

    internal func inspectForTraversal(_ node: AXNodeHandle) -> WeightedSurfaceInspection {
        let verified: VerifiedNode
        switch fetchAndGateNode(node, enforceIgnoredFilter: true) {
        case .aborted:
            return .pruned(.securityPruned)
        case .pruned(let reason):
            return .pruned(reason)
        case .allowed(let value):
            verified = value
        }

        var boundedDisplayText: String? = chargedDisplayText[node]
        if boundedDisplayText == nil,
           let raw = verified.displayText,
           !raw.isEmpty,
           !isPrivateUseOnlyText(raw),
           SafeAXDisplayText.allowedRoles.contains(verified.role) {
            if verified.role == "AXWindow" {
                // Defer AXWindow display-text budget charging until output retention so
                // depth-0 window metadata never starves higher-priority content leaves
                // under tight text budgets or wastes budget in custom adapters that emit
                // nil root text (e.g. WeChatAdapter / FigmaAdapter).
                let windowCap = min(spec.maxNodeTextUnits, SafeAXDisplayText.maxWindowDisplayUnits)
                if windowCap > 0,
                   let sliced = boundedUTF16Slice(raw, start: 0, length: min(raw.utf16.count, windowCap)),
                   !sliced.isEmpty {
                    deferredWindowDisplayText[node] = sliced
                    boundedDisplayText = sliced
                }
            } else {
                let cap = min(spec.maxNodeTextUnits, budget.remainingTextUnits)
                if cap > 0,
                   let sliced = boundedUTF16Slice(raw, start: 0, length: min(raw.utf16.count, cap)),
                   !sliced.isEmpty {
                    if budget.consumeText(sliced.utf16.count, requested: cap) {
                        boundedDisplayText = sliced
                        chargedDisplayText[node] = sliced
                        maxChargedTextUnits[node] = max(maxChargedTextUnits[node] ?? 0, sliced.utf16.count)
                    }
                } else if cap == 0 {
                    extraReasons.insert("text-budget")
                }
            }
        }
        let safeLabel = SafeAXDisplayText.label(
            title: verified.label,
            description: boundedDisplayText,
            maxUnits: spec.maxNodeTextUnits
        )
        if SafeAXControlValue.allowedRoles.contains(verified.role),
           verified.title != nil || verified.description != nil || verified.label != nil {
            controlLabels[node] = (title: verified.title ?? verified.label, description: verified.description)
        }
        var relativeBounds: SurfaceBounds?
        if let rect = verified.absoluteRect,
           let windowRect = initialWindowRect,
           let relative = rect.relative(to: windowRect) {
            sampledBounds[node] = (relative, verified.observedAtMs)
            relativeBounds = relative
        }
        inspectedNodes[node] = AXNodeInfo(
            handle: node,
            role: verified.role,
            childCount: verified.childCount,
            isFocused: verified.isFocused,
            observedAtMs: verified.observedAtMs,
            identifier: verified.identifier,
            subrole: verified.safeSubrole,
            label: safeLabel
        )
        return .allowed(WeightedSurfaceMetadata(
            role: verified.role,
            childCount: verified.childCount,
            isFocused: verified.isFocused,
            observedAtMs: verified.observedAtMs,
            isEnabled: verified.isEnabled,
            displayText: boundedDisplayText,
            bounds: relativeBounds,
            subrole: verified.safeSubrole
        ))
    }

    public func parent(of node: AXNodeHandle) -> AXNodeHandle? {
        guard verifyKernelGates(), canContinue, let backend else { return nil }
        let before = budget.calls
        guard let parentIndex = backend.parentBackendNode(of: node.index) else {
            if budget.calls == before { _ = recordBackendCalls(1) }
            return nil
        }
        if budget.calls == before, !recordBackendCalls(1) { return nil }
        return abortFailure == nil ? AXNodeHandle(index: parentIndex) : nil
    }

    public func children(of node: AXNodeHandle, offset: Int = 0, limit: Int? = nil) -> [AXNodeHandle]? {
        switch childrenForTraversal(of: node, offset: offset, limit: limit ?? spec.pageSize) {
        case .values(let handles): return handles
        case .unavailable: return nil
        }
    }

    internal func childrenForTraversal(of node: AXNodeHandle, offset: Int, limit: Int) -> WeightedSurfaceChildrenRead<AXNodeHandle> {
        guard verifyKernelGates() else { return .unavailable(.securityPruned) }
        guard offset >= 0, limit > 0 else { return .unavailable(.inconsistentChildren) }
        guard canContinue else {
            return .unavailable(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
        }
        guard let backend else { return .unavailable(.providerRefused) }
        let expectedInfo: AXNodeInfo
        if let cached = inspectedNodes[node] {
            expectedInfo = cached
        } else if let fresh = inspect(node) {
            expectedInfo = fresh
        } else {
            return .unavailable(.securityPruned)
        }
        let clampedLimit = min(64, limit)
        let before = budget.calls
        let page = backend.childrenBackendPage(of: node.index, expectedRole: expectedInfo.role, offset: offset, limit: clampedLimit)
        if abortFailure != nil { return .unavailable(.securityPruned) }
        if budget.calls == before, !recordBackendCalls(1) {
            return .unavailable(clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget)
        }
        switch page {
        case .unavailable(let reason):
            return .unavailable(reason)
        case .values(let rawHandles):
            guard rawHandles.count <= clampedLimit else { return .unavailable(.inconsistentChildren) }
            return .values(rawHandles.map(AXNodeHandle.init(index:)))
        }
    }

    public func text(of node: AXNodeHandle, maxUnits: Int? = nil) -> String? {
        readText(of: node, maxUnits: maxUnits)?.text
    }

    public func readText(of node: AXNodeHandle, maxUnits: Int? = nil) -> (text: String, complete: Bool, reasons: [String])? {
        func recordPrunedReason(_ reason: WeightedSurfaceTraversalReason) {
            switch reason {
            case .workBudget: extraReasons.insert("tree-call-budget")
            case .timeBudget: extraReasons.insert("tree-time-budget")
            case .securityPruned: extraReasons.insert("node-security-excluded")
            default: extraReasons.insert("node-text-unavailable")
            }
        }

        let prior = inspectedNodes[node]
        let requiresFullInspect = prior == nil || (
            node == root && BrowserGate.shouldBlockPrivateWindows(
                applicationId: application.applicationId,
                spec: spec,
                isBrowserCandidate: isBrowserCandidate
            )
        )

        let verifiedRole: String
        let verifiedSubrole: TextSecurityGate.SubroleRead
        let verifiedProtectedContent: TextSecurityGate.ProtectedContentRead
        let verifiedIsFocused: Bool
        var fullVerified: VerifiedNode?

        if requiresFullInspect {
            switch fetchAndGateNode(node, enforceIgnoredFilter: false) {
            case .aborted:
                return nil
            case .pruned(let reason):
                recordPrunedReason(reason)
                return nil
            case .allowed(let value):
                fullVerified = value
                verifiedRole = value.role
                verifiedSubrole = value.subrole
                verifiedProtectedContent = value.protectedContent
                verifiedIsFocused = value.isFocused
            }
        } else {
            switch fetchAndGateNodeSecurity(node) {
            case .aborted:
                return nil
            case .pruned(let reason):
                recordPrunedReason(reason)
                return nil
            case .allowed(let value):
                verifiedRole = value.role
                verifiedSubrole = value.subrole
                verifiedProtectedContent = value.protectedContent
                verifiedIsFocused = value.isFocused
            }
        }

        if let prior, prior.role != verifiedRole {
            if node == root { abort(.boundaryMismatch) }
            else { extraReasons.insert("node-role-changed") }
            return nil
        }
        let security = TextSecurityGate.classifyMetadata(
            role: verifiedRole,
            subrole: verifiedSubrole,
            protectedContent: verifiedProtectedContent,
            policy: policy,
            strictFallback: {
                if let resolved = self.backend?.classifyStrictNodeSecurity(
                    node.index,
                    role: verifiedRole,
                    subrole: verifiedSubrole
                ) {
                    return resolved
                }
                if case .value(let value) = verifiedSubrole {
                    return TextSecurityGate.classify(role: verifiedRole, subrole: value)
                }
                return .unknown
            }
        )
        if abortFailure != nil { return nil }
        if security == .sensitive {
            if node == root || verifiedIsFocused || node == focus { abort(.securityExcluded) }
            extraReasons.insert("node-security-excluded")
            return nil
        }
        guard ["AXTextField", "AXTextArea", "AXStaticText"].contains(verifiedRole),
              policy.allows(security) else {
            extraReasons.insert("node-security-excluded")
            return nil
        }

        if let verified = fullVerified {
            let safeLabel = SafeAXDisplayText.label(
                title: verified.label,
                description: chargedDisplayText[node],
                maxUnits: spec.maxNodeTextUnits
            )
            inspectedNodes[node] = AXNodeInfo(
                handle: node,
                role: verified.role,
                childCount: verified.childCount,
                isFocused: verified.isFocused,
                observedAtMs: verified.observedAtMs,
                identifier: verified.identifier,
                subrole: verified.safeSubrole,
                label: safeLabel
            )
        }

        let nodeLimit = min(maxUnits ?? (scope == "window" ? spec.maxNodeTextUnits : budget.maxTextUnits), budget.remainingTextUnits)
        guard nodeLimit > 0 else {
            extraReasons.insert("text-budget")
            return nil
        }
        guard canContinue, let backend else { return nil }

        let beforeCalls = budget.calls
        let beforeText = budget.textUnits
        let result = backend.readBackendNodeText(
            node.index,
            expectedRole: verifiedRole,
            maxUnits: nodeLimit,
            staticTextProbe: spec.staticTextProbe
        )
        if case .fatal(let failure) = result {
            abort(failure)
            return nil
        }
        if budget.calls == beforeCalls, !recordBackendCalls(1) { return nil }

        switch result {
        case .fatal:
            return nil
        case .unavailable(let reasons):
            extraReasons.formUnion(reasons)
            return nil
        case let .text(value, complete, reasons):
            if budget.textUnits == beforeText {
                guard recordBackendText(value.utf16.count, requested: nodeLimit) else { return nil }
            } else if value.utf16.count > nodeLimit || budget.textViolated {
                abort(.boundaryUnverified)
                return nil
            }
            guard verifyKernelGates() else { return nil }
            extraReasons.formUnion(reasons)
            if let windowRect = initialWindowRect, canContinue {
                if let verified = fullVerified,
                   let rect = verified.absoluteRect,
                   let relative = rect.relative(to: windowRect) {
                    sampledBounds[node] = (relative, verified.observedAtMs)
                } else if sampledBounds[node] == nil {
                    let beforeBoundsCalls = budget.calls
                    if let sampled = backend.readBackendNodeBounds(node.index, windowRect: windowRect) {
                        if budget.calls == beforeBoundsCalls { _ = recordBackendCalls(1) }
                        sampledBounds[node] = sampled
                    } else {
                        extraReasons.insert("geometry-unavailable")
                    }
                }
            }
            return (value, complete, reasons)
        }
    }

    /// Post-privacy-gate control readout for the 7 value-bearing interactive control roles.
    public func readControlValue(of node: AXNodeHandle, maxUnits: Int? = nil) -> String? {
        if case .value(let read) = readControlValueForTraversal(of: node, maxUnits: maxUnits) {
            return read.text
        }
        return nil
    }

    private func purgeSensitiveControlState(for node: AXNodeHandle) {
        chargedDisplayText.removeValue(forKey: node)
        controlLabels.removeValue(forKey: node)
        sampledBounds.removeValue(forKey: node)
        inspectedNodes.removeValue(forKey: node)
    }

    /// Post-privacy-gate control readout preserving exact `.pruned` vs `.unavailable` distinctions
    /// so TOCTOU security flips purge prior `displayText`/`bounds` and never leave stale nodes behind.
    internal func readControlValueForTraversal(
        of node: AXNodeHandle,
        maxUnits: Int? = nil
    ) -> WeightedSurfaceControlRead {
        func recordPrunedReason(_ reason: WeightedSurfaceTraversalReason) {
            switch reason {
            case .workBudget: extraReasons.insert("tree-call-budget")
            case .timeBudget: extraReasons.insert("tree-time-budget")
            case .securityPruned: extraReasons.insert("node-security-excluded")
            default: extraReasons.insert("node-text-unavailable")
            }
        }

        let prior = inspectedNodes[node]
        let requiresFullInspect = prior == nil || (
            node == root && BrowserGate.shouldBlockPrivateWindows(
                applicationId: application.applicationId,
                spec: spec,
                isBrowserCandidate: isBrowserCandidate
            )
        )

        let verifiedRole: String
        var fullVerified: VerifiedNode?

        if requiresFullInspect {
            switch fetchAndGateNode(node, enforceIgnoredFilter: false) {
            case .aborted:
                return .pruned(.securityPruned)
            case .pruned(let reason):
                recordPrunedReason(reason)
                if reason == .securityPruned { purgeSensitiveControlState(for: node) }
                return .pruned(reason)
            case .allowed(let value):
                fullVerified = value
                verifiedRole = value.role
            }
        } else {
            switch fetchAndGateNodeSecurity(node) {
            case .aborted:
                return .pruned(.securityPruned)
            case .pruned(let reason):
                recordPrunedReason(reason)
                if reason == .securityPruned { purgeSensitiveControlState(for: node) }
                return .pruned(reason)
            case .allowed(let value):
                verifiedRole = value.role
            }
        }

        if let prior, prior.role != verifiedRole {
            if node == root { abort(.boundaryMismatch) }
            else {
                extraReasons.insert("node-role-changed")
                purgeSensitiveControlState(for: node)
            }
            return .pruned(.securityPruned)
        }
        guard SafeAXControlValue.allowedRoles.contains(verifiedRole) else {
            return .unavailable
        }

        if let verified = fullVerified {
            let safeLabel = SafeAXDisplayText.label(
                title: verified.label,
                description: chargedDisplayText[node],
                maxUnits: spec.maxNodeTextUnits
            )
            if verified.title != nil || verified.description != nil || verified.label != nil {
                controlLabels[node] = (title: verified.title ?? verified.label, description: verified.description)
            }
            inspectedNodes[node] = AXNodeInfo(
                handle: node,
                role: verified.role,
                childCount: verified.childCount,
                isFocused: verified.isFocused,
                observedAtMs: verified.observedAtMs,
                identifier: verified.identifier,
                subrole: verified.safeSubrole,
                label: safeLabel
            )
            if let windowRect = initialWindowRect,
               let rect = verified.absoluteRect,
               let relative = rect.relative(to: windowRect) {
                sampledBounds[node] = (relative, verified.observedAtMs)
            }
        }

        let priorCharged = maxChargedTextUnits[node] ?? 0
        // If this control already has charged displayText and zero text budget remains, keep it intact
        // after security verification without wasting a value IPC or truncating the existing label.
        if priorCharged > 0, budget.remainingTextUnits == 0 {
            extraReasons.insert("text-budget")
            return .unavailable
        }
        let nodeCap = maxUnits ?? spec.maxNodeTextUnits
        let effectiveLimit = min(nodeCap, priorCharged + budget.remainingTextUnits)
        guard effectiveLimit > 0 else {
            extraReasons.insert("text-budget")
            return .unavailable
        }

        var rawValue: AXControlRawValue?
        var valueDescription: String?

        if SafeAXControlValue.allowsValueRead(role: verifiedRole, policy: policy) {
            guard verifyKernelGates() else { return .pruned(.securityPruned) }
            guard canContinue, let backend else {
                let reason: WeightedSurfaceTraversalReason = clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget
                recordPrunedReason(reason)
                return .pruned(reason)
            }
            let beforeCalls = budget.calls
            let result = backend.readBackendControlValue(
                node.index,
                expectedRole: verifiedRole,
                maxUnits: effectiveLimit
            )
            switch result {
            case .fatal(let failure):
                abort(failure)
                return .pruned(.securityPruned)
            case .pruned(let reason):
                if budget.calls == beforeCalls { _ = recordBackendCalls(1) }
                recordPrunedReason(reason)
                if reason == .securityPruned { purgeSensitiveControlState(for: node) }
                return .pruned(reason)
            case .unavailable:
                if budget.calls == beforeCalls, !recordBackendCalls(1) {
                    let reason: WeightedSurfaceTraversalReason = clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget
                    recordPrunedReason(reason)
                    return .pruned(reason)
                }
                guard verifyKernelGates() else { return .pruned(.securityPruned) }
            case let .value(val, desc):
                if budget.calls == beforeCalls, !recordBackendCalls(1) {
                    let reason: WeightedSurfaceTraversalReason = clock.monotonicMs >= effectiveDeadlineMs ? .timeBudget : .workBudget
                    recordPrunedReason(reason)
                    return .pruned(reason)
                }
                guard verifyKernelGates() else { return .pruned(.securityPruned) }
                rawValue = val
                valueDescription = desc
            }
        }

        let labels = controlLabels[node]
        let fallbackTitle = labels?.title ?? inspectedNodes[node]?.label
        let fallbackDescription = labels?.description
        guard let formatted = SafeAXControlValue.formatReadout(
            role: verifiedRole,
            title: fallbackTitle,
            description: fallbackDescription,
            rawValue: rawValue,
            valueDescription: valueDescription,
            maxUnits: effectiveLimit
        ) else {
            return .unavailable
        }

        let deltaUnits = max(0, formatted.utf16.count - priorCharged)
        if deltaUnits > 0 {
            guard budget.consumeText(deltaUnits, requested: effectiveLimit) else {
                abort(.boundaryUnverified)
                return .pruned(.securityPruned)
            }
        }
        maxChargedTextUnits[node] = max(priorCharged, formatted.utf16.count)
        chargedDisplayText[node] = formatted
        let mappedRole = verifiedRole == "AXComboBox" ? "editable" : "other"
        return .value(SurfaceNodeRead(
            id: "sample-\(node.index)",
            role: mappedRole,
            text: formatted,
            observedAtMs: clock.unixMs
        ))
    }

    /// Commits deferred `AXWindow` display-text charges strictly for samples retained
    /// in the final output, bounding against remaining `ReadBudget` after all content
    /// leaves and controls have already read their text.
    internal func commitDeferredWindowDisplayText(
        for samples: [WeightedSurfaceSample<AXNodeHandle>]
    ) -> [WeightedSurfaceSample<AXNodeHandle>] {
        guard !deferredWindowDisplayText.isEmpty else { return samples }
        return samples.map { sample in
            guard sample.textRead == nil,
                  chargedDisplayText[sample.handle] == nil,
                  let deferred = deferredWindowDisplayText.removeValue(forKey: sample.handle) else {
                return sample
            }
            let cap = min(min(spec.maxNodeTextUnits, SafeAXDisplayText.maxWindowDisplayUnits), budget.remainingTextUnits)
            var finalText: String? = nil
            if cap > 0,
               let sliced = boundedUTF16Slice(deferred, start: 0, length: min(deferred.utf16.count, cap)),
               !sliced.isEmpty {
                if budget.consumeText(sliced.utf16.count, requested: cap) {
                    chargedDisplayText[sample.handle] = sliced
                    maxChargedTextUnits[sample.handle] = max(maxChargedTextUnits[sample.handle] ?? 0, sliced.utf16.count)
                    finalText = sliced
                    if sliced.utf16.count < deferred.utf16.count {
                        extraReasons.insert("text-budget")
                    }
                }
            } else {
                extraReasons.insert("text-budget")
            }
            let updatedMetadata = WeightedSurfaceMetadata(
                role: sample.metadata.role,
                childCount: sample.metadata.childCount,
                isFocused: sample.metadata.isFocused,
                observedAtMs: sample.metadata.observedAtMs,
                isEnabled: sample.metadata.isEnabled,
                displayText: finalText,
                bounds: sample.metadata.bounds,
                subrole: sample.metadata.subrole
            )
            return WeightedSurfaceSample(
                handle: sample.handle,
                parent: sample.parent,
                metadata: updatedMetadata,
                textRead: sample.textRead
            )
        }
    }

    /// Returns already-charged display text (such as `AXWebArea` title + URL) or charges
    /// and bounds the node's pre-fetched, security-gated `label` against `ReadBudget`.
    public func displayText(of node: AXNodeHandle, maxUnits: Int? = nil) -> String? {
        guard abortFailure == nil, !budget.textViolated else { return nil }
        if let existing = chargedDisplayText[node] {
            return existing
        }
        let deferred = deferredWindowDisplayText[node]
        guard let raw = deferred ?? inspectedNodes[node]?.label, !raw.isEmpty else { return nil }
        let roleCap = inspectedNodes[node]?.role == "AXWindow"
            ? min(maxUnits ?? spec.maxNodeTextUnits, SafeAXDisplayText.maxWindowDisplayUnits)
            : (maxUnits ?? spec.maxNodeTextUnits)
        let cap = min(roleCap, budget.remainingTextUnits)
        guard cap > 0 else {
            extraReasons.insert("text-budget")
            return nil
        }
        guard let sliced = boundedUTF16Slice(raw, start: 0, length: min(raw.utf16.count, cap)),
              !sliced.isEmpty else { return nil }
        guard budget.consumeText(sliced.utf16.count, requested: cap) else {
            abort(.boundaryUnverified)
            return nil
        }
        deferredWindowDisplayText.removeValue(forKey: node)
        chargedDisplayText[node] = sliced
        maxChargedTextUnits[node] = max(maxChargedTextUnits[node] ?? 0, sliced.utf16.count)
        return sliced
    }

    public func bounds(of node: AXNodeHandle) -> (bounds: SurfaceBounds, observedAtMs: Int64)? {
        if let cached = sampledBounds[node] {
            return (cached.0, cached.1)
        }
        guard let windowRect = initialWindowRect, verifyKernelGates(), canContinue, inspectedNodes[node] != nil, let backend else {
            return nil
        }
        let before = budget.calls
        guard let sampled = backend.readBackendNodeBounds(node.index, windowRect: windowRect) else {
            extraReasons.insert("geometry-unavailable")
            return nil
        }
        if budget.calls == before, !recordBackendCalls(1) { return nil }
        sampledBounds[node] = sampled
        return (sampled.0, sampled.1)
    }

    internal func noteExtraReason(_ reason: String) {
        extraReasons.insert(reason)
    }
}
