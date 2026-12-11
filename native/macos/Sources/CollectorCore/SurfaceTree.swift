import Foundation
import HistoryContract

public struct WorkerSurfaceIdentity: Codable, Equatable {
    public var sessionId: String
    public var windowId: String
    public var nodeId: String
    public var surfaceId: String
    public var windowGeneration: Int64
    public var focusGeneration: Int64

    public init(sessionId: String, windowId: String, nodeId: String, surfaceId: String, windowGeneration: Int64, focusGeneration: Int64) {
        self.sessionId = sessionId
        self.windowId = windowId
        self.nodeId = nodeId
        self.surfaceId = surfaceId
        self.windowGeneration = windowGeneration
        self.focusGeneration = focusGeneration
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionId.utf16.elementsEqual(rhs.sessionId.utf16)
            && lhs.windowId.utf16.elementsEqual(rhs.windowId.utf16)
            && lhs.nodeId.utf16.elementsEqual(rhs.nodeId.utf16)
            && lhs.surfaceId.utf16.elementsEqual(rhs.surfaceId.utf16)
            && lhs.windowGeneration == rhs.windowGeneration
            && lhs.focusGeneration == rhs.focusGeneration
    }
}

public struct SurfaceNodeRead: Codable, Equatable, Sendable {
    public var id: String
    public var parentId: String?
    public var role: String
    public var text: String?
    public var observedAtMs: Int64
    public var bounds: SurfaceBounds?
    public var boundsObservedAtMs: Int64?
    public var axRole: String?
    public var focused: Bool?

    public init(
        id: String,
        parentId: String? = nil,
        role: String,
        text: String? = nil,
        observedAtMs: Int64,
        bounds: SurfaceBounds? = nil,
        boundsObservedAtMs: Int64? = nil,
        axRole: String? = nil,
        focused: Bool? = nil
    ) {
        self.id = id
        self.parentId = parentId
        self.role = role
        self.text = text
        self.observedAtMs = observedAtMs
        self.bounds = bounds
        self.boundsObservedAtMs = boundsObservedAtMs
        self.axRole = axRole
        self.focused = focused
    }

    public var json: JSONValue {
        var value: [String: JSONValue] = ["id": .string(id), "role": .string(role), "observedAtMs": j(observedAtMs)]
        if let parentId { value["parentId"] = .string(parentId) }
        if let text { value["text"] = .string(text) }
        if let bounds { value["bounds"] = bounds.json }
        if let boundsObservedAtMs { value["boundsObservedAtMs"] = j(boundsObservedAtMs) }
        if let axRole { value["axRole"] = .string(axRole) }
        if let focused { value["focused"] = .bool(focused) }
        return .object(value)
    }
}

public struct SurfaceReadResult: Codable {
    public var surfaceId: String
    public var revision: Int64
    public var scope: String
    public var mode: String
    public var nodes: [SurfaceNodeRead]
    public var baseRevision: Int64?
    public var added: [String]
    public var updated: [String]
    public var removed: [String]
    public var truncated: Bool
    public var missingReasons: [String]
    public var complete: Bool
    public var geometry: SurfaceGeometry? = nil
    public var source: String = "ax.tree"

