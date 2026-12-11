import Foundation
import HistoryContract

/// Exact UTF-16 string wrapper. Swift's default `String ==` uses Unicode
/// canonical equivalence (`"é" == "e\u{301}"`), whereas wire identity and
/// deduplication require exact UTF-16 code-unit identity like JS.
struct ExactUTF16String: Equatable {
    let value: String

    init(_ value: String) { self.value = value }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value.utf16.elementsEqual(rhs.value.utf16)
    }
}

/// Typed representation of the Wire v1 `Stamp` object.
public struct CaptureStamp: Codable, Equatable, Sendable {
    public let captureEpoch: Int64
    public let foregroundGeneration: Int64
    public let focusGeneration: Int64
    public let policyRevision: Int64

    public init(captureEpoch: Int64, foregroundGeneration: Int64, focusGeneration: Int64, policyRevision: Int64) {
        self.captureEpoch = captureEpoch
        self.foregroundGeneration = foregroundGeneration
        self.focusGeneration = focusGeneration
        self.policyRevision = policyRevision
    }

    public var json: JSONValue {
        .object([
            "captureEpoch": j(captureEpoch),
            "foregroundGeneration": j(foregroundGeneration),
            "focusGeneration": j(focusGeneration),
            "policyRevision": j(policyRevision),
        ])
    }
}

/// Typed representation of the Wire v1 `ContentGate` object.
struct ContentGate: Equatable {
    let secure: ExactUTF16String
    let privateState: ExactUTF16String
    let policyRevision: Int64

    init(secure: String, privateState: String, policyRevision: Int64) {
        self.secure = ExactUTF16String(secure)
        self.privateState = ExactUTF16String(privateState)
        self.policyRevision = policyRevision
    }

    var json: JSONValue {
        .object([
            "secure": .string(secure.value),
            "privateState": .string(privateState.value),
            "policyRevision": j(policyRevision),
        ])
    }
}

/// Exact UTF-16 equality wrapper for `ApplicationIdentity` used in deduplication.
struct ExactApplicationIdentity: Equatable {
    let applicationId: ExactUTF16String
    let processId: Int32
    let processStartTime: ExactUTF16String

    init(_ identity: ApplicationIdentity) {
        self.applicationId = ExactUTF16String(identity.applicationId)
        self.processId = identity.processId
        self.processStartTime = ExactUTF16String(identity.processStartTime)
    }
}

/// Typed representation of the Wire v1 `TargetRef` union.
/// Uses exact UTF-16 code-unit equality for all string fields so NFC/NFD
/// differences are never collapsed during deduplication.
enum WireTarget: Equatable {
    case unresolved(reason: String)
    case application(
        deviceId: String,
        osSessionId: String,
        desktopId: String,
        application: ApplicationIdentity
    )
    case resolved(
        deviceId: String,
        osSessionId: String,
        desktopId: String,
        application: ApplicationIdentity,
        windowId: String,
        windowGeneration: Int64
    )

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.unresolved(let a), .unresolved(let b)):
            return a.utf16.elementsEqual(b.utf16)
        case let (.application(ad, ao, adk, aa), .application(bd, bo, bdk, ba)):
            return ad.utf16.elementsEqual(bd.utf16)
                && ao.utf16.elementsEqual(bo.utf16)
                && adk.utf16.elementsEqual(bdk.utf16)
                && ExactApplicationIdentity(aa) == ExactApplicationIdentity(ba)
        case let (.resolved(ad, ao, adk, aa, aw, ag), .resolved(bd, bo, bdk, ba, bw, bg)):
            return ad.utf16.elementsEqual(bd.utf16)
                && ao.utf16.elementsEqual(bo.utf16)
                && adk.utf16.elementsEqual(bdk.utf16)
                && ExactApplicationIdentity(aa) == ExactApplicationIdentity(ba)
                && aw.utf16.elementsEqual(bw.utf16)
                && ag == bg
        default:
            return false
        }
    }

    var unresolvedReason: String? {
        if case .unresolved(let reason) = self { return reason }
        return nil
    }

    var isResolved: Bool {
        if case .resolved = self { return true }
        return false
    }

    var json: JSONValue {
        switch self {
        case .unresolved(let reason):
            return .object(["kind": .string("unresolved"), "reason": .string(reason)])
        case let .application(deviceId, osSessionId, desktopId, app):
            return .object([
                "kind": .string("application"),
                "identity": .object([
                    "deviceId": .string(deviceId),
                    "osSessionId": .string(osSessionId),
                    "desktopId": .string(desktopId),
                    "processId": j(Int(app.processId)),
                    "processStartTime": .string(app.processStartTime),
                    "applicationId": .string(app.applicationId),
                ]),
            ])
        case let .resolved(deviceId, osSessionId, desktopId, app, windowId, windowGeneration):
            return .object([
                "kind": .string("resolved"),
                "identity": .object([
                    "deviceId": .string(deviceId),
                    "osSessionId": .string(osSessionId),
                    "desktopId": .string(desktopId),
                    "processId": j(Int(app.processId)),
                    "processStartTime": .string(app.processStartTime),
                    "applicationId": .string(app.applicationId),
                    "windowId": .string(windowId),
                    "windowGeneration": j(windowGeneration),
                ]),
            ])
        }
    }
}

