/// Exploration reason codes for bounded surface tree traversal.
public enum WeightedSurfaceTraversalReason: String, CaseIterable, Equatable, Sendable {
    case workBudget = "weighted-work-budget"
    case probeBudget = "tree-probe-budget"
    case pendingBudget = "tree-pending-budget"
    case outputBudget = "tree-output-budget"
    case depthBudget = "tree-depth-budget"
    case timeBudget = "tree-time-budget"
    case providerRefused = "tree-provider-refused"
    case invalidChildCount = "tree-child-count-invalid"
    case inconsistentChildren = "tree-children-inconsistent"
    case repeatedNode = "tree-cycle-or-shared-node"
    case unsupportedRole = "tree-role-unsupported"
    case securityPruned = "tree-security-pruned"
    case anchorParentUnconfirmed = "tree-anchor-parent-unconfirmed"
    case viewportClipped = "tree-viewport-clipped"
}

public enum WeightedSurfaceRolePolicy: Equatable, Sendable {
    case text
    case control
    case wrapper
    case semantic
    case composite

    public var readsText: Bool { self == .text }
    public var readsControlValue: Bool { self == .control }

    public func inspectionCost(childCount: Int) -> Int {
        switch self {
        case .text: return 2
        case .control: return childCount <= 1 ? 2 : 3
        case .wrapper: return childCount <= 1 ? 1 : 3
        case .semantic: return childCount <= 1 ? 2 : 3
        case .composite: return 4
        }
    }
}

/// Returns true when `text` contains at least one non-whitespace scalar and every
/// non-whitespace scalar falls in a Unicode Private Use Area (e.g. Codicon icon glyphs).
public func isPrivateUseOnlyText(_ text: String) -> Bool {
    var hasNonWhitespace = false
    for scalar in text.unicodeScalars {
        if scalar.properties.isWhitespace { continue }
        hasNonWhitespace = true
        let value = scalar.value
        let isPrivateUse = (0xE000...0xF8FF).contains(value)
            || (0xF0000...0xFFFFD).contains(value)
            || (0x100000...0x10FFFD).contains(value)
        if !isPrivateUse { return false }
    }
    return hasNonWhitespace
}

public struct WeightedSurfaceMetadata: Equatable {
    public let role: String
    public let subrole: String?
    public let childCount: Int
    public let isFocused: Bool
    public let observedAtMs: Int64
    public let isEnabled: Bool?
    public let displayText: String?
    public let bounds: SurfaceBounds?

    public init(
        role: String,
        childCount: Int,
        isFocused: Bool = false,
        observedAtMs: Int64 = 0,
        isEnabled: Bool? = nil,
        displayText: String? = nil,
        bounds: SurfaceBounds? = nil,
        subrole: String? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.childCount = childCount
        self.isFocused = isFocused
        self.observedAtMs = observedAtMs
        self.isEnabled = isEnabled
        self.displayText = displayText
        self.bounds = bounds
    }
}

public enum WeightedSurfaceInspection {
    case allowed(WeightedSurfaceMetadata)
    case pruned(WeightedSurfaceTraversalReason)
}

public enum WeightedSurfaceChildrenRead<Handle: Hashable> {
    case values([Handle])
    case unavailable(WeightedSurfaceTraversalReason)
}

public enum WeightedSurfaceControlRead: Equatable {
    case value(SurfaceNodeRead)
    case unavailable
    case pruned(WeightedSurfaceTraversalReason)
}

public struct WeightedSurfaceTraversalLimits: Equatable {
    public let maxOutputNodes: Int
    public let maxWork: Int
    public let maxProbes: Int
    public let maxPending: Int
    public let maxDepth: Int
    public let pageSize: Int
    public let maxPriorityBurst: Int

    public init(
        maxOutputNodes: Int = 48,
        maxWork: Int? = nil,
        maxProbes: Int? = nil,
        maxPending: Int = 192,
        maxDepth: Int = 64,
        pageSize: Int = 4,
        maxPriorityBurst: Int = 4
    ) {
        let output = min(96, max(0, maxOutputNodes))
        self.maxOutputNodes = output
        self.maxWork = min(384, max(0, maxWork ?? output * 8))
        self.maxProbes = min(384, max(0, maxProbes ?? output * 6))
        self.maxPending = min(192, max(0, maxPending))
        self.maxDepth = min(64, max(0, maxDepth))
        self.pageSize = min(64, max(1, pageSize))
        self.maxPriorityBurst = min(4, max(1, maxPriorityBurst))
    }
}

public struct WeightedSurfaceSample<Handle: Hashable> {
    public let handle: Handle
    public let parent: Handle?
    public let metadata: WeightedSurfaceMetadata
    public let textRead: SurfaceNodeRead?
}

public struct WeightedSurfaceTraversalCounters: Equatable {
    public fileprivate(set) var work = 0
    public fileprivate(set) var probes = 0
    public fileprivate(set) var textReads = 0
    public fileprivate(set) var controlValueReads = 0
    public fileprivate(set) var viewportClipped = 0
    public fileprivate(set) var childPages = 0
    public fileprivate(set) var peakPending = 0
    public fileprivate(set) var sampledNodes = 0
    public fileprivate(set) var maxDepth = 0
    public fileprivate(set) var maxFanout = 0
    public fileprivate(set) var inspectedChildren = 0

    public init() {}
}

public struct WeightedSurfaceTraversalResult<Handle: Hashable> {
    public let nodes: [WeightedSurfaceSample<Handle>]
    public let reasons: [WeightedSurfaceTraversalReason]
    public let complete: Bool
    public let counters: WeightedSurfaceTraversalCounters
}

public enum SurfaceTextCoverage {
    public static func priority(depth: Int, context: Bool, compositeAncestors: Int, fallback: Int) -> Int {
        guard context else { return fallback }
        return 8_000 + min(64, max(0, depth)) * 30 + fallback / 10 - min(64, max(0, compositeAncestors)) * 500
    }

