import Foundation
import ApplicationServices
import CollectorCore

/// Scoped per-`readSurface` backend holding temporary AX node handles, cached
/// geometry, and static text labels. Lives strictly for one `SurfaceCaptureRunner.run`
/// invocation so traversal state and AXUIElement handles are never retained across reads.
final class AXSurfaceBackendSession: AXSurfaceBackend {
    private struct CachedStaticLabels {
        let title: String?
        let description: String?
    }

    private enum LocalLeafSafety {
        case ok
        case budgetExhausted
        case sensitive
        case unavailable
    }

    private let provider: AXFieldProvider
    private let window: AXUIElement
    private let focusedAnchor: AXUIElement?
    private let focusRole: String?
    private let focusIsText: Bool
    private let initialRoleFailure: SurfaceReadFailure?

    // Immutable 2-attribute post-gate batch for value-bearing controls only (never used in blind metadata reads).
    nonisolated(unsafe) private static let controlValueAttributesArray: CFArray = [
        kAXValueAttribute,
        kAXValueDescriptionAttribute,
    ] as CFArray

    weak var activeSurfaceContext: SafeAXContext?
    private(set) var totalUsedCalls = 0
    private(set) var totalUsedTextUnits = 0
    private var handles: [AXUIElement]
    private var rootIndex = 0
    private var rects: [Int: SurfaceAbsoluteRect] = [:]
    private var staticLabels: [Int: CachedStaticLabels] = [:]

    init(
        provider: AXFieldProvider,
        window: AXUIElement,
        rootElement: AXUIElement,
        focusedAnchor: AXUIElement?,
        focusRole: String?,
        focusIsText: Bool,
        initialRoleFailure: SurfaceReadFailure?
    ) {
        self.provider = provider
        self.window = window
        self.focusedAnchor = focusedAnchor
        self.focusRole = focusRole
        self.focusIsText = focusIsText
        self.initialRoleFailure = initialRoleFailure
        self.handles = [rootElement]
    }

    func internHandle(_ element: AXUIElement) -> Int? {
        if let existing = handles.firstIndex(where: { CFEqual($0, element) }) {
            return existing
        }
        guard handles.count < 576 else { return nil }
        handles.append(element)
        return handles.count - 1
    }

    func resolveReferences(_ pairs: [(String, Int)], expectedCount: Int) -> [(String, AXUIElement)]? {
        let references = pairs.compactMap { pair -> (String, AXUIElement)? in
            guard pair.1 >= 0, pair.1 < handles.count else { return nil }
            return (pair.0, handles[pair.1])
        }
        return references.count == expectedCount ? references : nil
    }