/// Centralizes Wire v1 JSON envelope construction so `CollectorEngine` focuses
/// on state transitions and authorization rather than inline dictionary assembly.
enum WireEnvelopeBuilder {
    static func helloMessage(instanceId: String, fixture: Bool) -> JSONValue {
        var capabilities: [JSONValue] = [
            capability("text.snapshot", "observe", "supported", fixture ? "synthetic-fixture" : "focused-field"),
            capability("text.visible-range", "observe", "supported", "visible-range"),
            capability("input.activity", "observe", "supported", "coarse-event-counts"),
            capability("ax.enablement", "observe", "supported", "accessibility-enablement"),
            capability("text.marker", "observe", "supported", "text-marker-range"),
            capability("surface.snapshot", "observe", "supported", "bounded-surface-tree"),
            capability("selection.snapshot", "observe", "supported", "text-selection"),
            capability("input.text", "observe", "supported", "typed-text-events"),
            capability("menu.action", "observe", "supported", "foreground-menu-bar"),
            capability("field.denylist", "observe", "supported", "field-denylist-policy"),
        ]
        for name in ["pointer.click", "scroll", "gesture.pinch", "gesture.rotate", "gesture.pan", "gesture.swipe", "contact.touch", "contact.pen", "view.zoom"] {
            capabilities.append(capability(name, "observe", "unsupported", "not-implemented"))
        }
        for name in ["text.set", "pointer.click", "key.chord", "view.zoom"] {
            capabilities.append(capability(name, "act", "unsupported", "observe-only-collector"))
        }
        return .object([
            "protocolVersion": j(1),
            "type": .string("hello"),
            "instanceId": .string(instanceId),
            "capabilities": .array(capabilities),
            "maxFrameBytes": j(65_536),
        ])
    }

    private static func capability(_ name: String, _ direction: String, _ support: String, _ reason: String) -> JSONValue {
        .object([
            "name": .string(name),
            "direction": .string(direction),
            "scope": .string("authorized-desktop"),
            "support": .string(support),
            "reason": .string(reason),
        ])
    }

    static func errorMessage(requestId: String, code: String) -> JSONValue {
        .object([
            "protocolVersion": j(1),
            "type": .string("error"),
            "requestId": .string(requestId),
            "code": .string(code),
            "retryable": .bool(false),
        ])
    }

    static func configuredMessage(requestId: String, ownerId: String, instanceId: String, policyRevision: Int64) -> JSONValue {
        .object([
            "protocolVersion": j(1),
            "type": .string("configured"),
            "requestId": .string(requestId),
            "ownerId": .string(ownerId),
            "instanceId": .string(instanceId),
            "policyRevision": j(policyRevision),
        ])
    }

    static func stateMessage(
        requestId: String,
        instanceId: String,
        state: String,
        stamp: CaptureStamp,
        reason: String,
        captureDiagnostics: JSONValue?
    ) -> JSONValue {
        var value: [String: JSONValue] = [
            "protocolVersion": j(1),
            "type": .string("state"),
            "requestId": .string(requestId),
            "instanceId": .string(instanceId),
            "state": .string(state),
            "stamp": stamp.json,
            "reason": .string(reason),
        ]
        if let captureDiagnostics { value["captureDiagnostics"] = captureDiagnostics }
        return .object(value)
    }

    static func captureDiagnostics(enablement: AXEnablementResult, observerStatus: String?) -> JSONValue {
        .object([
            "axEnablement": .string(enablement.status.rawValue),
            "axAttribute": .string(enablement.attribute.rawValue),
            "observer": .string(observerStatus == "best-effort" ? "best-effort" : "unavailable"),
        ])
    }

    static func observationMessage(
        instanceId: String,
        seq: Int64,
        eventTimeMs: Int64,
        monotonicMs: Int64,
        target: JSONValue,
        stamp: JSONValue,
        payload: JSONValue
    ) -> JSONValue {
        .object([
            "protocolVersion": j(1),
            "type": .string("observation"),
            "eventId": .string("\(instanceId):\(seq)"),
            "instanceId": .string(instanceId),
            "seq": j(seq),
            "eventTimeMs": j(eventTimeMs),
            "monotonicMs": j(monotonicMs),
            "target": target,
            "stamp": stamp,
            "actor": .string("unknown"),
            "relatedActionIds": .array([]),
            "payload": payload,
        ])
    }

