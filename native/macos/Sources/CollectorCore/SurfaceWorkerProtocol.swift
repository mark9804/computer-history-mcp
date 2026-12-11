import Foundation
import CryptoKit
import Security
import HistoryContract

/// Screen-space bounds quantized to 4pt buckets for non-PII cross-process anchor
/// matching between `InputSessionWorker` and `SurfaceReadWorker`.
public struct QuantizedBounds: Codable, Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: SurfaceAbsoluteRect) {
        func quantize(_ value: Double) -> Int {
            guard value.isFinite else { return 0 }
            let clamped = max(-100_000.0, min(100_000.0, value))
            return Int((clamped / 4.0).rounded()) * 4
        }
        self.x = quantize(rect.x)
        self.y = quantize(rect.y)
        self.width = max(0, quantize(rect.width))
        self.height = max(0, quantize(rect.height))
    }

    private static func within(_ a: Int, _ b: Int, limit: UInt64) -> Bool {
        let hi = max(a, b)
        let lo = min(a, b)
        return (UInt64(bitPattern: Int64(hi)) &- UInt64(bitPattern: Int64(lo))) <= limit
    }

    /// Returns true when every coordinate stays within `tolerance` points
    /// (default 8pt absorbs minor layout/shadow jitter while distinguishing
    /// distinct windows or controls). Uses overflow-proof unsigned difference.
    public func matches(_ other: QuantizedBounds, tolerance: Int = 8) -> Bool {
        let limit = UInt64(max(0, tolerance))
        return Self.within(x, other.x, limit: limit)
            && Self.within(y, other.y, limit: limit)
            && Self.within(width, other.width, limit: limit)
            && Self.within(height, other.height, limit: limit)
    }
}

/// Process-local HMAC-SHA256 helper keying window-title digests with a random
/// 256-bit per-daemon session nonce. Raw titles and digests are never written
/// to debug traces or Wire v1 observations.
public enum AnchorTitleHMAC {
    public static let expectedHexKeyLength = 64

    public static func generateRandomHexKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidHexKey(_ hexKey: String) -> Bool {
        hexKey.utf8.count == expectedHexKeyLength && decodeHexKey(hexKey) != nil
    }

