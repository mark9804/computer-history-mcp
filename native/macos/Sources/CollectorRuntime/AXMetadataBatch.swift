import Foundation
import AppKit
import ApplicationServices
import CollectorCore

/// One public AX request for a fixed metadata set without `AXValue`. The caller
/// owns the fresh gate, receiver timeout and budget accounting (charged as one
/// IPC request); this helper neither retries nor caches.
/// Sensitive nodes (`AXSecureTextField`, sensitive subrole, or protected content)
/// always suppress `safeTitle`, `safeDescription`, `safeURL`, `safeRect`, and `safeIdentifier`.
enum AXMetadataBatch {
    typealias Copy = (AXUIElement, CFArray, AXCopyMultipleAttributeOptions, UnsafeMutablePointer<CFArray?>) -> AXError

    static let requestCost = 1
    static let attributeCount = 11
    static let attributeNames: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        NSAccessibility.Attribute.containsProtectedContent.rawValue,
        kAXEnabledAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXURLAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXIdentifierAttribute,
        kAXDocumentAttribute,
    ]
    // Immutable CFArray of constant CFString attribute names cached once for hot-path AX reads.
    nonisolated(unsafe) static let attributesArray: CFArray = attributeNames as CFArray
    static var attributes: [CFString] {
        attributeNames.map { $0 as CFString }
    }

    /// Lightweight 6-attribute metadata batch for menu traversal (no URL/geometry/identifier).
    static let lightAttributeCount = 6
    static let lightAttributeNames: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        NSAccessibility.Attribute.containsProtectedContent.rawValue,
        kAXEnabledAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
    ]
    nonisolated(unsafe) static let lightAttributesArray: CFArray = lightAttributeNames as CFArray

    /// Security-only 3-attribute metadata batch (`AXRole`, `AXSubrole`,
    /// `AXContainsProtectedContent`) for pre-read privacy gates and repeated
    /// security re-verification where display/geometry attributes are unused.
    static let securityAttributeCount = 3
    static let securityAttributeNames: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        NSAccessibility.Attribute.containsProtectedContent.rawValue,
    ]
    nonisolated(unsafe) static let securityAttributesArray: CFArray = securityAttributeNames as CFArray

    enum BatchStatus: Equatable {
        /// The request and array shape succeeded, not necessarily any attribute.
        case success, notPermitted, malformed
        case apiFailure(AXError)

        var axError: AXError? {
            if case .apiFailure(let error) = self { return error }
            return nil
        }
    }

    enum AttributeRead<Value: Equatable>: Equatable {
        case value(Value), noValue, attributeUnsupported, null, malformed, notRead
        case apiFailure(AXError)

        /// Closed shape only; a typed value never exports its strings or boolean.
        var debugStatus: Int64 {
            switch self {
            case .value: return 1
            case .noValue: return 2
            case .attributeUnsupported: return 3
            case .null: return 4
            case .malformed: return 5
            case .notRead: return 6
            case .apiFailure: return 7
            }
        }
        /// Exact SDK status for diagnostics; null/malformed are not AX errors.
        var axError: AXError? {
            switch self {
            case .noValue: return .noValue
            case .attributeUnsupported: return .attributeUnsupported
            case .apiFailure(let error): return error
            case .value, .null, .malformed, .notRead: return nil
            }
        }
    }

    struct Snapshot: Equatable {
        let status: BatchStatus
        let roleStatus: AttributeRead<String>
        let subroleStatus: AttributeRead<String>
        let protectedStatus: AttributeRead<Bool>
        let enabledStatus: AttributeRead<Bool>
        private let titleStatus: AttributeRead<String>
        private let descriptionStatus: AttributeRead<String>
        private let urlStatus: AttributeRead<String>
        private let positionStatus: AttributeRead<CGPoint>
        private let sizeStatus: AttributeRead<CGSize>
        private let identifierStatus: AttributeRead<String>
        private let documentStatus: AttributeRead<String>

        init(
            status: BatchStatus,
            roleStatus: AttributeRead<String>,
            subroleStatus: AttributeRead<String>,
            protectedStatus: AttributeRead<Bool>,
            enabledStatus: AttributeRead<Bool> = .notRead,
            titleStatus: AttributeRead<String> = .notRead,
            descriptionStatus: AttributeRead<String> = .notRead,
            urlStatus: AttributeRead<String> = .notRead,
            positionStatus: AttributeRead<CGPoint> = .notRead,
            sizeStatus: AttributeRead<CGSize> = .notRead,
            identifierStatus: AttributeRead<String> = .notRead,
            documentStatus: AttributeRead<String> = .notRead
        ) {
            self.status = status
            self.roleStatus = roleStatus
            self.subroleStatus = subroleStatus
            self.protectedStatus = protectedStatus
            self.enabledStatus = enabledStatus
            self.titleStatus = titleStatus
            self.descriptionStatus = descriptionStatus
            self.urlStatus = urlStatus
            self.positionStatus = positionStatus
            self.sizeStatus = sizeStatus
            self.identifierStatus = identifierStatus
            self.documentStatus = documentStatus
        }

        var debugNumbers: [String: Int64] {
            let batch: Int64
            switch status { case .success: batch = 1; case .malformed: batch = 5; case .notPermitted: batch = 6; case .apiFailure: batch = 7 }
            var result = ["batchStatus": batch, "roleStatus": roleStatus.debugStatus,
                "subroleStatus": subroleStatus.debugStatus, "protectedStatus": protectedStatus.debugStatus]
            if let error = status.axError { result["batchAXError"] = Int64(error.rawValue) }
            if let error = roleStatus.axError { result["roleAXError"] = Int64(error.rawValue) }
            if let error = subroleStatus.axError { result["subroleAXError"] = Int64(error.rawValue) }
            if let error = protectedStatus.axError { result["protectedAXError"] = Int64(error.rawValue) }
            return result
        }
        var role: String? {
            if case .value(let value) = roleStatus { return value }
            return nil
        }
        var isEnabled: Bool? {
            if case .value(let value) = enabledStatus { return value }
            return nil
        }
        /// Menu-safe enabled interpretation: malformed/failed enabled values fail closed to `false`,
        /// while absent/unsupported stay `nil`.
        var menuEnabled: Bool? {
            switch enabledStatus {
            case .value(let value): return value
            case .noValue, .attributeUnsupported: return nil
            case .null, .malformed, .apiFailure, .notRead: return false
            }
        }
        var subroleRead: TextSecurityGate.SubroleRead {
            switch subroleStatus {
            case .value(let value): return .value(value)
            case .noValue: return .noValue
            case .attributeUnsupported: return .attributeUnsupported
            case .null, .malformed: return .malformed
            case .apiFailure, .notRead: return .failure
            }
        }
        var protectedRead: TextSecurityGate.ProtectedContentRead {
            switch protectedStatus {
            case .value(let value): return .value(value)
            case .noValue: return .noValue
            case .attributeUnsupported: return .attributeUnsupported
            case .null, .malformed: return .malformed
            case .apiFailure, .notRead: return .failure
            }
        }
        /// True when this batch queried display metadata (`AXTitle` / `AXDescription`).
        /// Callers caching static labels check this so 3-attribute security re-checks
        /// preserve labels captured during the initial full metadata read.
        var includesDisplayMetadata: Bool {
            titleStatus != .notRead || descriptionStatus != .notRead
        }
        /// Positive evidence survives an unrelated malformed/failed attribute.
        /// Callers must inspect this before rejecting an absent or wrong role.
        var hasSensitiveEvidence: Bool {
            if role == "AXSecureTextField" || protectedStatus == .value(true) { return true }
            if case .value(let value) = subroleStatus { return TextSecurityGate.isSensitiveSubrole(value) }
            return false
        }
        private var canExposeDisplayMetadata: Bool {
            status == .success && role != nil && !hasSensitiveEvidence &&
                TextSecurityGate.mayTraverse(subrole: subroleRead, protectedContent: protectedRead)
        }
        var safeTitle: String? {
            guard canExposeDisplayMetadata, case .value(let value) = titleStatus else { return nil }
            return value
        }
        var safeDescription: String? {
            guard canExposeDisplayMetadata, case .value(let value) = descriptionStatus else { return nil }
            return value
        }
        var safeURL: String? {
            guard canExposeDisplayMetadata, case .value(let value) = urlStatus else { return nil }
            return value
        }
        var safeRect: SurfaceAbsoluteRect? {
            guard canExposeDisplayMetadata,
                  case .value(let point) = positionStatus,
                  case .value(let size) = sizeStatus else { return nil }
            return SurfaceAbsoluteRect(
                x: Double(point.x),
                y: Double(point.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        }
        var safeIdentifier: String? {
            guard canExposeDisplayMetadata, case .value(let value) = identifierStatus, !value.isEmpty else { return nil }
            return value
        }
        var safeDocument: String? {
            guard canExposeDisplayMetadata, case .value(let value) = documentStatus, !value.isEmpty else { return nil }
            return value
        }
    }

    static func read(element: AXUIElement, permit: () -> Bool,
                     copy: Copy = { AXUIElementCopyMultipleAttributeValues($0, $1, $2, $3) }) -> Snapshot {
        guard permit() else {
            return Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        var values: CFArray?
        let status = WorkerProgress.withCall(api: .copyMultipleAttributeValues, attribute: .metadataBatch) {
            copy(element, attributesArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        }
        guard status == .success else {
            // A failed request is not per-attribute absence. Do not trust a
            // partially returned array or retry through a different API.
            return Snapshot(status: .apiFailure(status), roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        guard let values, CFArrayGetCount(values) == attributeCount else {
            // No positional evidence is trusted when the fixed shape is wrong.
            return Snapshot(
                status: .malformed,
                roleStatus: .malformed,
                subroleStatus: .malformed,
                protectedStatus: .malformed,
                enabledStatus: .malformed,
                titleStatus: .malformed,
                descriptionStatus: .malformed,
                urlStatus: .malformed,
                positionStatus: .malformed,
                sizeStatus: .malformed,
                identifierStatus: .malformed,
                documentStatus: .malformed
            )
        }
        return Snapshot(
            status: .success,
            roleStatus: decode(values, index: 0, typed: AXValueCodec.string),
            subroleStatus: decode(values, index: 1, typed: AXValueCodec.string),
            protectedStatus: decode(values, index: 2, typed: AXValueCodec.bool),
            enabledStatus: decode(values, index: 3, typed: AXValueCodec.bool),
            titleStatus: decode(values, index: 4, typed: AXValueCodec.string),
            descriptionStatus: decode(values, index: 5, typed: AXValueCodec.string),
            urlStatus: decode(values, index: 6, typed: AXValueCodec.urlString),
            positionStatus: decode(values, index: 7, typed: AXValueCodec.cgPoint),
            sizeStatus: decode(values, index: 8, typed: AXValueCodec.cgSize),
            identifierStatus: decode(values, index: 9, typed: AXValueCodec.string),
            documentStatus: decode(values, index: 10, typed: AXValueCodec.urlString)
        )
    }

    /// Reads the lightweight 6-attribute menu metadata batch using the same
    /// type-checked decoder and sensitivity suppression rules as `read`.
    static func readLight(element: AXUIElement, permit: () -> Bool,
                          copy: Copy = { AXUIElementCopyMultipleAttributeValues($0, $1, $2, $3) }) -> Snapshot {
        guard permit() else {
            return Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        var values: CFArray?
        let status = WorkerProgress.withCall(api: .copyMultipleAttributeValues, attribute: .menuMetadataBatch) {
            copy(element, lightAttributesArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        }
        guard status == .success else {
            return Snapshot(status: .apiFailure(status), roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        guard let values, CFArrayGetCount(values) == lightAttributeCount else {
            return Snapshot(
                status: .malformed,
                roleStatus: .malformed,
                subroleStatus: .malformed,
                protectedStatus: .malformed,
                enabledStatus: .malformed,
                titleStatus: .malformed,
                descriptionStatus: .malformed
            )
        }
        return Snapshot(
            status: .success,
            roleStatus: decode(values, index: 0, typed: AXValueCodec.string),
            subroleStatus: decode(values, index: 1, typed: AXValueCodec.string),
            protectedStatus: decode(values, index: 2, typed: AXValueCodec.bool),
            enabledStatus: decode(values, index: 3, typed: AXValueCodec.bool),
            titleStatus: decode(values, index: 4, typed: AXValueCodec.string),
            descriptionStatus: decode(values, index: 5, typed: AXValueCodec.string)
        )
    }

    /// Reads the 3-attribute security-only metadata batch (`AXRole`, `AXSubrole`,
    /// `AXContainsProtectedContent`) using the same type-checked decoder and
    /// fail-closed sensitivity rules as `read`.
    static func readSecurity(element: AXUIElement, permit: () -> Bool,
                             copy: Copy = { AXUIElementCopyMultipleAttributeValues($0, $1, $2, $3) }) -> Snapshot {
        guard permit() else {
            return Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        var values: CFArray?
        let status = WorkerProgress.withCall(api: .copyMultipleAttributeValues, attribute: .securityMetadataBatch) {
            copy(element, securityAttributesArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        }
        guard status == .success else {
            return Snapshot(status: .apiFailure(status), roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
        }
        guard let values, CFArrayGetCount(values) == securityAttributeCount else {
            return Snapshot(
                status: .malformed,
                roleStatus: .malformed,
                subroleStatus: .malformed,
                protectedStatus: .malformed
            )
        }
        return Snapshot(
            status: .success,
            roleStatus: decode(values, index: 0, typed: AXValueCodec.string),
            subroleStatus: decode(values, index: 1, typed: AXValueCodec.string),
            protectedStatus: decode(values, index: 2, typed: AXValueCodec.bool)
        )
    }

    private static func decode<Value: Equatable>(_ values: CFArray, index: Int,
                                                 typed: (CFTypeRef) -> Value?) -> AttributeRead<Value> {
        guard let value = AXValueCodec.arrayElement(values, at: index) else { return .malformed }
        if AXValueCodec.isNull(value) { return .null }
        if let wrapped = AXValueCodec.axValue(value) {
            if AXValueGetType(wrapped) == .axError {
                guard let error = AXValueCodec.axError(value) else { return .malformed }
                switch error {
                case .noValue: return .noValue
                case .attributeUnsupported: return .attributeUnsupported
                case .success: return .malformed // No typed value accompanies it.
                default: return .apiFailure(error)
                }
            }
            return typed(value).map(AttributeRead.value) ?? .malformed
        }
        return typed(value).map(AttributeRead.value) ?? .malformed
    }
}