    static func textSnapshotPayload(
        snapshotSerial: Int64,
        nodeId: String,
        fixture: Bool,
        read: TextRead,
        captureStartMs: Int64,
        captureEndMs: Int64,
        gate: ContentGate
    ) -> JSONValue {
        var payload: [String: JSONValue] = [
            "kind": .string("text.snapshot"),
            "snapshotId": .string("s-\(snapshotSerial)-\(UUID().uuidString)"),
            "editSessionId": .string(UUID().uuidString),
            "nodeId": .string(nodeId),
            "source": .string(fixture ? "fixture" : read.source),
            "scope": .string(read.complete ? "field" : "accessible-range"),
            "valueState": .string("read"),
            "text": .string(read.text),
            "range": textRange(start: read.rangeStart, length: read.text.utf16.count),
            "rangeBasis": .string(read.rangeBasis),
            "composition": .string("unknown"),
            "captureStartMs": j(captureStartMs),
            "captureEndMs": j(captureEndMs),
            "coverage": .object([
                "status": .string(read.complete ? "complete" : "partial"),
                "truncated": .bool(read.truncated),
                "missingReasons": .array(read.missingReasons.map(JSONValue.string)),
            ]),
            "gate": gate.json,
        ]
        if let length = read.totalLength { payload["totalLength"] = j(length) }
        if let selection = read.selection { payload["selection"] = textRange(start: selection.start, length: selection.length) }
        return .object(payload)
    }

    static func surfaceSnapshotPayload(
        surface: SurfaceReadResult,
        fixture: Bool,
        captureStartMs: Int64,
        captureEndMs: Int64,
        gate: ContentGate,
        rebaseDiffToFull: Bool
    ) -> JSONValue {
        let effectiveMode = rebaseDiffToFull ? "full" : surface.mode
        var value: [String: JSONValue] = [
            "kind": .string("surface.snapshot"),
            "snapshotId": .string(UUID().uuidString),
            "surfaceId": .string(surface.surfaceId),
            "revision": j(surface.revision),
            "source": .string(fixture ? "fixture" : surface.source),
            "scope": .string(surface.scope),
            "mode": .string(effectiveMode),
            "nodes": .array(surface.nodes.map(\.json)),
            "captureStartMs": j(captureStartMs),
            "captureEndMs": j(captureEndMs),
            "gate": gate.json,
            "consistency": .string("non-atomic"),
            "coverage": .object([
                "status": .string(surface.complete ? "complete" : "partial"),
                "truncated": .bool(surface.truncated),
                "missingReasons": .array(surface.missingReasons.map(JSONValue.string)),
            ]),
        ]
        if let geometry = surface.geometry { value["geometry"] = geometry.json }
        if !rebaseDiffToFull, surface.mode == "diff", let base = surface.baseRevision {
            value["baseRevision"] = j(base)
            value["changes"] = .object([
                "added": .array(surface.added.map(JSONValue.string)),
                "updated": .array(surface.updated.map(JSONValue.string)),
                "removed": .array(surface.removed.map(JSONValue.string)),
            ])
        }
        return .object(value)
    }

    static func selectionSnapshotPayload(
        surfaceId: String,
        fixture: Bool,
        selection: SelectionReadResult,
        captureStartMs: Int64,
        captureEndMs: Int64,
        gate: ContentGate
    ) -> JSONValue {
        .object([
            "kind": .string("selection.snapshot"),
            "snapshotId": .string(UUID().uuidString),
            "surfaceId": .string(surfaceId),
            "source": .string(fixture ? "fixture" : selection.source),
            "scope": .string("selection"),
            "text": .string(selection.text),
            "range": textRange(start: selection.rangeStart, length: selection.text.utf16.count),
            "captureStartMs": j(captureStartMs),
            "captureEndMs": j(captureEndMs),
            "gate": gate.json,
            "coverage": .object([
                "status": .string("partial"),
                "truncated": .bool(selection.truncated),
                "missingReasons": .array(selection.missingReasons.map(JSONValue.string)),
            ]),
        ])
    }

    static func gapPayload(
        reason: String,
        diagnostic: ReadDiagnostic? = nil,
        providerApplicationId: String? = nil
    ) -> JSONValue {
        var payload: [String: JSONValue] = [
            "kind": .string("gap"),
            "reason": .string(reason),
            "count": j(1),
        ]
        if let diagnostic { payload["diagnostic"] = diagnostic.json }
        if let providerApplicationId { payload["providerApplicationId"] = .string(providerApplicationId) }
        return .object(payload)
    }

    static func contextChangedPayload(reason: String) -> JSONValue {
        .object(["kind": .string("context.changed"), "reason": .string(reason)])
    }
}