    public static func outputRank(
        _ value: String?,
        focused: Bool,
        header: Bool = false,
        policy: WeightedSurfaceRolePolicy? = nil
    ) -> Int {
        if focused { return 0 }
        if value?.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) == true {
            if header { return 1 }
            // Value-bearing controls, text leaves, and semantic readouts outrank
            // container wrappers (e.g. AXWindow title/document) and static chrome buttons.
            return (policy == .composite || policy == .wrapper) ? 3 : 2
        }
        return value == nil ? 5 : 4
    }
}

/// Alternates child pages from tail and head without requesting the full children array.
public struct SurfaceChildFrontier {
    private var lower = 0
    private var upper: Int
    private var tail: Bool

    public init(count: Int, headFirst: Bool = false) {
        upper = min(1_000_000, max(0, count))
        tail = !headFirst
    }

    public var remaining: Int { upper - lower }

    public mutating func next(maxCount: Int) -> (offset: Int, count: Int, reverse: Bool)? {
        let count = min(remaining, min(64, max(0, maxCount)))
        guard count > 0 else { return nil }
        let reverse = tail
        let offset: Int
        if tail {
            upper -= count
            offset = upper
        } else {
            offset = lower
            lower += count
        }
        tail.toggle()
        return (offset, count, reverse)
    }
}

private enum WeightedSurfaceWork<Handle: Hashable> {
    case inspect(Handle, parent: Handle?, depth: Int, headerCandidate: Bool = false)
    case text(Int)
    case controlValue(Int)
    case children(Int, offset: Int)
}

private struct WeightedSurfaceJob<Handle: Hashable> {
    let work: WeightedSurfaceWork<Handle>
    let priority: Int
}

private struct PaneHeaderBand {
    let parentIndex: Int
    let minY: Double
    let maxY: Double
    let maxDepth: Int
    let maxProbes: Int
    let maxTextHits: Int
    var probesUsed = 0
    var textHits = 0

    func contains(_ bounds: SurfaceBounds?) -> Bool {
        guard let bounds, bounds.width > 0, bounds.height > 0 else { return false }
        return bounds.y >= minY && (bounds.y + bounds.height) <= maxY
    }

    var active: Bool {
        probesUsed < maxProbes && textHits < maxTextHits
    }
}

private struct WeightedSurfaceObservation<Handle: Hashable> {
    let handle: Handle
    var parent: Handle?
    let metadata: WeightedSurfaceMetadata
    let depth: Int
    let focusContext: Int
    let compositeAncestors: Int
    let inHeaderBand: Bool
    var countedHeaderTextHit: Bool = false
    var securityPruned: Bool = false
    var textRead: SurfaceNodeRead?
}

public enum WeightedSurfaceTraversal {
    private static let forbiddenExtraRoles: Set<String> = [
        "axsecuretextfield",
        "axpasswordfield",
        "axprotectedcontent",
        "axapplication",
        "axsystemwide",
        "axmenubar",
        "axmenubaritem",
        "axmenu",
        "axmenuitem",
    ]

    public static func isForbiddenExtraRole(_ role: String) -> Bool {
        let normalized = role.lowercased()
        return normalized.isEmpty
            || forbiddenExtraRoles.contains(normalized)
            || normalized.contains("password")
            || normalized.contains("secure")
            || normalized.contains("protected")
    }

    /// Scrollable / virtualized list containers whose positive bounds clip offscreen descendants.
    public static let scrollableContainerRoles: Set<String> = [
        "AXScrollArea",
        "AXList",
        "AXTable",
        "AXOutline",
    ]

    public static func rolePolicy(for role: String) -> WeightedSurfaceRolePolicy? {
        switch role {
        case "AXTextField", "AXTextArea", "AXStaticText":
            return .text
        case "AXSlider", "AXValueIndicator", "AXPopUpButton", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXIncrementor":
            return .control
        case "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXSheet", "AXLayoutArea":
            return .wrapper
        case "AXWebArea", "AXDocument", "AXList", "AXTable", "AXColumn", "AXRow", "AXCell", "AXOutline", "AXHeading":
            return .semantic
        case "AXButton", "AXToolbar", "AXLink", "AXTabGroup", "AXTabButton", "AXRadioGroup":
            return .composite
        default:
            return nil
        }
    }

    /// Resolves built-in role policies first, then optional non-text adapter
    /// extensions. Adapters can never override built-in roles, grant `.text` or `.control`,
    /// or allow password/protected/secure roles.
    public static func rolePolicy(
        for role: String,
        extraRolePolicies: [String: WeightedSurfaceRolePolicy]
    ) -> WeightedSurfaceRolePolicy? {
        if let builtIn = rolePolicy(for: role) { return builtIn }
        guard !extraRolePolicies.isEmpty,
              !isForbiddenExtraRole(role),
              let extra = extraRolePolicies[role],
              extra != .text,
              extra != .control else {
            return nil
        }
        return extra
    }