    public init(
        surfaceId: String,
        revision: Int64,
        scope: String,
        mode: String,
        nodes: [SurfaceNodeRead],
        baseRevision: Int64?,
        added: [String],
        updated: [String],
        removed: [String],
        truncated: Bool,
        missingReasons: [String],
        complete: Bool,
        geometry: SurfaceGeometry? = nil,
        source: String = "ax.tree"
    ) {
        self.surfaceId = surfaceId
        self.revision = revision
        self.scope = scope
        self.mode = mode
        self.nodes = nodes
        self.baseRevision = baseRevision
        self.added = added
        self.updated = updated
        self.removed = removed
        self.truncated = truncated
        self.missingReasons = missingReasons
        self.complete = complete
        self.geometry = geometry
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case surfaceId, revision, scope, mode, nodes, baseRevision, added, updated, removed, truncated, missingReasons, complete, geometry, source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        surfaceId = try c.decode(String.self, forKey: .surfaceId)
        revision = try c.decode(Int64.self, forKey: .revision)
        scope = try c.decode(String.self, forKey: .scope)
        mode = try c.decode(String.self, forKey: .mode)
        nodes = try c.decode([SurfaceNodeRead].self, forKey: .nodes)
        baseRevision = try c.decodeIfPresent(Int64.self, forKey: .baseRevision)
        added = try c.decode([String].self, forKey: .added)
        updated = try c.decode([String].self, forKey: .updated)
        removed = try c.decode([String].self, forKey: .removed)
        truncated = try c.decode(Bool.self, forKey: .truncated)
        missingReasons = try c.decode([String].self, forKey: .missingReasons)
        complete = try c.decode(Bool.self, forKey: .complete)
        geometry = try c.decodeIfPresent(SurfaceGeometry.self, forKey: .geometry)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "ax.tree"
    }
}

public struct SelectionReadResult: Codable {
    public var text: String
    public var source: String
    public var rangeStart: Int
    public var truncated: Bool
    public var missingReasons: [String]

    public init(text: String, source: String, rangeStart: Int, truncated: Bool, missingReasons: [String]) {
        self.text = text
        self.source = source
        self.rangeStart = rangeStart
        self.truncated = truncated
        self.missingReasons = missingReasons
    }
}

/// Computes full vs diff surface snapshots against the immediately preceding complete baseline.
public final class SurfaceBaseline {
    private var prior: [String: SurfaceNodeRead]?
    private var surfaceId: String?
    private var revision: Int64 = 0
    private var priorGeometry: SurfaceGeometry?
    private var priorSource: String?

    public init() {}

    public func reset() {
        prior = nil
        surfaceId = nil
        revision = 0
        priorGeometry = nil
        priorSource = nil
    }

    public func snapshot(
        surfaceId: String,
        scope: String,
        nodes: [SurfaceNodeRead],
        complete: Bool,
        matchingKnown: Bool,
        truncated: Bool,
        missingReasons: [String],
        geometry: SurfaceGeometry? = nil,
        source: String = "ax.tree"
    ) -> SurfaceReadResult {
        if self.surfaceId != surfaceId {
            reset()
            self.surfaceId = surfaceId
        }
        if let priorSource, priorSource != source {
            // Preserve monotonically increasing revision on the same surfaceId,
            // but emit a clean full keyframe whenever capture provenance changes.
            prior = nil
            priorGeometry = nil
        }
        let base = revision
        revision += 1
        let current = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let complete = complete && !truncated && missingReasons.isEmpty
        let mayDiff = complete && matchingKnown && prior != nil
        let windowChanged = priorGeometry?.windowSize != geometry?.windowSize || priorGeometry?.coordinateSpace != geometry?.coordinateSpace
        var added: [String] = []
        var updated: [String] = []
        var removed: [String] = []
        if mayDiff, let prior {
            added = nodes.filter { prior[$0.id] == nil }.map(\.id)
            updated = nodes.filter { node in
                guard let old = prior[node.id] else { return false }
                return windowChanged || old.text != node.text || old.role != node.role || old.parentId != node.parentId ||
                    old.bounds != node.bounds || old.axRole != node.axRole || old.focused != node.focused
            }.map(\.id)
            removed = prior.keys.filter { current[$0] == nil }.sorted()
        }
        prior = complete && matchingKnown ? current : nil
        priorGeometry = prior == nil ? nil : geometry
        priorSource = prior == nil ? nil : source
        return SurfaceReadResult(
            surfaceId: surfaceId,
            revision: revision,
            scope: scope,
            mode: mayDiff ? "diff" : "full",
            nodes: nodes,
            baseRevision: mayDiff ? base : nil,
            added: added,
            updated: updated,
            removed: removed,
            truncated: truncated,
            missingReasons: missingReasons,
            complete: complete,
            geometry: geometry,
            source: source
        )
    }
}