    public static func digest(title: String, hexKey: String) -> String? {
        guard let keyData = decodeHexKey(hexKey) else { return nil }
        let key = SymmetricKey(data: keyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(title.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeHexKey(_ hex: String) -> Data? {
        let utf8 = Array(hex.utf8)
        guard utf8.count == expectedHexKeyLength else { return nil }
        var output = Data(capacity: 32)
        var index = 0
        while index < utf8.count {
            guard let hi = hexNibble(utf8[index]), let lo = hexNibble(utf8[index + 1]) else {
                return nil
            }
            output.append((hi << 4) | lo)
            index += 2
        }
        return output
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x61...0x66: return byte - 0x61 + 10
        case 0x41...0x46: return byte - 0x41 + 10
        default: return nil
        }
    }
}

/// Non-PII cross-process anchor produced by `InputSessionWorker` and validated
/// independently by `SurfaceReadWorker` before traversing the target window.
public struct SurfaceReadAnchor: Codable, Equatable {
    public var application: ApplicationIdentity
    public var sessionIdentity: WorkerSurfaceIdentity
    public var privateState: String
    public var focusAbsent: Bool
    public var focusRole: String?
    public var focusSubrole: String?
    public var windowBounds: QuantizedBounds?
    public var focusedBounds: QuantizedBounds?
    public var windowTitleHmac: String?
    /// Verified CoreGraphics window ID resolved only when visual fallback is authorized.
    public var cgWindowId: UInt32?
    /// Engine-assigned authorization epoch fence; nil on worker-emitted anchors.
    public var stamp: CaptureStamp?

    public init(
        application: ApplicationIdentity,
        sessionIdentity: WorkerSurfaceIdentity,
        privateState: String,
        focusAbsent: Bool,
        focusRole: String? = nil,
        focusSubrole: String? = nil,
        windowBounds: QuantizedBounds? = nil,
        focusedBounds: QuantizedBounds? = nil,
        windowTitleHmac: String? = nil,
        cgWindowId: UInt32? = nil,
        stamp: CaptureStamp? = nil
    ) {
        self.application = application
        self.sessionIdentity = sessionIdentity
        self.privateState = privateState
        self.focusAbsent = focusAbsent
        self.focusRole = focusRole
        self.focusSubrole = focusSubrole
        self.windowBounds = windowBounds
        self.focusedBounds = focusedBounds
        self.windowTitleHmac = windowTitleHmac
        self.cgWindowId = cgWindowId
        self.stamp = stamp
    }
}

/// Private IPC request sent from parent `SurfaceWorkerManager` to `SurfaceReadWorker`.
public struct SurfaceReadTicket: Codable, Equatable {
    public var token: String
    public var policyRevision: Int64
    public var captureEpoch: Int64
    public var policy: CapturePolicy
    public var anchor: SurfaceReadAnchor
    public var deadlineMonotonicMs: Int64
    public var maxNodes: Int
    public var maxTextUnits: Int
    public var debugRequestId: Int64? = nil

    public init(
        token: String,
        policyRevision: Int64,
        captureEpoch: Int64,
        policy: CapturePolicy,
        anchor: SurfaceReadAnchor,
        deadlineMonotonicMs: Int64,
        maxNodes: Int,
        maxTextUnits: Int,
        debugRequestId: Int64? = nil
    ) {
        self.token = token
        self.policyRevision = policyRevision
        self.captureEpoch = captureEpoch
        self.policy = policy
        self.anchor = anchor
        self.deadlineMonotonicMs = deadlineMonotonicMs
        self.maxNodes = maxNodes
        self.maxTextUnits = maxTextUnits
        self.debugRequestId = debugRequestId
    }
}

/// Private IPC response emitted by `SurfaceReadWorker` to parent `SurfaceWorkerManager`.
public struct SurfaceReadResponse: Codable {
    public var token: String
    public var application: ApplicationIdentity?
    public var sessionIdentity: WorkerSurfaceIdentity?
    public var surface: SurfaceReadResult?
    public var surfaceFailure: SurfaceReadFailure?
    public var anchorDrifted: Bool?
    public var privateWindowBlocked: Bool?
    public var secureInputDetected: Bool?
    public var reason: String?
    public var diagnostic: ReadDiagnostic?
    public var captureStartMs: Int64
    public var captureEndMs: Int64

    public init(
        token: String,
        application: ApplicationIdentity? = nil,
        sessionIdentity: WorkerSurfaceIdentity? = nil,
        surface: SurfaceReadResult? = nil,
        surfaceFailure: SurfaceReadFailure? = nil,
        anchorDrifted: Bool? = nil,
        privateWindowBlocked: Bool? = nil,
        secureInputDetected: Bool? = nil,
        reason: String? = nil,
        diagnostic: ReadDiagnostic? = nil,
        captureStartMs: Int64,
        captureEndMs: Int64
    ) {
        self.token = token
        self.application = application
        self.sessionIdentity = sessionIdentity
        self.surface = surface
        self.surfaceFailure = surfaceFailure
        self.anchorDrifted = anchorDrifted
        self.privateWindowBlocked = privateWindowBlocked
        self.secureInputDetected = secureInputDetected
        self.reason = reason
        self.diagnostic = diagnostic
        self.captureStartMs = captureStartMs
        self.captureEndMs = captureEndMs
    }

    /// Validates that a returned surface carries no failure/security flags and
    /// matches policy caps, anchor identity, application identity, node
    /// observation timestamps, total UTF-16 budget, and visual OCR provenance gates.
    public func validSurface(
        policy: CapturePolicy,
        expectedApplication: ApplicationIdentity,
        expectedIdentity: WorkerSurfaceIdentity,
        expectedFocusAbsent: Bool = false,
        expectedPrivateState: String = "normal",
        adapterSpec: AppAdapterSpec? = nil
    ) -> Bool {
        guard surfaceFailure == nil,
              reason == nil,
              diagnostic == nil,
              anchorDrifted != true,
              privateWindowBlocked != true,
              secureInputDetected != true,
              application == expectedApplication,
              let sessionIdentity, sessionIdentity == expectedIdentity,
              let surface, policy.captureScope == surface.scope,
              surface.source == "ax.tree" || surface.source == "vision.ocr",
              surface.surfaceId == expectedIdentity.surfaceId,
              captureStartMs >= 0, captureEndMs >= captureStartMs,
              surface.nodes.count <= (policy.maxTreeNodes ?? 64), surface.nodes.count <= 96,
              surface.nodes.allSatisfy({ $0.observedAtMs >= captureStartMs && $0.observedAtMs <= captureEndMs }) else {
            return false
        }
        if surface.source == "vision.ocr" {
            let spec = adapterSpec ?? AppAdapterRegistry.shared.adapter(for: expectedApplication.applicationId).spec
            guard expectedFocusAbsent,
                  surface.scope == "window",
                  expectedPrivateState == "normal",
                  ApplicationPolicy.allowsVisualFallback(
                      expectedApplication.applicationId,
                      privateState: expectedPrivateState,
                      isBrowserCandidate: expectedPrivateState == "user-authorized",
                      surfaceMode: spec.surfaceMode,
                      blockPrivateWindows: spec.blockPrivateWindows,
                      policy: policy
                  ) else {
                return false
            }
        }
        var remaining = min(8192, max(0, policy.maxTextCodeUnits))
        for node in surface.nodes {
            let units = node.text?.utf16.count ?? 0
            guard units <= remaining else { return false }
            remaining -= units
        }
        return true
    }
}

/// Non-reentrant synchronous launch result returned by `CollectorEnvironment.launchSurface(_:)`.
/// `launchSurface` must NEVER synchronously invoke `CollectorEngine.completeSurface(_:)`.
public enum SurfaceLaunchOutcome: Equatable, Sendable {
    case launched
    case deferredReaping
    case failed
}
