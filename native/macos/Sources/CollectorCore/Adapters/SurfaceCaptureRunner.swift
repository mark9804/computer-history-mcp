import Foundation

public struct SurfaceCapturedTree: Equatable {
    public let nodes: [SurfaceNodeRead]
    public let handles: [(String, Int)]
    public let geometry: SurfaceGeometry?
    public let complete: Bool
    public let truncated: Bool
    public let reasons: [String]
    public let adapterId: String

    public static func == (lhs: SurfaceCapturedTree, rhs: SurfaceCapturedTree) -> Bool {
        lhs.nodes == rhs.nodes &&
            lhs.handles.map(\.0) == rhs.handles.map(\.0) &&
            lhs.handles.map(\.1) == rhs.handles.map(\.1) &&
            lhs.geometry == rhs.geometry &&
            lhs.complete == rhs.complete &&
            lhs.truncated == rhs.truncated &&
            lhs.reasons == rhs.reasons &&
            lhs.adapterId == rhs.adapterId
    }
}

public enum SurfaceCaptureOutcome: Equatable {
    case success(SurfaceCapturedTree)
    case failure(SurfaceReadFailure)
}

/// Shared surface capture runner enforcing kernel gates before, during, and after adapter execution.
public enum SurfaceCaptureRunner {
    private enum ExtractionPayload {
        case custom([CustomSurfaceNode])
        case standard([WeightedSurfaceSample<AXNodeHandle>], bounds: [AXNodeHandle: (SurfaceBounds, Int64)])
    }

