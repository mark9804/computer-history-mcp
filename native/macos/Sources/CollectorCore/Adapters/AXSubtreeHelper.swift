import Foundation

/// Per-node traversal directive returned by `AXSubtreeHelper.boundedBFS` visitors.
internal enum AXSubtreeBFSAction {
    case expand(limit: Int = 32)
    case expandChildren([AXNodeHandle])
    case skipChildren
    case stop
}

/// Shared bounded tree-search utilities used by custom `AppAdapter` implementations.
internal enum AXSubtreeHelper {
    static func boundedBFS(
        context: SafeAXContext,
        rootInfo: AXNodeInfo,
        maxDepth: Int,
        maxVisits: Int,
        visit: (_ info: AXNodeInfo, _ depth: Int, _ isRoot: Bool) -> AXSubtreeBFSAction
    ) {
        guard maxVisits > 0 else { return }
        var queue: [(handle: AXNodeHandle, depth: Int)] = [(rootInfo.handle, 0)]
        var visited: Set<AXNodeHandle> = [rootInfo.handle]
        var cursor = 0
        var visits = 1

        while cursor < queue.count,
              visits < maxVisits,
              context.canContinue,
              !context.isAborted {
            let entry = queue[cursor]
            cursor += 1
            let isRoot = entry.handle == rootInfo.handle
            let info: AXNodeInfo
            if isRoot {
                info = rootInfo
            } else {
                visits += 1
                guard let fresh = context.inspect(entry.handle) else { continue }
                info = fresh
            }

            switch visit(info, entry.depth, isRoot) {
            case .stop:
                return
            case .skipChildren:
                continue
            case .expandChildren(let children):
                for child in children where visited.insert(child).inserted {
                    queue.append((child, entry.depth + 1))
                }
            case .expand(let limit):
                guard entry.depth < maxDepth, info.childCount > 0 else { continue }
                let pageLimit = min(info.childCount, limit)
                guard pageLimit > 0,
                      let children = context.children(of: entry.handle, offset: 0, limit: pageLimit) else { continue }
                for child in children where visited.insert(child).inserted {
                    queue.append((child, entry.depth + 1))
                }
            }
        }
    }
}

/// Shared bounded node builder enforcing handle deduplication, single-focus
/// assignment, and zero-size checks across custom adapters.
internal struct SurfaceNodeEmitter {
    let context: SafeAXContext
    let maxNodes: Int
    private(set) var nodes: [CustomSurfaceNode] = []
    private var seen: Set<AXNodeHandle> = []
    private var focusAssigned = false

    init(context: SafeAXContext) {
        self.context = context
        self.maxNodes = min(96, max(1, context.maxOutputNodes))
    }

    var count: Int { nodes.count }
    var remainingSlots: Int { max(0, maxNodes - nodes.count) }

    func contains(_ handle: AXNodeHandle) -> Bool {
        seen.contains(handle)
    }

    func hasZeroSize(_ handle: AXNodeHandle) -> Bool {
        guard let rect = context.bounds(of: handle)?.bounds else { return false }
        return rect.width <= 0 || rect.height <= 0
    }

    mutating func reserve(_ handle: AXNodeHandle) -> Bool {
        seen.insert(handle).inserted
    }

    mutating func buildNode(
        _ info: AXNodeInfo,
        parent: AXNodeHandle?,
        role: String,
        text: String?
    ) -> CustomSurfaceNode {
        let bounds = context.bounds(of: info.handle)
        let isFocused = !focusAssigned && (context.focus.map { $0 == info.handle } ?? info.isFocused)
        if isFocused { focusAssigned = true }
        return CustomSurfaceNode(
            handle: info.handle,
            parent: parent,
            role: role,
            axRole: info.role,
            text: text,
            isFocused: isFocused,
            observedAtMs: info.observedAtMs,
            bounds: bounds?.bounds,
            boundsObservedAtMs: bounds?.observedAtMs
        )
    }

    @discardableResult
    mutating func emit(
        _ info: AXNodeInfo,
        parent: AXNodeHandle?,
        role: String,
        text: String?
    ) -> Bool {
        guard nodes.count < maxNodes, seen.insert(info.handle).inserted else { return false }
        nodes.append(buildNode(info, parent: parent, role: role, text: text))
        return true
    }

    mutating func appendPrepared(_ prepared: [CustomSurfaceNode]) {
        guard !prepared.isEmpty, nodes.count < maxNodes else { return }
        nodes.append(contentsOf: prepared.prefix(maxNodes - nodes.count))
    }
}