    static func run<Handle: Hashable>(
        root: Handle,
        limits: WeightedSurfaceTraversalLimits = .init(),
        preferredRoles: Set<String> = [],
        ignoredRoles: Set<String> = [],
        ignoredSubroles: Set<String> = [],
        collapseEmptyContainers: Bool = false,
        paneHeaderBand: PaneHeaderBandPolicy? = nil,
        chatPaneViewport: ChatPaneViewportPolicy? = nil,
        extraRolePolicies: [String: WeightedSurfaceRolePolicy] = [:],
        windowViewport: SurfaceBounds? = nil,
        preparationWork: Int = 0,
        preparationProbes: Int = 0,
        focusAnchors: SurfaceFocusAnchorPlan<Handle>? = nil,
        inspect: (Handle) -> WeightedSurfaceInspection,
        children: (Handle, Int, Int) -> WeightedSurfaceChildrenRead<Handle>,
        text: (Handle) -> SurfaceNodeRead?,
        controlValue: ((Handle) -> WeightedSurfaceControlRead)? = nil,
        shouldContinue: () -> Bool = { true },
        shouldContinueAfterWork: (() -> Bool)? = nil
    ) -> WeightedSurfaceTraversalResult<Handle> {
        if preparationWork < 0 || preparationProbes < 0 {
            var counters = WeightedSurfaceTraversalCounters()
            counters.work = min(limits.maxWork, max(0, preparationWork))
            counters.probes = min(limits.maxProbes, max(0, preparationProbes))
            return WeightedSurfaceTraversalResult(
                nodes: [],
                reasons: [.providerRefused],
                complete: false,
                counters: counters
            )
        }
        var session = TraversalSession(
            root: root,
            limits: limits,
            preferredRoles: preferredRoles,
            ignoredRoles: ignoredRoles,
            ignoredSubroles: ignoredSubroles,
            collapseEmptyContainers: collapseEmptyContainers,
            paneHeaderBandPolicy: paneHeaderBand,
            chatPaneViewportPolicy: chatPaneViewport,
            extraRolePolicies: extraRolePolicies,
            windowViewport: windowViewport.flatMap { $0.hasPositiveArea ? $0 : nil },
            hasControlValueReader: controlValue != nil,
            preparationWork: preparationWork,
            preparationProbes: preparationProbes,
            focusAnchors: focusAnchors
        )
        session.seedAnchors()
        session.stepWorkQueue(
            inspect: inspect,
            children: children,
            text: text,
            controlValue: controlValue,
            shouldContinue: shouldContinue,
            acceptsCompletedWork: { shouldContinueAfterWork?() ?? shouldContinue() }
        )
        return session.selectAndPruneOutput()
    }
}

/// Stateful per-run driver splitting bounded traversal into three explicit stages:
/// `seedAnchors` -> `stepWorkQueue` -> `selectAndPruneOutput`.
private struct TraversalSession<Handle: Hashable> {
    let root: Handle
    let limits: WeightedSurfaceTraversalLimits
    let preferredRoles: Set<String>
    let ignoredRoles: Set<String>
    let ignoredSubroles: Set<String>
    let collapseEmptyContainers: Bool
    let paneHeaderBandPolicy: PaneHeaderBandPolicy?
    let chatPaneViewportPolicy: ChatPaneViewportPolicy?
    let extraRolePolicies: [String: WeightedSurfaceRolePolicy]
    let hasControlValueReader: Bool
    let anchors: SurfaceFocusAnchorPlan<Handle>?
    let contentFirst: Bool

    var reasons: [WeightedSurfaceTraversalReason] = []
    var counters = WeightedSurfaceTraversalCounters()
    var queue: [WeightedSurfaceJob<Handle>] = []
    var discovered: Set<Handle> = []
    var observations: [WeightedSurfaceObservation<Handle>] = []
    var priorityBurst = 0
    var observationsByHandle: [Handle: Int] = [:]
    var seeded = Set<Handle>()
    var confirmedSeedParents = Set<Handle>()
    var compositeDepth: [Handle: Int] = [:]
    var contexts: [Handle: Int] = [:]
    var frontiers: [Int: SurfaceChildFrontier] = [:]
    var headerBand: PaneHeaderBand?
    var windowViewport: SurfaceBounds?
    var clipViewports: [Handle: SurfaceBounds] = [:]
    var lockedChatColumn: (minX: Double, maxX: Double)?

    init(
        root: Handle,
        limits: WeightedSurfaceTraversalLimits,
        preferredRoles: Set<String>,
        ignoredRoles: Set<String>,
        ignoredSubroles: Set<String>,
        collapseEmptyContainers: Bool,
        paneHeaderBandPolicy: PaneHeaderBandPolicy?,
        chatPaneViewportPolicy: ChatPaneViewportPolicy?,
        extraRolePolicies: [String: WeightedSurfaceRolePolicy],
        windowViewport: SurfaceBounds?,
        hasControlValueReader: Bool,
        preparationWork: Int,
        preparationProbes: Int,
        focusAnchors: SurfaceFocusAnchorPlan<Handle>?
    ) {
        self.root = root
        self.limits = limits
        self.preferredRoles = preferredRoles
        self.ignoredRoles = ignoredRoles
        self.ignoredSubroles = ignoredSubroles
        self.collapseEmptyContainers = collapseEmptyContainers
        self.paneHeaderBandPolicy = paneHeaderBandPolicy
        self.chatPaneViewportPolicy = chatPaneViewportPolicy
        self.extraRolePolicies = extraRolePolicies
        self.windowViewport = windowViewport
        self.hasControlValueReader = hasControlValueReader
        self.anchors = focusAnchors.flatMap { plan in
            plan.root == root && plan.nodes.first?.handle == root && plan.nodes.last?.handle == plan.focus &&
                plan.nodes.count <= limits.maxDepth + 1 && plan.nodes.count <= limits.maxPending &&
                plan.work <= limits.maxWork && plan.probes <= limits.maxProbes &&
                plan.work == preparationWork && plan.probes == preparationProbes ? plan : nil
        }
        self.contentFirst = self.anchors != nil
        self.counters.work = min(limits.maxWork, max(0, preparationWork))
        self.counters.probes = min(limits.maxProbes, max(0, preparationProbes))
        if preparationWork > limits.maxWork { note(.workBudget) }
        if preparationProbes > limits.maxProbes { note(.probeBudget) }
    }

    // MARK: - Stage 1: Anchor Seeding