    public static func run(
        adapter: any AppAdapter,
        application: ApplicationIdentity,
        policy: CapturePolicy,
        scope: String,
        maxOutputNodes: Int,
        focus: AXNodeHandle?,
        budget: ReadBudget,
        clock: CollectorClock,
        backend: AXSurfaceBackend,
        isBrowserCandidate: Bool = false
    ) -> SurfaceCaptureOutcome {
        guard policy.enabled,
              ApplicationPolicy.allows(application.applicationId, policy: policy),
              BrowserGate.allows(application.applicationId, policy: policy, isBrowserCandidate: isBrowserCandidate) else {
            return .failure(.securityExcluded)
        }
        let clampedMaxNodes = min(96, max(1, maxOutputNodes))
        guard budget.hasExplorationHeadroom(nowMs: clock.monotonicMs) else {
            return .failure(.notStartedBudget)
        }
        if let preflightFailure = backend.verifyDesktopAndApplication() {
            return .failure(preflightFailure)
        }

        let context = SafeAXContext(
            application: application,
            policy: policy,
            spec: adapter.spec,
            scope: scope,
            maxOutputNodes: clampedMaxNodes,
            root: AXNodeHandle(index: 0),
            focus: focus,
            budget: budget,
            clock: clock,
            backend: backend,
            isBrowserCandidate: isBrowserCandidate
        )
        backend.bindSurfaceContext(context)
        defer {
            backend.bindSurfaceContext(nil)
            context.detachBackend()
        }

        if scope == "window",
           BrowserGate.shouldBlockPrivateWindows(applicationId: application.applicationId, spec: adapter.spec, isBrowserCandidate: isBrowserCandidate) {
            _ = context.inspectForTraversal(context.root)
            if let failure = context.abortFailure {
                return .failure(failure)
            }
        }
        context.promoteRegionRootIfApplicable()
        context.initialWindowRect = context.sampleWindowRect()
        if context.initialWindowRect == nil {
            context.noteExtraReason("geometry-unavailable")
        }
        if let failure = context.abortFailure {
            return .failure(failure)
        }

        let payload: ExtractionPayload
        let extractionComplete: Bool
        var reasons = Set<String>()

        if let custom = adapter.extractSurface(context: context) {
            if let failure = context.abortFailure { return .failure(failure) }
            guard !context.budget.textViolated,
                  validateCustomResult(custom, context: context, maxOutputNodes: clampedMaxNodes) else {
                return .failure(.boundaryUnverified)
            }
            payload = .custom(custom.nodes)
            extractionComplete = custom.complete
            reasons.formUnion(custom.missingReasons)
        } else {
            let limits = WeightedSurfaceTraversalLimits(
                maxOutputNodes: clampedMaxNodes,
                pageSize: adapter.spec.pageSize
            )
            var anchorPlan: SurfaceFocusAnchorPlan<AXNodeHandle>?
            var prepWork = 0
            var prepProbes = 0
            if scope == "window", let focusHandle = context.focus {
                let now = clock.monotonicMs
                let prepDuration = context.budget.explorationDeadlineMs == Int64.max
                    ? 160
                    : min(160, max(0, (context.budget.explorationDeadlineMs - now) / 3))
                let prepCalls = min(192, context.budget.remainingCalls / 4)
                if prepCalls >= 4, prepDuration > 0 {
                    let prep = context.withPreparationWindow(maxCalls: prepCalls, maxDurationMs: prepDuration) {
                        SurfaceFocusAnchors.collect(
                            root: context.root,
                            focus: focusHandle,
                            maxHops: SurfaceFocusAnchors.maximumHops,
                            maxWork: min(SurfaceFocusAnchors.maximumWork, limits.maxWork / 2),
                            maxProbes: min(SurfaceFocusAnchors.maximumProbes, limits.maxProbes / 4),
                            extraRolePolicies: adapter.spec.extraRolePolicies,
                            inspect: { handle in
                                let res = context.inspectForTraversal(handle)
                                if case .allowed(let meta) = res,
                                   handle != focusHandle,
                                   WeightedSurfaceTraversal.rolePolicy(
                                       for: meta.role,
                                       extraRolePolicies: adapter.spec.extraRolePolicies
                                   )?.readsText == true {
                                    return .pruned(.unsupportedRole)
                                }
                                return res
                            },
                            parent: { context.parent(of: $0) },
                            shouldContinue: { context.canContinue }
                        )
                    }
                    anchorPlan = prep.plan
                    prepWork = prep.work
                    prepProbes = prep.probes
                }
            }
            if let failure = context.abortFailure { return .failure(failure) }

            let windowViewport = context.initialWindowRect.flatMap { rect -> SurfaceBounds? in
                let bounds = SurfaceBounds(x: 0, y: 0, width: rect.width, height: rect.height)
                return bounds.hasPositiveArea ? bounds : nil
            }
            let walked = WeightedSurfaceTraversal.run(
                root: context.root,
                limits: limits,
                preferredRoles: adapter.spec.preferredRoles,
                ignoredRoles: adapter.spec.ignoredRoles,
                ignoredSubroles: adapter.spec.ignoredSubroles,
                collapseEmptyContainers: adapter.spec.collapseEmptyContainers,
                paneHeaderBand: adapter.spec.paneHeaderBand,
                chatPaneViewport: scope == "window" ? adapter.spec.chatPaneViewport : nil,
                extraRolePolicies: adapter.spec.extraRolePolicies,
                windowViewport: windowViewport,
                preparationWork: prepWork,
                preparationProbes: prepProbes,
                focusAnchors: anchorPlan,
                inspect: { context.inspectForTraversal($0) },
                children: { context.childrenForTraversal(of: $0, offset: $1, limit: $2) },
                text: { handle in
                    guard let info = context.inspectedNodes[handle],
                          let read = context.readText(of: handle) else { return nil }
                    let mappedRole = info.role == "AXStaticText" ? "text" : "editable"
                    return SurfaceNodeRead(
                        id: "sample-\(handle.index)",
                        role: mappedRole,
                        text: read.text,
                        observedAtMs: clock.unixMs
                    )
                },
                controlValue: { handle in
                    context.readControlValueForTraversal(of: handle)
                },
                shouldContinue: { context.canContinue },
                shouldContinueAfterWork: { !context.isAborted && !context.budget.textViolated && clock.monotonicMs < context.effectiveDeadlineMs }
            )
            if let failure = context.abortFailure { return .failure(failure) }
            guard !context.budget.textViolated else { return .failure(.boundaryUnverified) }

            let settledNodes = context.commitDeferredWindowDisplayText(for: walked.nodes)
            if let failure = context.abortFailure { return .failure(failure) }
            guard !context.budget.textViolated else { return .failure(.boundaryUnverified) }

            payload = .standard(settledNodes, bounds: context.sampledBounds)
            extractionComplete = walked.complete
            reasons.formUnion(walked.reasons.map(\.rawValue))
        }

        reasons.formUnion(context.extraReasons)
        if context.budget.remainingCalls == 0 { reasons.insert("tree-call-budget") }
        if clock.monotonicMs >= context.budget.explorationDeadlineMs { reasons.insert("tree-time-budget") }

        // Final kernel validation phase using reserved calls and time.
        context.beginFinalValidation()
        var geometry: SurfaceGeometry?
        if let initialRect = context.initialWindowRect, context.budget.remainingCalls >= 8 {
            let finalRect = context.sampleWindowRect()
            if let failure = context.abortFailure { return .failure(failure) }
            geometry = initialRect.geometry(ifUnchanged: finalRect, observedAtMs: clock.unixMs)
            if geometry == nil {
                reasons.insert(finalRect == nil ? "geometry-unavailable" : "geometry-window-moved")
            }
        }
        if let desktopFailure = backend.verifyDesktopAndApplication() {
            return .failure(desktopFailure)
        }
        if let boundaryFailure = backend.verifyFinalSurfaceBoundary() {
            return .failure(boundaryFailure)
        }
        guard clock.monotonicMs < context.budget.deadlineMs else {
            return .failure(.timeBudget)
        }

        let (nodes, handles) = materializeOutput(
            payload: payload,
            geometry: geometry,
            extraRolePolicies: adapter.spec.extraRolePolicies
        )
        let complete = extractionComplete && reasons.isEmpty
        if !complete { reasons.insert("bounded-ax-tree") }
        let orderedReasons = complete
            ? []
            : ["bounded-ax-tree"] + reasons.filter { $0 != "bounded-ax-tree" }.sorted().prefix(15)

        return .success(SurfaceCapturedTree(
            nodes: nodes,
            handles: handles,
            geometry: geometry,
            complete: complete,
            truncated: !complete,
            reasons: Array(orderedReasons),
            adapterId: adapter.spec.id
        ))
    }