    private func cacheStaticLabels(for index: Int, facts: AXMetadataBatch.Snapshot) {
        guard !facts.hasSensitiveEvidence,
              facts.role == "AXStaticText",
              TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
            staticLabels.removeValue(forKey: index)
            return
        }
        // Preserve display labels captured during initial traversal when a subsequent
        // 3-attribute security re-check confirms the node is still safe AXStaticText.
        guard facts.includesDisplayMetadata else { return }
        if facts.safeTitle != nil || facts.safeDescription != nil {
            staticLabels[index] = CachedStaticLabels(title: facts.safeTitle, description: facts.safeDescription)
        } else {
            staticLabels.removeValue(forKey: index)
        }
    }

    private func isExplorationBudgetExhausted() -> Bool {
        guard let ctx = activeSurfaceContext else {
            return SystemCollectorClock().monotonicMs >= provider.currentDeadlineMs
        }
        return !ctx.isAborted && !ctx.budget.textViolated && !ctx.canContinue
    }

    private func budgetExhaustionReason() -> String {
        if let ctx = activeSurfaceContext {
            return SystemCollectorClock().monotonicMs >= ctx.effectiveDeadlineMs ? "tree-time-budget" : "tree-call-budget"
        }
        return SystemCollectorClock().monotonicMs >= provider.currentDeadlineMs ? "tree-time-budget" : "tree-call-budget"
    }

    private func surfaceMarkerStringForRange(
        on element: AXUIElement,
        start: Int,
        length: Int,
        verifyLocal: () -> LocalLeafSafety,
        onSensitive: () -> Void
    ) -> String? {
        guard provider.policy.textMarkers == true else { return nil }
        func verify() -> Bool {
            switch verifyLocal() {
            case .ok: return true
            case .sensitive: onSensitive(); return false
            case .budgetExhausted, .unavailable: return false
            }
        }
        guard verify() else { return nil }
        return TextMarkerBridge.shared.string(
            field: element,
            start: start,
            length: length,
            permit: { self.provider.permitCall(on: element) },
            permitText: {
                guard verify() else { return false }
                return self.provider.permitCall(on: element)
            },
            received: { units in
                self.provider.chargeTextUnits(units, requested: length)
            }
        )
    }

    // MARK: - AXSurfaceBackend

    func bindSurfaceContext(_ context: SafeAXContext?) {
        if context == nil, let finished = activeSurfaceContext {
            totalUsedCalls = max(totalUsedCalls, finished.budget.calls)
            totalUsedTextUnits = max(totalUsedTextUnits, finished.budget.textUnits)
        }
        activeSurfaceContext = context
    }

    func verifyDesktopAndApplication() -> SurfaceReadFailure? {
        if provider.privateWindowBlocked || provider.sensitiveWindowBlocked { return .securityExcluded }
        if provider.isOwnershipBoundaryFailed || provider.isWindowBoundaryFailed { return .boundaryUnverified }
        let (current, evidence) = provider.captureBoundaryDiagnostic { provider.application() }
        guard current != nil else {
            return evidence.failure ?? (provider.secureInputObserved ? .securityExcluded : .boundaryUnverified)
        }
        return nil
    }

    func resolveRegionParentRoot() -> Int? {
        guard let anchor = focusedAnchor,
              let parent = provider.elementAttribute(anchor, kAXParentAttribute as CFString),
              let parentRole = AXValueCodec.string(provider.attribute(parent, kAXRoleAttribute as CFString)),
              ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXList", "AXTable", "AXOutline", "AXRow", "AXCell"].contains(parentRole) else {
            return nil
        }
        if handles.count == 1 {
            handles[0] = parent
            rects.removeValue(forKey: 0)
            staticLabels.removeValue(forKey: 0)
            rootIndex = 0
            return 0
        }
        guard let resolved = internHandle(parent) else { return nil }
        rootIndex = resolved
        return resolved
    }

    func readBackendWindowRect() -> SurfaceAbsoluteRect? {
        let phaseCutoff = provider.currentDeadlineMs
        var verifiedRect: SurfaceAbsoluteRect?
        return AXPhaseBudget.readOptionalGeometry(
            nowMs: { SystemCollectorClock().monotonicMs },
            phaseDeadlineMs: phaseCutoff,
            verifyBoundary: {
                if self.provider.isWindowOnly {
                    let inspected = self.provider.inspectValidUnfocusedWindow(self.window)
                    verifiedRect = inspected.rect
                    return inspected.valid
                }
                guard self.provider.elementOwnedByWindow(self.window, isRoot: true) else { return false }
                let facts = self.provider.metadata(self.window)
                if facts.hasSensitiveEvidence {
                    self.provider.markSensitiveWindowBlocked()
                    return false
                }
                if self.provider.rejectIfPrivateWindow(self.window, facts: facts) { return false }
                guard TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
                    return false
                }
                verifiedRect = facts.safeRect
                return true
            },
            read: { geometryDeadline in
                if let verifiedRect { return verifiedRect }
                return self.provider.surfaceRect(of: self.window, deadlineMs: geometryDeadline)
            }
        )
    }

    private enum BaseNodeInspection {
        case ready(element: AXUIElement, isFocused: Bool, facts: AXMetadataBatch.Snapshot, role: String)
        case pruned(WeightedSurfaceTraversalReason)
        case fatal(SurfaceReadFailure)
    }

    private func fetchBaseNodeInspection(_ index: Int, isRoot: Bool, securityOnly: Bool) -> BaseNodeInspection {
        guard index >= 0, index < handles.count else { return .pruned(.providerRefused) }
        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .fatal(.securityExcluded)
        }
        let element = handles[index]
        let isFocused = focusedAnchor.map { CFEqual(element, $0) } ?? false
        let (factsResult, evidence) = provider.captureBoundaryDiagnostic { () -> AXMetadataBatch.Snapshot? in
            guard provider.elementOwnedByWindow(element, isRoot: isRoot) else { return nil }
            return securityOnly ? provider.securityMetadata(element) : provider.metadata(element)
        }
        guard let facts = factsResult, let role = facts.role else {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            if factsResult?.hasSensitiveEvidence == true || evidence.failure == .securityExcluded {
                if isRoot && CFEqual(element, window) {
                    provider.markSensitiveWindowBlocked()
                    return .fatal(.securityExcluded)
                }
                if isFocused {
                    return .fatal(.securityExcluded)
                }
            }
            if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
                return .fatal(.securityExcluded)
            }
            if isRoot {
                if provider.isWindowOnly {
                    return .fatal(evidence.failure ?? .boundaryUnverified)
                }
                if let failure = evidence.failure, failure == .boundaryMismatch || failure == .securityExcluded {
                    return .fatal(failure)
                }
                return .pruned(.providerRefused)
            }
            // Non-root child belonging to a helper renderer PID, sensitive element, or unowned subtree
            // is pruned individually rather than aborting the whole window tree, and explicit security
            // evidence must always take precedence over exploration budget exhaustion.
            if factsResult?.hasSensitiveEvidence == true
                || evidence.failure == .boundaryMismatch
                || evidence.failure == .securityExcluded {
                return .pruned(.securityPruned)
            }
            if isExplorationBudgetExhausted() {
                return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
            }
            return .pruned(.providerRefused)
        }
        if facts.hasSensitiveEvidence {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            if isRoot || isFocused {
                if isRoot && (role == "AXWindow" || CFEqual(element, window)) {
                    provider.markSensitiveWindowBlocked()
                }
                return .fatal(.securityExcluded)
            }
            return .pruned(.securityPruned)
        }
        if !securityOnly && isRoot && (role == "AXWindow" || CFEqual(element, window)) &&
            provider.rejectIfPrivateWindow(element, facts: facts) {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .fatal(.securityExcluded)
        }
        if isRoot && provider.isWindowOnly && role != "AXWindow" {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .fatal(role.isEmpty ? .boundaryAXFailed : .boundaryMismatch)
        }
        return .ready(element: element, isFocused: isFocused, facts: facts, role: role)
    }

    static func composeNodeDisplayText(
        role: String,
        facts: AXMetadataBatch.Snapshot,
        maxUnits: Int
    ) -> String? {
        SafeAXDisplayText.compose(
            role: role,
            title: facts.safeTitle,
            description: facts.safeDescription,
            url: role == "AXWindow" ? (facts.safeDocument ?? facts.safeURL) : facts.safeURL,
            maxUnits: maxUnits
        )
    }

    func inspectBackendNode(_ index: Int, isRoot: Bool) -> AXBackendInspection {
        let element: AXUIElement
        let isFocused: Bool
        let facts: AXMetadataBatch.Snapshot
        let role: String
        switch fetchBaseNodeInspection(index, isRoot: isRoot, securityOnly: false) {
        case .pruned(let reason): return .pruned(reason)
        case .fatal(let failure): return .fatal(failure)
        case let .ready(readyElement, readyFocused, readyFacts, readyRole):
            element = readyElement
            isFocused = readyFocused
            facts = readyFacts
            role = readyRole
        }
        let safeSubrole: String?
        if case .value(let sub) = facts.subroleRead, !sub.isEmpty {
            safeSubrole = sub
        } else {
            safeSubrole = nil
        }
        let isIgnoredNode = !isRoot && !isFocused && (
            provider.adapter.spec.ignoredRoles.contains(role) ||
            (safeSubrole.map { provider.adapter.spec.ignoredSubroles.contains($0) } ?? false)
        )
        var childCount: CFIndex = 0
        if !isIgnoredNode,
           WeightedSurfaceTraversal.rolePolicy(
               for: role,
               extraRolePolicies: provider.adapter.spec.extraRolePolicies
           )?.readsText == false {
            guard provider.permitCall(on: element) else {
                return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
            }
            guard NativeOperation.getCount(element, kAXChildrenAttribute as CFString, &childCount) == .success else {
                return .pruned(.providerRefused)
            }
        }
        let safeRect = facts.safeRect
        if let safeRect {
            rects[index] = safeRect
        } else {
            rects.removeValue(forKey: index)
        }
        cacheStaticLabels(for: index, facts: facts)
        let displayText = Self.composeNodeDisplayText(
            role: role,
            facts: facts,
            maxUnits: provider.adapter.spec.maxNodeTextUnits
        )
        let label = SafeAXDisplayText.label(
            title: facts.safeTitle,
            description: facts.safeDescription,
            maxUnits: provider.adapter.spec.maxNodeTextUnits
        )
        let isWindowRoot = isRoot && (role == "AXWindow" || CFEqual(element, window))
        return .allowed(
            role: role,
            subrole: facts.subroleRead,
            protectedContent: facts.protectedRead,
            childCount: childCount,
            isFocused: isFocused,
            observedAtMs: SystemCollectorClock().unixMs,
            isEnabled: facts.isEnabled,
            displayText: displayText,
            windowTitle: isWindowRoot ? facts.safeTitle : nil,
            absoluteRect: safeRect,
            identifier: facts.safeIdentifier,
            label: label,
            title: facts.safeTitle,
            description: facts.safeDescription
        )
    }

    func inspectBackendNodeSecurity(_ index: Int, isRoot: Bool) -> AXBackendSecurityInspection {
        let securityOnly = !(isRoot && provider.shouldBlockPrivateWindows)
        switch fetchBaseNodeInspection(index, isRoot: isRoot, securityOnly: securityOnly) {
        case .pruned(let reason): return .pruned(reason)
        case .fatal(let failure): return .fatal(failure)
        case let .ready(_, isFocused, facts, role):
            if !TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) {
                rects.removeValue(forKey: index)
            }
            cacheStaticLabels(for: index, facts: facts)
            return .allowed(
                role: role,
                subrole: facts.subroleRead,
                protectedContent: facts.protectedRead,
                isFocused: isFocused
            )
        }
    }

    func parentBackendNode(of index: Int) -> Int? {
        guard index >= 0, index < handles.count,
              let parent = provider.elementAttribute(handles[index], kAXParentAttribute as CFString) else {
            return nil
        }
        return internHandle(parent)
    }

    func childrenBackendPage(of index: Int, expectedRole: String, offset: Int, limit: Int) -> WeightedSurfaceChildrenRead<Int> {
        guard index >= 0, index < handles.count else { return .unavailable(.providerRefused) }
        let element = handles[index]
        guard provider.elementOwnedByWindow(element, isRoot: index == rootIndex) else {
            if isExplorationBudgetExhausted() {
                return .unavailable(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
            }
            return .unavailable(.securityPruned)
        }
        let facts = provider.securityMetadata(element)
        if facts.status == .notPermitted || isExplorationBudgetExhausted() {
            return .unavailable(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
        }
        if facts.hasSensitiveEvidence && CFEqual(element, window) {
            provider.markSensitiveWindowBlocked()
            return .unavailable(.securityPruned)
        }
        guard !facts.hasSensitiveEvidence,
              let role = facts.role, role == expectedRole,
              (WeightedSurfaceTraversal.rolePolicy(
                  for: role,
                  extraRolePolicies: provider.adapter.spec.extraRolePolicies
              )?.readsText == false || role == "AXStaticText"),
              TextSecurityGate.mayTraverse(subrole: facts.subroleRead, protectedContent: facts.protectedRead) else {
            return .unavailable(.securityPruned)
        }
        var values: CFArray?
        guard provider.permitCall(on: element) else {
            return .unavailable(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
        }
        guard NativeOperation.copyValues(element, kAXChildrenAttribute as CFString, offset, limit, &values) == .success,
              let children = AXValueCodec.elements(values, maxCount: limit) else {
            return .unavailable(.providerRefused)
        }
        var indices: [Int] = []
        for child in children {
            guard let childIndex = internHandle(child) else { return .unavailable(.pendingBudget) }
            indices.append(childIndex)
        }
        return .values(indices)
    }

    func classifyStrictNodeSecurity(
        _ index: Int,
        role: String,
        subrole: TextSecurityGate.SubroleRead
    ) -> SecureStatus? {
        guard index >= 0, index < handles.count else { return nil }
        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            return .sensitive
        }
        return provider.strictSecurityStatus(on: handles[index], role: role, subrole: subrole)
    }

    func readBackendNodeText(_ index: Int, expectedRole: String, maxUnits: Int, staticTextProbe: StaticTextPolicy) -> AXBackendTextRead {
        guard index >= 0, index < handles.count else { return .unavailable(reasons: ["node-text-unavailable"]) }
        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked { return .fatal(.securityExcluded) }
        let element = handles[index]
        let isRootOrFocus = (index == rootIndex) || (focusedAnchor.map { CFEqual(element, $0) } ?? false)

        // Window/focus/desktop verification runs at readSurface entry and in
        // verifyFinalSurfaceBoundary using reserved calls; per-leaf reads check
        // only local element safety and budget/deadline so one leaf never aborts the tree.
        func verifyLocalLeafSafety() -> LocalLeafSafety {
            if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
                staticLabels.removeValue(forKey: index)
                return .sensitive
            }
            if isExplorationBudgetExhausted() { return .budgetExhausted }
            let facts = provider.securityMetadata(element)
            if facts.hasSensitiveEvidence {
                staticLabels.removeValue(forKey: index)
                return .sensitive
            }
            if facts.status == .notPermitted || isExplorationBudgetExhausted() { return .budgetExhausted }
            guard facts.role == expectedRole else {
                staticLabels.removeValue(forKey: index)
                return .unavailable
            }
            let status = provider.secureStatus(facts, on: element)
            if status == .sensitive {
                staticLabels.removeValue(forKey: index)
                return .sensitive
            }
            if isExplorationBudgetExhausted() { return .budgetExhausted }
            guard provider.policy.allows(status) else {
                staticLabels.removeValue(forKey: index)
                return .unavailable
            }
            if expectedRole == "AXStaticText" {
                cacheStaticLabels(for: index, facts: facts)
            }
            return .ok
        }

        func runStaticTextFallback(maxUnits fallbackMaxUnits: Int? = nil, defaultReasons: [String]) -> AXBackendTextRead? {
            guard expectedRole == "AXStaticText" else { return nil }
            guard !provider.secureInputObserved, !provider.privateWindowBlocked else { return .fatal(.securityExcluded) }
            if isExplorationBudgetExhausted() {
                return .unavailable(reasons: [budgetExhaustionReason()] + defaultReasons)
            }
            let unitCap = min(maxUnits, fallbackMaxUnits ?? maxUnits)
            let effectiveMaxUnits = min(
                unitCap,
                provider.remainingSampleTextUnits,
                activeSurfaceContext?.budget.remainingTextUnits ?? unitCap
            )
            guard effectiveMaxUnits > 0 else {
                return .unavailable(reasons: ["text-budget"] + defaultReasons)
            }
            let cached = staticLabels[index]
            let outcome = StaticTextFallback.resolve(
                maxUnits: effectiveMaxUnits,
                cachedTitle: cached?.title,
                cachedDescription: cached?.description,
                verifySafety: {
                    switch verifyLocalLeafSafety() {
                    case .ok: return .ok
                    case .sensitive: return .sensitive
                    case .budgetExhausted: return .budgetExhausted
                    case .unavailable: return .unavailable
                    }
                },
                readValue: {
                    AXValueCodec.string(self.provider.attribute(element, kAXValueAttribute as CFString))
                },
                charge: { units in
                    self.provider.chargeTextUnits(units, requested: effectiveMaxUnits)
                }
            )
            switch outcome {
            case let .text(value, truncated):
                var reasons = defaultReasons
                if truncated && !reasons.contains("text-budget") { reasons.append("text-budget") }
                return .text(value: value, complete: false, reasons: reasons)
            case .empty:
                return .text(value: "", complete: false, reasons: defaultReasons)
            case .sensitive:
                staticLabels.removeValue(forKey: index)
                return isRootOrFocus ? .fatal(.securityExcluded) : .unavailable(reasons: ["node-security-excluded"])
            case .budgetExhausted:
                return .unavailable(reasons: [budgetExhaustionReason()] + defaultReasons)
            case .textBudgetViolated:
                return .fatal(.boundaryUnverified)
            case .unavailable:
                if isExplorationBudgetExhausted() {
                    return .unavailable(reasons: [budgetExhaustionReason()] + defaultReasons)
                }
                return nil
            }
        }

        if isExplorationBudgetExhausted() {
            return .unavailable(reasons: [budgetExhaustionReason()])
        }

        let total = provider.numberOfCharacters(of: element)
        if isExplorationBudgetExhausted() {
            return .unavailable(reasons: [budgetExhaustionReason()])
        }

        let probeLimit: Int?
        if case .boundedRangeProbe(let limit) = staticTextProbe {
            probeLimit = min(maxUnits, max(1, min(StaticTextRangeProbe.maximumPrefixUnits, limit)))
        } else {
            probeLimit = nil
        }

        if expectedRole == "AXStaticText", (total == nil || total == 0), let probeLimit {
            // Fast path (0-1 IPC): reuse batched safeTitle/safeDescription or read one
            // verified bounded AXValue before falling back to multi-round range probing.
            if let fallback = runStaticTextFallback(maxUnits: probeLimit, defaultReasons: ["static-text-length-unverified"]) {
                return fallback
            }
            var sensitiveDetected = false
            var desktopFailed = false
            var budgetHit = false
            var rangeAttributeUnsupported = false
            func checkProbeLeaf() -> Bool {
                guard !provider.secureInputObserved, !provider.privateWindowBlocked else { sensitiveDetected = true; return false }
                guard provider.application() != nil else {
                    if provider.secureInputObserved { sensitiveDetected = true } else { desktopFailed = true }
                    return false
                }
                switch verifyLocalLeafSafety() {
                case .ok: return true
                case .sensitive: sensitiveDetected = true; return false
                case .budgetExhausted: budgetHit = true; return false
                case .unavailable: return false
                }
            }
            let probe = SurfaceStaticTextRead.read(
                budget: probeLimit,
                initialPrefixUnits: min(probeLimit, StaticTextRangeProbe.maximumPrefixUnits),
                stopAfterNonempty: false,
                sampleGeometry: {},
                canStartAttempt: { !rangeAttributeUnsupported && (self.activeSurfaceContext?.canContinue ?? true) },
                shouldContinue: { self.activeSurfaceContext.map { !$0.isAborted && self.provider.boundaryBeforeDeadline() } ?? true },
                precheck: { checkProbeLeaf() },
                readRange: { start, length in
                    let read = self.provider.stringForRangeWithStatus(on: element, start: start, length: length)
                    if read.status == .attributeUnsupported || read.status == .notImplemented {
                        rangeAttributeUnsupported = true
                    }
                    return read.value
                },
                charge: { _ in !(self.activeSurfaceContext?.budget.textViolated ?? false) && !self.provider.sampleTextBudgetViolated },
                postcheck: {
                    let lengthOk = total == nil || self.provider.numberOfCharacters(of: element) == total
                    if !lengthOk && self.isExplorationBudgetExhausted() { budgetHit = true }
                    return lengthOk && checkProbeLeaf()
                }
            )
            if sensitiveDetected {
                return isRootOrFocus ? .fatal(.securityExcluded) : .unavailable(reasons: ["node-security-excluded"])
            }
            if probe.failure == .oversizedResponse || provider.sampleTextBudgetViolated || (activeSurfaceContext?.budget.textViolated ?? false) {
                return .fatal(.boundaryUnverified)
            }
            if desktopFailed || provider.secureInputObserved {
                return .fatal(provider.secureInputObserved ? .securityExcluded : .boundaryUnverified)
            }
            if probe.failure != nil {
                if budgetHit || isExplorationBudgetExhausted() {
                    return .unavailable(reasons: [budgetExhaustionReason(), "static-text-length-unverified"])
                }
                return .unavailable(reasons: ["static-text-length-unverified", "node-text-unavailable"])
            }
            if let text = probe.text {
                return .text(value: text, complete: false, reasons: ["static-text-length-unverified"])
            }
            return .unavailable(reasons: ["static-text-length-unverified", "node-text-unavailable"])
        }

        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            return .fatal(.securityExcluded)
        }

        let requested = min(total ?? maxUnits, maxUnits)
        var text: String? = total == 0 ? "" : provider.stringForRangeWithStatus(on: element, start: 0, length: requested).value
        if provider.sampleTextBudgetViolated || (activeSurfaceContext?.budget.textViolated ?? false) {
            return .fatal(.boundaryUnverified)
        }
        if text == nil && isExplorationBudgetExhausted() {
            return .unavailable(reasons: [budgetExhaustionReason()])
        }

        func tryBoundedKnownLengthValue(expectedTotal: Int) -> AXBackendTextRead? {
            guard provider.numberOfCharacters(of: element) == expectedTotal else {
                return .unavailable(reasons: [isExplorationBudgetExhausted() ? budgetExhaustionReason() : "node-text-unavailable"])
            }
            switch verifyLocalLeafSafety() {
            case .ok:
                text = provider.boundedKnownLengthValue(of: element)
                if provider.sampleTextBudgetViolated || (activeSurfaceContext?.budget.textViolated ?? false) {
                    return .fatal(.boundaryUnverified)
                }
                if text == nil && isExplorationBudgetExhausted() {
                    return .unavailable(reasons: [budgetExhaustionReason()])
                }
                return nil
            case .budgetExhausted:
                return .unavailable(reasons: [budgetExhaustionReason()])
            case .sensitive:
                return isRootOrFocus ? .fatal(.securityExcluded) : .unavailable(reasons: ["node-security-excluded"])
            case .unavailable:
                return .unavailable(reasons: ["node-text-unavailable"])
            }
        }

        // For short known-length leaves (<= 1024 UTF-16 code units), prefer a single
        // verified AXValue read over multi-IPC text-marker traversal when AXStringForRange
        // is unsupported, keeping exact pre/post character count and security checks.
        var triedBoundedValue = false
        if text == nil, let total, total > 0, total <= min(maxUnits, 1024) {
            triedBoundedValue = true
            if let earlyReturn = tryBoundedKnownLengthValue(expectedTotal: total) {
                return earlyReturn
            }
        }
        if text == nil, provider.policy.textMarkers == true {
            var markerSensitive = false
            text = surfaceMarkerStringForRange(
                on: element,
                start: 0,
                length: requested,
                verifyLocal: verifyLocalLeafSafety,
                onSensitive: { markerSensitive = true }
            )
            if markerSensitive {
                return isRootOrFocus ? .fatal(.securityExcluded) : .unavailable(reasons: ["node-security-excluded"])
            }
            if provider.sampleTextBudgetViolated || (activeSurfaceContext?.budget.textViolated ?? false) {
                return .fatal(.boundaryUnverified)
            }
            if text == nil && isExplorationBudgetExhausted() {
                return .unavailable(reasons: [budgetExhaustionReason()])
            }
        }
        if text == nil, !triedBoundedValue, let total, total <= maxUnits {
            if let earlyReturn = tryBoundedKnownLengthValue(expectedTotal: total) {
                return earlyReturn
            }
        }
        if text == nil, expectedRole == "AXStaticText" {
            if let fallback = runStaticTextFallback(defaultReasons: total == nil ? ["static-text-length-unverified"] : []) {
                return fallback
            }
        }
        guard let text else {
            return .unavailable(reasons: [isExplorationBudgetExhausted() ? budgetExhaustionReason() : "node-text-unavailable"])
        }
        guard text.utf16.count <= requested, !provider.sampleTextBudgetViolated else {
            return .fatal(.boundaryUnverified)
        }
        switch verifyLocalLeafSafety() {
        case .ok: break
        case .budgetExhausted:
            return .unavailable(reasons: [budgetExhaustionReason()])
        case .sensitive:
            return isRootOrFocus ? .fatal(.securityExcluded) : .unavailable(reasons: ["node-security-excluded"])
        case .unavailable:
            return .unavailable(reasons: ["node-text-unavailable"])
        }
        if let total, provider.numberOfCharacters(of: element) != total {
            return .unavailable(reasons: [isExplorationBudgetExhausted() ? budgetExhaustionReason() : "node-text-unavailable"])
        }
        var reasons: [String] = []
        if total == nil || total! > text.utf16.count { reasons.append("text-budget") }
        return .text(value: text, complete: total == text.utf16.count, reasons: reasons)
    }

    static func boundControlString(_ value: String?, maxUnits: Int) -> String? {
        guard let value, !value.isEmpty, maxUnits > 0 else { return nil }
        if value.utf16.count <= maxUnits { return value }
        guard let sliced = boundedUTF16Slice(value, start: 0, length: maxUnits), !sliced.isEmpty else {
            return nil
        }
        return sliced
    }

    private static func decodeBatchValue(_ values: CFArray, index: Int) -> CFTypeRef? {
        guard let raw = AXValueCodec.arrayElement(values, at: index) else { return nil }
        if AXValueCodec.isNull(raw) { return nil }
        if let wrapped = AXValueCodec.axValue(raw), AXValueGetType(wrapped) == .axError {
            return nil
        }
        return raw
    }

    /// Type-checked decoder for the 2-slot `[AXValue, AXValueDescription]` post-gate control batch.
    static func decodeControlBatch(
        _ batchValues: CFArray,
        maxUnits: Int
    ) -> (rawValue: AXControlRawValue?, valueDescription: String?) {
        guard CFArrayGetCount(batchValues) == 2, maxUnits > 0 else { return (nil, nil) }
        var decodedValue: AXControlRawValue?
        var decodedDesc: String?
        if let rawVal = decodeBatchValue(batchValues, index: 0),
           let parsed = AXValueCodec.controlValue(rawVal) {
            switch parsed {
            case .string(let text):
                decodedValue = boundControlString(text, maxUnits: maxUnits).map(AXControlRawValue.string)
            case .bool, .number:
                decodedValue = parsed
            }
        }
        if let rawDesc = decodeBatchValue(batchValues, index: 1),
           let desc = AXValueCodec.string(rawDesc) {
            decodedDesc = boundControlString(desc, maxUnits: maxUnits)
        }
        return (decodedValue, decodedDesc)
    }

    /// Post-privacy-gate control value reader for the 7 allowed value-bearing control roles.
    /// Fetches `AXValue` and `AXValueDescription` in a single 2-attribute batch IPC, then runs
    /// a post-read `securityMetadata` re-verification to close TOCTOU windows.
    func readBackendControlValue(_ index: Int, expectedRole: String, maxUnits: Int) -> AXBackendControlValueRead {
        guard index >= 0, index < handles.count, maxUnits > 0 else { return .unavailable }
        guard SafeAXControlValue.allowsValueRead(role: expectedRole, policy: provider.policy) else { return .unavailable }
        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            return .fatal(.securityExcluded)
        }
        if isExplorationBudgetExhausted() {
            return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
        }
        let element = handles[index]
        let isRootOrFocus = (index == rootIndex) || (focusedAnchor.map { CFEqual(element, $0) } ?? false)
        guard provider.permitCall(on: element) else {
            return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
        }

        var batchValues: CFArray?
        let status = NativeOperation.copyMultipleValues(
            element,
            Self.controlValueAttributesArray,
            attribute: .controlValueBatch,
            &batchValues
        )

        var decodedValue: AXControlRawValue?
        var decodedDesc: String?

        if status == .success, let batchValues, CFArrayGetCount(batchValues) == 2 {
            let decoded = Self.decodeControlBatch(batchValues, maxUnits: maxUnits)
            decodedValue = decoded.rawValue
            decodedDesc = decoded.valueDescription
        } else if status == .attributeUnsupported || status == .notImplemented {
            // Rare fallback for legacy AX providers that support single-attribute AXValue only.
            if let single = provider.attribute(element, kAXValueAttribute as CFString),
               let parsed = AXValueCodec.controlValue(single) {
                switch parsed {
                case .string(let text):
                    decodedValue = Self.boundControlString(text, maxUnits: maxUnits).map(AXControlRawValue.string)
                case .bool, .number:
                    decodedValue = parsed
                }
            }
        } else {
            if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
                return .fatal(.securityExcluded)
            }
            return .unavailable
        }

        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            return .fatal(.securityExcluded)
        }
        guard decodedValue != nil || decodedDesc != nil else { return .unavailable }

        // Post-read TOCTOU security re-verification mirroring `readBackendNodeText`.
        let postFacts = provider.securityMetadata(element)
        if provider.secureInputObserved || provider.privateWindowBlocked || provider.sensitiveWindowBlocked {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .fatal(.securityExcluded)
        }
        if postFacts.hasSensitiveEvidence {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return isRootOrFocus ? .fatal(.securityExcluded) : .pruned(.securityPruned)
        }
        if postFacts.status == .notPermitted {
            return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
        }
        if postFacts.status != .success {
            if isExplorationBudgetExhausted() {
                return .pruned(budgetExhaustionReason() == "tree-time-budget" ? .timeBudget : .workBudget)
            }
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .pruned(.securityPruned)
        }
        guard postFacts.role == expectedRole,
              TextSecurityGate.mayTraverse(subrole: postFacts.subroleRead, protectedContent: postFacts.protectedRead) else {
            rects.removeValue(forKey: index)
            staticLabels.removeValue(forKey: index)
            return .pruned(.securityPruned)
        }
        return .value(rawValue: decodedValue, valueDescription: decodedDesc)
    }

    func readBackendNodeBounds(_ index: Int, windowRect: SurfaceAbsoluteRect) -> (SurfaceBounds, Int64)? {
        guard index >= 0, index < handles.count, provider.application() != nil else {
            return nil
        }
        let absolute: SurfaceAbsoluteRect
        if let cached = rects[index] {
            absolute = cached
        } else if let fetched = provider.surfaceRect(of: handles[index]) {
            absolute = fetched
        } else {
            return nil
        }
        guard let relative = absolute.relative(to: windowRect) else {
            return nil
        }
        return (relative, SystemCollectorClock().unixMs)
    }

    func verifyFinalSurfaceBoundary() -> SurfaceReadFailure? {
        let (ok, evidence) = provider.captureBoundaryDiagnostic { () -> Bool in
            guard provider.remainsSameFocusAndWindow() else { return false }
            guard let anchor = focusedAnchor else { return true }
            guard let expectedRole = focusRole else {
                if let failure = initialRoleFailure { provider.noteBoundaryDiagnostic(failure) }
                return false
            }
            if focusIsText { return provider.fieldMetadataMatches(expectedRole, on: anchor) }
            return provider.boundaryRole(provider.role(of: anchor), matches: expectedRole)
        }
        return ok ? nil : (evidence.failure ?? .boundaryUnverified)
    }
}