    mutating func seedAnchors() {
        if limits.maxOutputNodes == 0 {
            note(.outputBudget)
            return
        }
        guard let anchors else {
            if enqueue(.inspect(root, parent: nil, depth: 0), priority: 30) {
                discovered.insert(root)
            }
            return
        }
        for (depth, anchor) in anchors.nodes.enumerated() {
            if depth == 0,
               windowViewport == nil,
               anchor.metadata.role == "AXWindow",
               let bounds = anchor.metadata.bounds,
               bounds.hasPositiveArea {
                windowViewport = bounds
            }
            maybeLockChatColumn(role: anchor.metadata.role, bounds: anchor.metadata.bounds)
            let index = observations.count
            let observation = WeightedSurfaceObservation(
                handle: anchor.handle,
                parent: nil,
                metadata: anchor.metadata,
                depth: depth,
                focusContext: anchors.nodes.count,
                compositeAncestors: 0,
                inHeaderBand: false
            )
            observations.append(observation)
            observationsByHandle[anchor.handle] = index
            seeded.insert(anchor.handle)
            discovered.insert(anchor.handle)
            counters.maxDepth = max(counters.maxDepth, depth)
            counters.maxFanout = max(counters.maxFanout, anchor.metadata.childCount)
            counters.inspectedChildren += anchor.metadata.childCount
            if depth + 1 < anchors.nodes.count,
               let nextViewport = childClipViewport(for: observation) {
                clipViewports[anchors.nodes[depth + 1].handle] = nextViewport
            }
        }
        if let policy = paneHeaderBandPolicy {
            detectPaneHeaderBand(using: policy)
        }
        counters.sampledNodes = observations.count
        for index in observations.indices.reversed() {
            let observation = observations[index]
            let policy = resolveRolePolicy(for: observation.metadata.role)
            if policy?.readsText == true {
                _ = enqueue(.text(index), priority: observation.metadata.isFocused ? 13_000 : 12_000)
                if observation.metadata.childCount > 0 { note(.inconsistentChildren) }
            } else {
                if policy?.readsControlValue == true, hasControlValueReader {
                    _ = enqueue(.controlValue(index), priority: observation.metadata.isFocused ? 13_000 : 11_800)
                }
                if observation.metadata.childCount > 0 {
                    if observation.depth == limits.maxDepth {
                        note(.depthBudget)
                    } else {
                        let priority = headerBand?.parentIndex == index ? 11_600 : childPagePriority(observation)
                        _ = enqueue(.children(index, offset: 0), priority: priority)
                    }
                }
            }
        }
    }

    private mutating func detectPaneHeaderBand(using policy: PaneHeaderBandPolicy) {
        guard observations.count >= 2 else { return }
        for childIndex in stride(from: observations.count - 1, through: 1, by: -1) {
            let parentIndex = childIndex - 1
            let parent = observations[parentIndex]
            let child = observations[childIndex]
            guard parent.metadata.childCount >= 2,
                  let parentBounds = parent.metadata.bounds,
                  let childBounds = child.metadata.bounds,
                  childBounds.height >= policy.minContentHeight else { continue }
            let headerHeight = childBounds.y - parentBounds.y
            if headerHeight >= policy.minHeaderHeight && headerHeight <= policy.maxHeaderHeight {
                headerBand = PaneHeaderBand(
                    parentIndex: parentIndex,
                    minY: parentBounds.y - policy.topTolerance,
                    maxY: childBounds.y + policy.bottomTolerance,
                    maxDepth: parent.depth + policy.maxRelativeDepth,
                    maxProbes: policy.maxProbes,
                    maxTextHits: policy.maxTextHits
                )
                break
            }
        }
    }

    // MARK: - Stage 2: Priority Work Queue

    mutating func stepWorkQueue(
        inspect: (Handle) -> WeightedSurfaceInspection,
        children: (Handle, Int, Int) -> WeightedSurfaceChildrenRead<Handle>,
        text: (Handle) -> SurfaceNodeRead?,
        controlValue: ((Handle) -> WeightedSurfaceControlRead)?,
        shouldContinue: () -> Bool,
        acceptsCompletedWork: () -> Bool
    ) {
        while !queue.isEmpty {
            guard shouldContinue() else { note(.timeBudget); break }
            let job = dequeueNextJob()
            switch job.work {
            case let .inspect(handle, parent, depth, headerCandidate):
                stepInspect(
                    handle: handle,
                    parent: parent,
                    depth: depth,
                    headerCandidate: headerCandidate,
                    inspect: inspect,
                    acceptsCompletedWork: acceptsCompletedWork
                )
            case let .text(index):
                stepText(index: index, text: text, acceptsCompletedWork: acceptsCompletedWork)
            case let .controlValue(index):
                if let controlValue {
                    stepControlValue(index: index, controlValue: controlValue, acceptsCompletedWork: acceptsCompletedWork)
                }
            case let .children(index, offset):
                stepChildren(index: index, offset: offset, children: children, acceptsCompletedWork: acceptsCompletedWork)
            }
        }
        if let anchors, anchors.nodes.dropFirst().contains(where: { !confirmedSeedParents.contains($0.handle) }) {
            note(.anchorParentUnconfirmed)
        }
    }

    private mutating func dequeueNextJob() -> WeightedSurfaceJob<Handle> {
        var selected = 0
        if priorityBurst < limits.maxPriorityBurst {
            var selectedPriority = effectivePriority(queue[0])
            for index in queue.indices.dropFirst() {
                let candidatePriority = effectivePriority(queue[index])
                if candidatePriority > selectedPriority {
                    selected = index
                    selectedPriority = candidatePriority
                }
            }
        }
        priorityBurst = selected == 0 ? 0 : priorityBurst + 1
        return queue.remove(at: selected)
    }