    private static func materializeOutput(
        payload: ExtractionPayload,
        geometry: SurfaceGeometry?,
        extraRolePolicies: [String: WeightedSurfaceRolePolicy]
    ) -> (nodes: [SurfaceNodeRead], handles: [(String, Int)]) {
        switch payload {
        case .custom(let customNodes):
            let idsByHandle = Dictionary(uniqueKeysWithValues: customNodes.map { ($0.handle, "sample-\($0.handle.index)") })
            let nodes = customNodes.map { item -> SurfaceNodeRead in
                SurfaceNodeRead(
                    id: idsByHandle[item.handle]!,
                    parentId: item.parent.flatMap { idsByHandle[$0] },
                    role: item.role,
                    text: item.text,
                    observedAtMs: item.observedAtMs,
                    bounds: geometry == nil ? nil : item.bounds,
                    boundsObservedAtMs: geometry == nil ? nil : item.boundsObservedAtMs,
                    axRole: item.axRole,
                    focused: item.isFocused
                )
            }
            let handles = customNodes.map { (idsByHandle[$0.handle]!, $0.handle.index) }
            return (nodes, handles)

        case .standard(let samples, let sampledBounds):
            let idsByHandle = Dictionary(uniqueKeysWithValues: samples.map { ($0.handle, "sample-\($0.handle.index)") })
            let nodes = samples.map { sample -> SurfaceNodeRead in
                let boundsEntry = geometry == nil ? nil : sampledBounds[sample.handle]
                let nodeText = sample.textRead?.text ?? sample.metadata.displayText
                let wireRole: String
                if let textRead = sample.textRead {
                    wireRole = textRead.role
                } else if sample.metadata.role == "AXStaticText" || sample.metadata.role == "AXHeading" {
                    wireRole = "text"
                } else if sample.metadata.role == "AXComboBox" {
                    wireRole = "editable"
                } else if let rolePolicy = WeightedSurfaceTraversal.rolePolicy(
                    for: sample.metadata.role,
                    extraRolePolicies: extraRolePolicies
                ) {
                    if rolePolicy.readsText {
                        wireRole = "editable"
                    } else if rolePolicy.readsControlValue {
                        wireRole = "other"
                    } else {
                        wireRole = "container"
                    }
                } else {
                    wireRole = "container"
                }
                return SurfaceNodeRead(
                    id: idsByHandle[sample.handle]!,
                    parentId: sample.parent.flatMap { idsByHandle[$0] },
                    role: wireRole,
                    text: nodeText,
                    observedAtMs: sample.textRead?.observedAtMs ?? sample.metadata.observedAtMs,
                    bounds: boundsEntry?.0,
                    boundsObservedAtMs: boundsEntry?.1,
                    axRole: sample.metadata.role,
                    focused: sample.metadata.isFocused
                )
            }
            let handles = samples.map { (idsByHandle[$0.handle]!, $0.handle.index) }
            return (nodes, handles)
        }
    }

    private static func validateCustomResult(_ result: CustomSurfaceResult, context: SafeAXContext, maxOutputNodes: Int) -> Bool {
        guard result.nodes.count <= maxOutputNodes, result.nodes.count <= 96 else { return false }
        let validRoles: Set<String> = ["text", "editable", "container", "terminal", "other"]
        var byHandle: [AXNodeHandle: CustomSurfaceNode] = [:]
        var focusCount = 0
        for node in result.nodes {
            guard validRoles.contains(node.role),
                  context.inspectedNodes[node.handle] != nil,
                  byHandle[node.handle] == nil else {
                return false
            }
            if node.isFocused { focusCount += 1 }
            byHandle[node.handle] = node
        }
        guard focusCount <= 1 else { return false }
        for node in result.nodes {
            var seen: Set<AXNodeHandle> = [node.handle]
            var current = node.parent
            while let parent = current {
                guard seen.insert(parent).inserted, let ancestor = byHandle[parent] else {
                    return false
                }
                current = ancestor.parent
            }
        }
        return true
    }
}