    private mutating func stepInspect(
        handle: Handle,
        parent: Handle?,
        depth: Int,
        headerCandidate: Bool,
        inspect: (Handle) -> WeightedSurfaceInspection,
        acceptsCompletedWork: () -> Bool
    ) {
        guard !hasSecurityPrunedAncestor(parent) else { return }
        guard depth <= limits.maxDepth else { note(.depthBudget); return }
        guard counters.probes < limits.maxProbes else { note(.probeBudget); return }
        guard spend(1) else { return }
        counters.probes += 1
        let inspection = inspect(handle)
        if case .pruned(.securityPruned) = inspection {
            note(.securityPruned)
            if !acceptsCompletedWork() { note(.timeBudget) }
            return
        }
        guard acceptsCompletedWork() else { note(.timeBudget); return }
        let metadata: WeightedSurfaceMetadata
        switch inspection {
        case let .pruned(reason): note(reason); return
        case let .allowed(value): metadata = value
        }
        if depth == 0,
           windowViewport == nil,
           metadata.role == "AXWindow",
           let bounds = metadata.bounds,
           bounds.hasPositiveArea {
            windowViewport = bounds
        }
        if depth > 0, !metadata.isFocused,
           ignoredRoles.contains(metadata.role)
            || (metadata.subrole.map { ignoredSubroles.contains($0) } ?? false) {
            note(.unsupportedRole)
            return
        }
        guard let policy = resolveRolePolicy(for: metadata.role) else { note(.unsupportedRole); return }
        guard (0...1_000_000).contains(metadata.childCount) else { note(.invalidChildCount); return }
        // Viewport clipping inside scrollable/list containers: fail-open when either viewport
        // or child bounds is unavailable, or for zero-area non-empty wrapper containers (common
        // for CSS positioning anchors / React portals in Electron/Web). Never clip focused or
        // seeded focus-anchor nodes.
        if depth > 0,
           !metadata.isFocused,
           !seeded.contains(handle),
           let viewport = clipViewports[handle],
           let childBounds = metadata.bounds,
           (childBounds.hasPositiveArea || policy != .wrapper || metadata.childCount == 0),
           !childBounds.intersects(viewport) {
            counters.viewportClipped += 1
            note(.viewportClipped)
            return
        }
        if isPrunedByChatPanePolicy(handle: handle, depth: depth, metadata: metadata, rolePolicy: policy) {
            counters.viewportClipped += 1
            note(.viewportClipped)
            return
        }
        maybeLockChatColumn(role: metadata.role, bounds: metadata.bounds)
        let insideHeader: Bool
        if headerCandidate,
           let band = headerBand,
           band.active,
           depth <= band.maxDepth,
           metadata.role != "AXToolbar",
           band.contains(metadata.bounds) {
            headerBand?.probesUsed += 1
            insideHeader = true
        } else {
            insideHeader = false
        }
        if depth > 0, !metadata.isFocused, metadata.isEnabled == false, metadata.childCount == 0,
           !policy.readsText, !policy.readsControlValue, metadata.displayText?.isEmpty != false {
            return
        }
        guard spend(policy.inspectionCost(childCount: metadata.childCount) - 1) else { return }
        var countedHeaderHit = false
        if insideHeader,
           let displayText = metadata.displayText,
           !isPrivateUseOnlyText(displayText),
           displayText.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) {
            headerBand?.textHits += 1
            countedHeaderHit = true
        }
        let index = observations.count
        observations.append(WeightedSurfaceObservation(
            handle: handle,
            parent: parent,
            metadata: metadata,
            depth: depth,
            focusContext: contexts[handle] ?? 0,
            compositeAncestors: compositeDepth[handle] ?? 0,
            inHeaderBand: insideHeader,
            countedHeaderTextHit: countedHeaderHit
        ))
        observationsByHandle[handle] = index
        counters.sampledNodes = observations.count
        counters.maxDepth = max(counters.maxDepth, depth)
        counters.maxFanout = max(counters.maxFanout, metadata.childCount)
        counters.inspectedChildren += metadata.childCount
        if policy.readsText {
            let boost = roleBoost(metadata.role)
            let textPriority: Int
            if insideHeader {
                textPriority = 12_500
            } else {
                textPriority = (contentFirst ? (metadata.isFocused ? 13_000 : 12_000) : (metadata.isFocused ? 130 : 120)) + boost
            }
            _ = enqueue(.text(index), priority: textPriority)
            if metadata.childCount > 0 { note(.inconsistentChildren) }
        }
        if policy.readsControlValue, hasControlValueReader {
            let boost = roleBoost(metadata.role)
            let controlPriority: Int
            if insideHeader {
                controlPriority = 12_400
            } else {
                controlPriority = (contentFirst ? (metadata.isFocused ? 13_000 : 11_800) : (metadata.isFocused ? 130 : 118)) + boost
            }
            _ = enqueue(.controlValue(index), priority: controlPriority)
        }
        if !policy.readsText && metadata.childCount > 0 {
            if depth == limits.maxDepth {
                note(.depthBudget)
            } else {
                let childrenPriority: Int
                if insideHeader, let band = headerBand, band.active, depth < band.maxDepth {
                    childrenPriority = 11_000 + min(48, depth) * 10 + 5
                } else {
                    childrenPriority = childPagePriority(observations[index])
                }
                _ = enqueue(.children(index, offset: 0), priority: childrenPriority)
            }
        }
    }

    private mutating func stepText(
        index: Int,
        text: (Handle) -> SurfaceNodeRead?,
        acceptsCompletedWork: () -> Bool
    ) {
        guard !isSecurityPrunedOrDescendant(index) else { return }
        guard spend(2) else { return }
        counters.textReads += 1
        let value = text(observations[index].handle)
        guard acceptsCompletedWork() else { note(.timeBudget); return }
        guard let value, value.text != nil else { note(.providerRefused); return }
        observations[index].textRead = value
        if observations[index].inHeaderBand,
           !observations[index].countedHeaderTextHit,
           let readText = value.text,
           !isPrivateUseOnlyText(readText),
           readText.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) {
            headerBand?.textHits += 1
            observations[index].countedHeaderTextHit = true
        }
    }

    private mutating func stepControlValue(
        index: Int,
        controlValue: (Handle) -> WeightedSurfaceControlRead,
        acceptsCompletedWork: () -> Bool
    ) {
        guard !isSecurityPrunedOrDescendant(index) else { return }
        guard spend(1) else { return }
        counters.controlValueReads += 1
        let outcome = controlValue(observations[index].handle)
        if case .pruned(.securityPruned) = outcome {
            note(.securityPruned)
            observations[index].securityPruned = true
            observations[index].textRead = nil
            if !acceptsCompletedWork() { note(.timeBudget) }
            return
        }
        guard acceptsCompletedWork() else { note(.timeBudget); return }
        switch outcome {
        case .value(let value):
            guard value.text != nil else { return }
            observations[index].textRead = value
            if observations[index].inHeaderBand,
               !observations[index].countedHeaderTextHit,
               let readText = value.text,
               !isPrivateUseOnlyText(readText),
               readText.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) {
                headerBand?.textHits += 1
                observations[index].countedHeaderTextHit = true
            }
        case .unavailable:
            // Harmless absence (e.g. AXErrorNoValue or strict AXComboBox policy)
            // must not poison coverage as providerRefused; retain any metadata displayText fallback.
            return
        case .pruned(let reason):
            note(reason)
            if reason == .securityPruned {
                observations[index].securityPruned = true
                observations[index].textRead = nil
            }
        }
    }

    private mutating func stepChildren(
        index: Int,
        offset: Int,
        children: (Handle, Int, Int) -> WeightedSurfaceChildrenRead<Handle>,
        acceptsCompletedWork: () -> Bool
    ) {
        guard !isSecurityPrunedOrDescendant(index) else { return }
        guard counters.probes < limits.maxProbes else { note(.probeBudget); return }
        let observation = observations[index]
        let remaining = observation.metadata.childCount - offset
        guard remaining > 0 else { note(.inconsistentChildren); return }
        let capacity = limits.maxPending - queue.count
        guard capacity > 0 else { note(.pendingBudget); return }
        let slots = capacity > 1 && remaining > 1 ? capacity - 1 : capacity
        let count = min(limits.pageSize, min(remaining, slots))
        var requestOffset = offset
        var requestCount = count
        var reversePage = false
        let headFirstFrontier = observation.inHeaderBand || headerBand?.parentIndex == index
        if contentFirst {
            var frontier = frontiers[index] ?? SurfaceChildFrontier(count: observation.metadata.childCount, headFirst: headFirstFrontier)
            guard let page = frontier.next(maxCount: count) else { note(.inconsistentChildren); return }
            frontiers[index] = frontier
            requestOffset = page.offset
            requestCount = page.count
            reversePage = page.reverse
        }
        guard spend(1) else { return }
        counters.childPages += 1
        let page = children(observation.handle, requestOffset, requestCount)
        guard acceptsCompletedWork() else { note(.timeBudget); return }
        let handles: [Handle]
        switch page {
        case let .unavailable(reason): note(reason); return
        case let .values(values): handles = values
        }
        guard handles.count <= requestCount else { note(.inconsistentChildren); return }
        if handles.count != requestCount { note(.inconsistentChildren) }
        let orderedHandles = reversePage ? Array(handles.reversed()) : handles
        let emitHeaderCandidate: Bool
        if let band = headerBand, band.active {
            emitHeaderCandidate = (band.parentIndex == index && offset == 0)
                || (observation.inHeaderBand && observation.depth < band.maxDepth)
        } else {
            emitHeaderCandidate = false
        }
        let childViewport = childClipViewport(for: observation)
        for (childPos, handle) in orderedHandles.enumerated() {
            if discovered.contains(handle) {
                if seeded.contains(handle), let seededIndex = observationsByHandle[handle],
                   let anchors, seededIndex > 0, anchors.nodes[seededIndex - 1].handle == observation.handle,
                   !confirmedSeedParents.contains(handle) {
                    observations[seededIndex].parent = observation.handle
                    confirmedSeedParents.insert(handle)
                } else {
                    note(.repeatedNode)
                }
                continue
            }
            let context = observation.focusContext
            let compositeAncestors = observation.compositeAncestors + (resolveRolePolicy(for: observation.metadata.role) == .composite ? 1 : 0)
            let priority: Int
            if emitHeaderCandidate {
                priority = 11_000 + min(48, observation.depth + 1) * 10 - min(9, childPos)
            } else if contentFirst {
                priority = SurfaceTextCoverage.priority(depth: observation.depth + 1, context: context > 0, compositeAncestors: compositeAncestors, fallback: pagePriority(observation.metadata))
            } else {
                priority = contextPriority(context, fallback: pagePriority(observation.metadata))
            }
            if enqueue(.inspect(handle, parent: observation.handle, depth: observation.depth + 1, headerCandidate: emitHeaderCandidate), priority: priority) {
                discovered.insert(handle)
                contexts[handle] = context
                compositeDepth[handle] = compositeAncestors
                if let childViewport {
                    clipViewports[handle] = childViewport
                }
            }
        }
        let nextOffset = offset + handles.count
        let hasRemaining = contentFirst ? (frontiers[index]?.remaining ?? 0) > 0 : nextOffset < observation.metadata.childCount
        if handles.count == requestCount, hasRemaining {
            _ = enqueue(.children(index, offset: nextOffset), priority: childPagePriority(observation, continuation: true))
        }
    }

    // MARK: - Stage 3: Output Selection and Pruning

    mutating func selectAndPruneOutput() -> WeightedSurfaceTraversalResult<Handle> {
        var chatPanePrunedIndices: Set<Int> = []
        if chatPaneViewportPolicy != nil {
            // Never prune a focused node or any ancestor of a focused node in Stage 3.
            var focusProtected: Set<Int> = []
            for idx in observations.indices where observations[idx].metadata.isFocused {
                var current: Int? = idx
                var remaining = observations.count
                while let cur = current, remaining > 0 {
                    if !focusProtected.insert(cur).inserted { break }
                    if let parent = observations[cur].parent {
                        current = observationsByHandle[parent]
                    } else if let anchors, cur > 0, cur < anchors.nodes.count {
                        current = cur - 1
                    } else {
                        current = nil
                    }
                    remaining -= 1
                }
            }
            var directlyPruned: Set<Int> = []
            for idx in observations.indices {
                guard !focusProtected.contains(idx), !isSecurityPrunedOrDescendant(idx) else { continue }
                let obs = observations[idx]
                if isPrunedByChatPanePolicy(
                    handle: obs.handle,
                    depth: obs.depth,
                    metadata: obs.metadata,
                    rolePolicy: resolveRolePolicy(for: obs.metadata.role)
                ) {
                    directlyPruned.insert(idx)
                }
            }
            if !directlyPruned.isEmpty {
                for idx in observations.indices {
                    guard !focusProtected.contains(idx),
                          !isSecurityPrunedOrDescendant(idx),
                          !seeded.contains(observations[idx].handle),
                          observations[idx].depth > 0 else {
                        continue
                    }
                    if directlyPruned.contains(idx) {
                        chatPanePrunedIndices.insert(idx)
                        continue
                    }
                    var parentHandle = observations[idx].parent
                    var remaining = observations.count
                    while let p = parentHandle, let pIdx = observationsByHandle[p], remaining > 0 {
                        if directlyPruned.contains(pIdx) {
                            chatPanePrunedIndices.insert(idx)
                            break
                        }
                        parentHandle = observations[pIdx].parent
                        remaining -= 1
                    }
                }
                if !chatPanePrunedIndices.isEmpty {
                    counters.viewportClipped += chatPanePrunedIndices.count
                    note(.viewportClipped)
                }
            }
        }
        let eligibleIndices = observations.indices.filter {
            !isSecurityPrunedOrDescendant($0)
                && !isExcludedLeaf(observations[$0])
                && !chatPanePrunedIndices.contains($0)
        }
        let outputEligibleIndices = collapseEmptyContainers
            ? eligibleIndices.filter { !isCollapsibleEmptyWrapper(observations[$0]) }
            : eligibleIndices
        var retained: Set<Handle> = []
        let byHandle = Dictionary(uniqueKeysWithValues: observations.enumerated().map { ($0.element.handle, $0.offset) })
        let textIndices = outputEligibleIndices.filter {
            observations[$0].textRead != nil || observations[$0].metadata.displayText != nil
        }.sorted {
            let leftText = observations[$0].textRead?.text ?? observations[$0].metadata.displayText
            let rightText = observations[$1].textRead?.text ?? observations[$1].metadata.displayText
            let left = SurfaceTextCoverage.outputRank(
                leftText,
                focused: observations[$0].metadata.isFocused,
                header: observations[$0].inHeaderBand,
                policy: resolveRolePolicy(for: observations[$0].metadata.role)
            )
            let right = SurfaceTextCoverage.outputRank(
                rightText,
                focused: observations[$1].metadata.isFocused,
                header: observations[$1].inHeaderBand,
                policy: resolveRolePolicy(for: observations[$1].metadata.role)
            )
            return left == right ? $0 < $1 : left < right
        }
        for index in textIndices where retained.count < limits.maxOutputNodes {
            retained.insert(observations[index].handle)
        }
        var ancestors = textIndices.filter { retained.contains(observations[$0].handle) }.compactMap { observations[$0].parent }
        var examinedAncestors: Set<Handle> = []
        while !ancestors.isEmpty, retained.count < limits.maxOutputNodes {
            var next: [Handle] = []
            for handle in ancestors where retained.count < limits.maxOutputNodes {
                guard examinedAncestors.insert(handle).inserted, let index = byHandle[handle] else { continue }
                if !observations[index].securityPruned && !isCollapsibleEmptyWrapper(observations[index]) {
                    retained.insert(handle)
                }
                if let parent = observations[index].parent { next.append(parent) }
            }
            ancestors = next
        }
        for index in outputEligibleIndices where retained.count < limits.maxOutputNodes {
            retained.insert(observations[index].handle)
        }
        if retained.count < outputEligibleIndices.count { note(.outputBudget) }
        let nodes = observations.filter { retained.contains($0.handle) }.map { observation in
            var parentHandle = observation.parent
            if collapseEmptyContainers {
                while let candidate = parentHandle,
                      !retained.contains(candidate),
                      let candidateIndex = byHandle[candidate],
                      isCollapsibleEmptyWrapper(observations[candidateIndex]) {
                    parentHandle = observations[candidateIndex].parent
                }
            }
            let parent = parentHandle.flatMap { retained.contains($0) ? $0 : nil }
            if parentHandle != nil, parent == nil { note(.outputBudget) }
            return WeightedSurfaceSample(
                handle: observation.handle,
                parent: parent,
                metadata: observation.metadata,
                textRead: observation.textRead
            )
        }
        return WeightedSurfaceTraversalResult(nodes: nodes, reasons: reasons, complete: reasons.isEmpty && queue.isEmpty, counters: counters)
    }

    // MARK: - Helpers

    mutating func note(_ reason: WeightedSurfaceTraversalReason) {
        if !reasons.contains(reason) { reasons.append(reason) }
    }

    private mutating func spend(_ cost: Int) -> Bool {
        guard cost >= 0, cost <= limits.maxWork - counters.work else {
            note(.workBudget)
            return false
        }
        counters.work += cost
        return true
    }

    private mutating func enqueue(_ work: WeightedSurfaceWork<Handle>, priority: Int) -> Bool {
        guard queue.count < limits.maxPending else {
            note(.pendingBudget)
            return false
        }
        queue.append(WeightedSurfaceJob(work: work, priority: priority))
        counters.peakPending = max(counters.peakPending, queue.count)
        return true
    }

    private func resolveRolePolicy(for role: String) -> WeightedSurfaceRolePolicy? {
        WeightedSurfaceTraversal.rolePolicy(for: role, extraRolePolicies: extraRolePolicies)
    }

    private func childClipViewport(for parent: WeightedSurfaceObservation<Handle>) -> SurfaceBounds? {
        // Focused non-scrollable containers (e.g. an offscreen keyboard-focused AXRow)
        // clear the inherited scroll viewport so their descendant cells/labels remain readable.
        if parent.metadata.isFocused,
           !WeightedSurfaceTraversal.scrollableContainerRoles.contains(parent.metadata.role) {
            return nil
        }
        let inherited = clipViewports[parent.handle]
        guard WeightedSurfaceTraversal.scrollableContainerRoles.contains(parent.metadata.role) else {
            return inherited
        }
        let own = parent.metadata.bounds.flatMap { $0.hasPositiveArea ? $0 : nil }
        if let inherited {
            if let own, let narrowed = inherited.intersection(own) {
                return narrowed
            }
            return inherited
        }
        if let own {
            if let win = windowViewport {
                return own.intersection(win) ?? win
            }
            return own
        }
        return windowViewport
    }

    private func roleBoost(_ role: String) -> Int {
        preferredRoles.contains(role) ? 40 : 0
    }

    private func pagePriority(_ metadata: WeightedSurfaceMetadata) -> Int {
        let base: Int
        if metadata.isFocused { base = 70 }
        else if metadata.childCount == 1 { base = 60 }
        else { base = 30 }
        return base + roleBoost(metadata.role)
    }

    private func contextPriority(_ context: Int, fallback: Int) -> Int {
        context > 0 ? 80 + min(20, fallback / 3) : fallback
    }

    private func childPagePriority(_ observation: WeightedSurfaceObservation<Handle>, continuation: Bool = false) -> Int {
        let fallback = continuation ? (20 + roleBoost(observation.metadata.role)) : pagePriority(observation.metadata)
        if contentFirst {
            return SurfaceTextCoverage.priority(
                depth: observation.depth,
                context: observation.focusContext > 0,
                compositeAncestors: observation.compositeAncestors + (resolveRolePolicy(for: observation.metadata.role) == .composite ? 1 : 0),
                fallback: fallback
            )
        }
        return contextPriority(observation.focusContext, fallback: fallback)
    }

    private func effectivePriority(_ job: WeightedSurfaceJob<Handle>) -> Int {
        if case let .inspect(_, _, depth, headerCandidate) = job.work,
           headerCandidate, headerBand?.active != true {
            return 8_000 + min(64, max(0, depth)) * 30
        }
        return job.priority
    }

    private func isSecurityPrunedOrDescendant(_ index: Int) -> Bool {
        var currentIndex: Int? = index
        var remaining = observations.count
        while let idx = currentIndex, remaining > 0 {
            if observations[idx].securityPruned { return true }
            if let parent = observations[idx].parent {
                currentIndex = observationsByHandle[parent]
            } else if let anchors, idx > 0, idx < anchors.nodes.count {
                // Seeded focus anchors start with parent == nil until stepChildren confirms each edge;
                // step to the immediate anchor-chain parent so descendants of pruned anchors are excluded.
                currentIndex = idx - 1
            } else {
                return false
            }
            remaining -= 1
        }
        return false
    }

    private func hasSecurityPrunedAncestor(_ parent: Handle?) -> Bool {
        guard let parent, let idx = observationsByHandle[parent] else { return false }
        return isSecurityPrunedOrDescendant(idx)
    }

    private func isExcludedLeaf(_ observation: WeightedSurfaceObservation<Handle>) -> Bool {
        if observation.securityPruned { return true }
        guard observation.depth > 0, !observation.metadata.isFocused else { return false }
        if observation.metadata.role == "AXStaticText",
           let readText = observation.textRead?.text,
           isPrivateUseOnlyText(readText) {
            return true
        }
        return observation.metadata.isEnabled == false &&
            observation.metadata.childCount == 0 &&
            (observation.textRead?.text?.isEmpty != false) &&
            (observation.metadata.displayText?.isEmpty != false)
    }

    private func isCollapsibleEmptyWrapper(_ observation: WeightedSurfaceObservation<Handle>) -> Bool {
        guard collapseEmptyContainers, observation.depth > 0, !observation.metadata.isFocused else { return false }
        guard resolveRolePolicy(for: observation.metadata.role) == .wrapper else { return false }
        return observation.textRead == nil && observation.metadata.displayText == nil
    }

    private mutating func maybeLockChatColumn(role: String, bounds: SurfaceBounds?) {
        guard lockedChatColumn == nil,
              let policy = chatPaneViewportPolicy,
              role == "AXTextArea",
              let b = bounds,
              let win = windowViewport,
              let visible = b.intersection(win),
              visible.height >= policy.minSubstantiveHeight,
              visible.width >= win.width * policy.composerMinWidthRatio,
              visible.width > policy.columnBoundaryInset * 4,
              visible.y >= win.y + win.height * policy.composerMinTopRatio else {
            return
        }
        lockedChatColumn = (
            minX: visible.x + policy.columnBoundaryInset,
            maxX: visible.x + visible.width - policy.columnBoundaryInset
        )
    }

    private func isPrunedByChatPanePolicy(
        handle: Handle,
        depth: Int,
        metadata: WeightedSurfaceMetadata,
        rolePolicy: WeightedSurfaceRolePolicy?
    ) -> Bool {
        guard let policy = chatPaneViewportPolicy,
              depth > 0,
              !metadata.isFocused,
              !seeded.contains(handle),
              let b = metadata.bounds,
              b.isValid else {
            return false
        }
        // Fail open on zero-width CSS positioning wrappers / semantic containers that own children.
        if b.width <= 0, (rolePolicy == .wrapper || rolePolicy == .semantic), metadata.childCount > 0 {
            return false
        }
        // Prune collapsed virtualized rows and edge-clipped stubs (e.g. h=0..3pt at y=92 or y=780).
        if b.height < policy.minSubstantiveHeight {
            return true
        }
        // Preserve top-bar profile chrome intersecting [topOriginY, topOriginY + topChromeBandHeight).
        let topOriginY = windowViewport?.y ?? 0
        if policy.topChromeBandHeight > 0,
           b.y < topOriginY + policy.topChromeBandHeight,
           (b.y + b.height) > topOriginY {
            return false
        }
        if let col = lockedChatColumn {
            return (b.x + b.width) <= col.minX || b.x >= col.maxX
        }
        if let win = windowViewport,
           win.hasPositiveArea,
           b.height >= win.height * policy.auxiliaryColumnMinHeightRatio {
            let isLeftSidebar = (b.x + b.width) <= win.x + win.width * policy.leftSidebarMaxRightRatio
            let isRightSidebar = b.x >= win.x + win.width * policy.rightSidebarMinLeftRatio
                && b.width <= win.width * policy.rightSidebarMaxWidthRatio
            return isLeftSidebar || isRightSidebar
        }
        return false
    }
}
