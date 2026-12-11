import Foundation
import HistoryContract

/// Pure-value snapshot and unavailable-state deduplicator.
/// Compares typed exact-UTF-16 fingerprints and validates wire-ignored fields in
/// pure Swift so unchanged polls avoid full JSON Schema `oneOf` re-encoding on
/// the hot path while invalid payloads still pass through unhidden to the
/// transport validator.
struct SnapshotDeduplicator {
    private static let maxSafeInt: Int64 = 9_007_199_254_740_991
    static let geometryJitterTolerancePt: Double = 4.0
    static let geometryOnlyCooldownMs: Int64 = 2_000

    private struct TextFingerprint: Equatable {
        let target: WireTarget
        let stamp: CaptureStamp
        let nodeId: ExactUTF16String
        let source: ExactUTF16String
        let scope: ExactUTF16String
        let text: ExactUTF16String
        let rangeStart: Int
        let rangeLength: Int
        let rangeBasis: ExactUTF16String
        let totalLength: Int?
        let selection: TextSelection?
        let complete: Bool
        let truncated: Bool
        let missingReasons: [ExactUTF16String]
        let gate: ContentGate
    }

    private struct SurfaceNodeSemanticFingerprint: Equatable {
        let id: ExactUTF16String
        let parentId: ExactUTF16String?
        let role: ExactUTF16String
        let text: ExactUTF16String?
        let hasBounds: Bool
        let hasBoundsObservedAtMs: Bool
        let axRole: ExactUTF16String?
        let focused: Bool?
    }

    private struct SurfaceSemanticFingerprint: Equatable {
        let target: WireTarget
        let stamp: CaptureStamp
        let focusAbsent: Bool
        let surfaceId: ExactUTF16String
        let source: ExactUTF16String
        let scope: ExactUTF16String
        let nodes: [SurfaceNodeSemanticFingerprint]
        let hasGeometry: Bool
        let coordinateSpace: ExactUTF16String?
        let complete: Bool
        let truncated: Bool
        let missingReasons: [ExactUTF16String]
        let gate: ContentGate
    }

    private struct SurfaceFingerprint: Equatable {
        let semantic: SurfaceSemanticFingerprint
        let windowSize: SurfaceWindowSize?
        let nodeBounds: [SurfaceBounds?]
    }

    private struct SelectionFingerprint: Equatable {
        let target: WireTarget
        let stamp: CaptureStamp
        let surfaceId: ExactUTF16String
        let source: ExactUTF16String
        let text: ExactUTF16String
        let rangeStart: Int
        let truncated: Bool
        let missingReasons: [ExactUTF16String]
        let gate: ContentGate
    }

    private struct UnavailableFingerprint: Equatable {
        let target: WireTarget
        let stamp: CaptureStamp
        let unresolved: ExactUTF16String
        let reason: ExactUTF16String?
        let diagnostic: ReadDiagnostic?
        let provider: ExactApplicationIdentity?
        let enablement: AXEnablementResult?
        let privateState: ExactUTF16String?
        let observerStatus: ExactUTF16String?
        let focusAbsent: Bool?
        let surfaceFailure: SurfaceReadFailure?
    }

    enum SurfaceDecision: Equatable {
        case skip
        case emit(rebaseDiffToFull: Bool)
    }

    private var lastText: TextFingerprint?
    private var lastSurface: SurfaceFingerprint?
    private var lastSelection: SelectionFingerprint?
    private var textHadNonblank = false
    private var selectionHadNonblank = false
    private var lastSurfaceRevision: Int64?
    private var lastGeometryOnlyEmitMs: Int64?
    private var lastUnavailable: UnavailableFingerprint?

    mutating func clearSnapshots() {
        lastText = nil
        lastSurface = nil
        lastSelection = nil
        lastSurfaceRevision = nil
        lastGeometryOnlyEmitMs = nil
        textHadNonblank = false
        selectionHadNonblank = false
    }

    @discardableResult
    mutating func clearTextChannel() -> Bool {
        let had = lastText != nil
        lastText = nil
        textHadNonblank = false
        return had
    }

    @discardableResult
    mutating func clearSurfaceChannel() -> Bool {
        let had = lastSurface != nil
        lastSurface = nil
        lastSurfaceRevision = nil
        lastGeometryOnlyEmitMs = nil
        return had
    }

    mutating func resetGeometryCooldown() {
        lastGeometryOnlyEmitMs = nil
    }

    @discardableResult
    mutating func clearSelectionChannel() -> Bool {
        let had = lastSelection != nil
        lastSelection = nil
        selectionHadNonblank = false
        return had
    }

    mutating func clearUnavailable() {
        lastUnavailable = nil
    }

    // MARK: - Text & Selection Channels

    mutating func shouldEmitText(
        instanceId: String = "instance",
        nextSeq: Int64 = 1,
        target: WireTarget,
        stamp: CaptureStamp,
        nodeId: String,
        fixture: Bool,
        read: TextRead,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        buildExactMessage: (() -> JSONValue)? = nil
    ) -> Bool {
        let source = fixture ? "fixture" : read.source
        let scope = read.complete ? "field" : "accessible-range"
        let fingerprint: TextFingerprint?
        if Self.isValidTextSnapshot(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: stamp,
            nodeId: nodeId,
            source: source,
            scope: scope,
            read: read,
            captureStartMs: captureStartMs,
            captureEndMs: captureEndMs,
            monotonicMs: monotonicMs,
            gate: gate,
            buildExactMessage: buildExactMessage
        ) {
            fingerprint = TextFingerprint(
                target: target,
                stamp: stamp,
                nodeId: ExactUTF16String(nodeId),
                source: ExactUTF16String(source),
                scope: ExactUTF16String(scope),
                text: ExactUTF16String(read.text),
                rangeStart: read.rangeStart,
                rangeLength: read.text.utf16.count,
                rangeBasis: ExactUTF16String(read.rangeBasis),
                totalLength: read.totalLength,
                selection: read.selection,
                complete: read.complete,
                truncated: read.truncated,
                missingReasons: read.missingReasons.map(ExactUTF16String.init),
                gate: gate
            )
        } else {
            fingerprint = nil
        }

        let confirmsBlank = read.complete && read.rangeBasis == "prefix" && read.rangeStart == 0 &&
            read.totalLength == read.text.utf16.count && !read.truncated && read.missingReasons.isEmpty
        return Self.decideTextOrSelection(
            fingerprint,
            text: read.text,
            confirmsBlank: confirmsBlank,
            previous: &lastText,
            hadNonblank: &textHadNonblank
        )
    }

    mutating func shouldEmitSelection(
        instanceId: String = "instance",
        nextSeq: Int64 = 1,
        target: WireTarget,
        stamp: CaptureStamp,
        surfaceId: String,
        fixture: Bool,
        selection: SelectionReadResult,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        buildExactMessage: (() -> JSONValue)? = nil
    ) -> Bool {
        let source = fixture ? "fixture" : selection.source
        let fingerprint: SelectionFingerprint?
        if Self.isValidSelectionSnapshot(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: stamp,
            surfaceId: surfaceId,
            source: source,
            selection: selection,
            captureStartMs: captureStartMs,
            captureEndMs: captureEndMs,
            monotonicMs: monotonicMs,
            gate: gate,
            buildExactMessage: buildExactMessage
        ) {
            fingerprint = SelectionFingerprint(
                target: target,
                stamp: stamp,
                surfaceId: ExactUTF16String(surfaceId),
                source: ExactUTF16String(source),
                text: ExactUTF16String(selection.text),
                rangeStart: selection.rangeStart,
                truncated: selection.truncated,
                missingReasons: selection.missingReasons.map(ExactUTF16String.init),
                gate: gate
            )
        } else {
            fingerprint = nil
        }

        let confirmsBlank = !selection.truncated && selection.missingReasons.allSatisfy { ["selection-only", "non-atomic"].contains($0) }
        return Self.decideTextOrSelection(
            fingerprint,
            text: selection.text,
            confirmsBlank: confirmsBlank,
            previous: &lastSelection,
            hadNonblank: &selectionHadNonblank
        )
    }

    /// Only known-complete blank evidence may be omitted or consume a clear.
    /// Partial empty ranges do not prove an empty field/selection. Keep original
    /// strings and allow one blank after nonblank evidence in this identity epoch.
    private static func decideTextOrSelection<Fingerprint: Equatable>(
        _ current: Fingerprint?,
        text: String,
        confirmsBlank: Bool,
        previous: inout Fingerprint?,
        hadNonblank: inout Bool
    ) -> Bool {
        guard let current else {
            // Invalid payloads still reach the output validator, never the filter.
            previous = nil
            hadNonblank = false
            return true
        }
        let nonblank = text.unicodeScalars.contains { !$0.properties.isWhitespace }
        let changed = current != previous
        previous = current
        if !nonblank && confirmsBlank {
            let clear = hadNonblank
            hadNonblank = false
            return clear
        }
        if nonblank { hadNonblank = true }
        return changed
    }

    // MARK: - Surface Channel

    mutating func decideSurface(
        instanceId: String = "instance",
        nextSeq: Int64 = 1,
        target: WireTarget,
        stamp: CaptureStamp,
        focusAbsent: Bool,
        fixture: Bool,
        surface: SurfaceReadResult,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        motionActive: Bool = false,
        buildExactMessage: (() -> JSONValue)? = nil
    ) -> SurfaceDecision {
        let source = fixture ? "fixture" : surface.source
        let current: SurfaceFingerprint?
        if Self.isValidSurfaceSnapshot(
            instanceId: instanceId,
            nextSeq: nextSeq,
            target: target,
            stamp: stamp,
            source: source,
            surface: surface,
            captureStartMs: captureStartMs,
            captureEndMs: captureEndMs,
            monotonicMs: monotonicMs,
            gate: gate,
            buildExactMessage: buildExactMessage
        ) {
            current = SurfaceFingerprint(
                semantic: SurfaceSemanticFingerprint(
                    target: target,
                    stamp: stamp,
                    focusAbsent: focusAbsent,
                    surfaceId: ExactUTF16String(surface.surfaceId),
                    source: ExactUTF16String(source),
                    scope: ExactUTF16String(surface.scope),
                    nodes: surface.nodes.map { node in
                        SurfaceNodeSemanticFingerprint(
                            id: ExactUTF16String(node.id),
                            parentId: node.parentId.map(ExactUTF16String.init),
                            role: ExactUTF16String(node.role),
                            text: node.text.map(ExactUTF16String.init),
                            hasBounds: node.bounds != nil,
                            hasBoundsObservedAtMs: node.boundsObservedAtMs != nil,
                            axRole: node.axRole.map(ExactUTF16String.init),
                            focused: node.focused
                        )
                    },
                    hasGeometry: surface.geometry != nil,
                    coordinateSpace: surface.geometry.map { ExactUTF16String($0.coordinateSpace) },
                    complete: surface.complete,
                    truncated: surface.truncated,
                    missingReasons: surface.missingReasons.map(ExactUTF16String.init),
                    gate: gate
                ),
                windowSize: surface.geometry?.windowSize,
                nodeBounds: surface.nodes.map(\.bounds)
            )
        } else {
            current = nil
        }

        if let current, let last = lastSurface {
            if current == last {
                return .skip
            }
            if !fixture, current.semantic == last.semantic {
                // Pure geometry-only shift (same nodes, roles, focus, and text):
                // suppress mid-motion frames, micro-jitter (<= 4pt without advancing
                // baseline to prevent silent drift), and rapid repeated layout updates.
                if motionActive {
                    return .skip
                }
                let delta = Self.maxGeometryDelta(from: last, to: current)
                if delta <= Self.geometryJitterTolerancePt {
                    return .skip
                }
                if let lastGeoMs = lastGeometryOnlyEmitMs,
                   monotonicMs >= lastGeoMs,
                   monotonicMs - lastGeoMs < Self.geometryOnlyCooldownMs {
                    return .skip
                }
                let rebase = surface.mode == "diff" && surface.baseRevision != lastSurfaceRevision
                lastSurface = current
                lastSurfaceRevision = surface.revision
                lastGeometryOnlyEmitMs = monotonicMs
                return .emit(rebaseDiffToFull: rebase)
            }
        }
        // Only a valid diff may become full; never repair malformed evidence.
        // Skipped worker revisions were never emitted.
        let rebase = current != nil && surface.mode == "diff" && surface.baseRevision != lastSurfaceRevision
        lastSurface = current
        lastSurfaceRevision = current == nil ? nil : surface.revision
        lastGeometryOnlyEmitMs = nil
        return .emit(rebaseDiffToFull: rebase)
    }

    private static func maxGeometryDelta(from prior: SurfaceFingerprint, to current: SurfaceFingerprint) -> Double {
        var maxDelta: Double = 0
        func absorb(_ a: Double, _ b: Double) -> Bool {
            let diff = abs(a - b)
            guard diff.isFinite else { return false }
            if diff > maxDelta { maxDelta = diff }
            return true
        }
        if let pSize = prior.windowSize, let cSize = current.windowSize {
            guard absorb(pSize.width, cSize.width), absorb(pSize.height, cSize.height) else {
                return .infinity
            }
        } else if prior.windowSize != current.windowSize {
            return .infinity
        }
        guard prior.nodeBounds.count == current.nodeBounds.count else { return .infinity }
        for (pBounds, cBounds) in zip(prior.nodeBounds, current.nodeBounds) {
            switch (pBounds, cBounds) {
            case (nil, nil):
                continue
            case let (p?, c?):
                guard absorb(p.x, c.x), absorb(p.y, c.y), absorb(p.width, c.width), absorb(p.height, c.height) else {
                    return .infinity
                }
            default:
                return .infinity
            }
        }
        return maxDelta
    }

    // MARK: - Repeated Unavailable State

    func isDuplicateUnavailable(
        target: WireTarget,
        stamp: CaptureStamp,
        result: ReadResult,
        unresolved: String,
        providerApplicationId: String?
    ) -> Bool {
        guard let current = Self.unavailableFingerprint(
            target: target,
            stamp: stamp,
            result: result,
            unresolved: unresolved,
            providerApplicationId: providerApplicationId
        ) else { return false }
        return current == lastUnavailable
    }

    mutating func rememberUnavailable(
        target: WireTarget,
        stamp: CaptureStamp,
        result: ReadResult,
        unresolved: String,
        providerApplicationId: String?
    ) {
        lastUnavailable = Self.unavailableFingerprint(
            target: target,
            stamp: stamp,
            result: result,
            unresolved: unresolved,
            providerApplicationId: providerApplicationId
        )
    }

    private static func unavailableFingerprint(
        target: WireTarget,
        stamp: CaptureStamp,
        result: ReadResult,
        unresolved: String,
        providerApplicationId: String?
    ) -> UnavailableFingerprint? {
        // Invalid/mismatched diagnostic identity must not become a stable nil-app
        // state. Keep reporting it, without retaining any unbounded provider data.
        var provider: ApplicationIdentity?
        if let app = result.diagnosticApplication {
            guard providerApplicationId != nil else { return nil }
            provider = app
        }
        guard result.privateState == nil || ["normal", "user-authorized"].contains(result.privateState!),
              result.observerStatus == nil || ["unavailable", "best-effort"].contains(result.observerStatus!) else {
            return nil
        }
        return UnavailableFingerprint(
            target: target,
            stamp: stamp,
            unresolved: ExactUTF16String(unresolved),
            reason: result.reason.map(ExactUTF16String.init),
            diagnostic: result.diagnostic,
            provider: provider.map(ExactApplicationIdentity.init),
            enablement: result.enablement,
            privateState: result.privateState.map(ExactUTF16String.init),
            observerStatus: result.observerStatus.map(ExactUTF16String.init),
            focusAbsent: result.focusAbsent,
            surfaceFailure: result.surfaceFailure
        )
    }

    // MARK: - Pure-Swift Wire Validity Checks (Zero JSON Schema Exception Overhead)

    private static func isSafeInt(_ value: Int64, min: Int64 = 0) -> Bool {
        value >= min && value <= maxSafeInt
    }

    private static func isValidString(_ value: String, maxUnits: Int = 128, minUnits: Int = 1) -> Bool {
        let count = value.utf16.count
        return count >= minUnits && count <= maxUnits
    }

    private static func decimalDigitCount(_ value: Int64) -> Int {
        var n = value
        var digits = 1
        while n >= 10 {
            n /= 10
            digits += 1
        }
        return digits
    }

    /// Exact UTF-8 JSON string byte length under `JSONEncoder` (`.withoutEscapingSlashes`),
    /// computed in O(N) with zero heap allocations.
    private static func encodedJSONStringByteCount(_ value: String) -> Int {
        var bytes = 2 // opening and closing quotes
        for b in value.utf8 {
            switch b {
            case 0x22, 0x5C, 0x08, 0x0C, 0x0A, 0x0D, 0x09:
                bytes += 2
            case 0x00..<0x20:
                bytes += 6 // \u00xx
            default:
                bytes += 1
            }
        }
        return bytes
    }

    /// Conservative O(N) encoded byte upper bound for the outer Observation
    /// envelope, TargetRef, Stamp, and ContentGate.
    private static func resolvedEnvelopeUpperBoundBytes(
        instanceId: String,
        target: WireTarget,
        gate: ContentGate
    ) -> Int {
        var bytes = 768 // proven worst-case outer envelope + TargetRef + Stamp + ContentGate + newline is 632 bytes
        bytes += encodedJSONStringByteCount(instanceId) * 2 // instanceId + eventId prefix
        if case let .resolved(deviceId, osSessionId, desktopId, app, windowId, _) = target {
            bytes += encodedJSONStringByteCount(deviceId)
            bytes += encodedJSONStringByteCount(osSessionId)
            bytes += encodedJSONStringByteCount(desktopId)
            bytes += encodedJSONStringByteCount(app.applicationId)
            bytes += encodedJSONStringByteCount(app.processStartTime)
            bytes += encodedJSONStringByteCount(windowId)
        }
        bytes += encodedJSONStringByteCount(gate.secure.value)
        bytes += encodedJSONStringByteCount(gate.privateState.value)
        return bytes
    }

    /// Enforces `ContractLimits.maxFrameBytes` (65,536 bytes including trailing `\n`).
    /// Small frames pass in zero-alloc O(N); only frames whose conservative upper
    /// bound exceeds 65,536 bytes fall back to exact canonical byte measurement.
    private static func fitsMaxFrameBytes(
        conservativeUpperBound: Int,
        buildExactMessage: (() -> JSONValue)?
    ) -> Bool {
        if conservativeUpperBound <= ContractLimits.maxFrameBytes {
            return true
        }
        guard let buildExactMessage,
              let canonical = try? buildExactMessage().canonicalData() else {
            return false
        }
        return canonical.count + 1 <= ContractLimits.maxFrameBytes
    }

    private static func isValidAXRole(_ role: String) -> Bool {
        let utf8 = role.utf8
        guard utf8.count >= 3, utf8.count <= 64 else { return false }
        var iter = utf8.makeIterator()
        guard iter.next() == 0x41, iter.next() == 0x58 else { return false } // "AX"
        while let b = iter.next() {
            let isDigit = b >= 0x30 && b <= 0x39
            let isUpper = b >= 0x41 && b <= 0x5A
            let isLower = b >= 0x61 && b <= 0x7A
            guard isDigit || isUpper || isLower else { return false }
        }
        return true
    }

    private static func isValidResolvedEnvelope(
        instanceId: String,
        nextSeq: Int64,
        target: WireTarget,
        stamp: CaptureStamp,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate
    ) -> Bool {
        guard case let .resolved(deviceId, osSessionId, desktopId, app, windowId, windowGeneration) = target else {
            return false
        }
        guard isValidString(instanceId),
              isSafeInt(nextSeq, min: 1),
              instanceId.utf16.count + 1 + decimalDigitCount(nextSeq) <= 128,
              isValidString(deviceId), isValidString(osSessionId), isValidString(desktopId),
              isValidString(app.processStartTime), isValidString(app.applicationId, maxUnits: 256),
              isValidString(windowId), app.processId >= 1,
              isSafeInt(windowGeneration),
              isSafeInt(stamp.captureEpoch), isSafeInt(stamp.foregroundGeneration),
              isSafeInt(stamp.focusGeneration), isSafeInt(stamp.policyRevision, min: 1),
              isSafeInt(captureStartMs), isSafeInt(captureEndMs), captureEndMs >= captureStartMs,
              isSafeInt(monotonicMs),
              (gate.secure.value == "safe" || gate.secure.value == "not-declared-sensitive"),
              (gate.privateState.value == "normal" || gate.privateState.value == "user-authorized"),
              gate.policyRevision == stamp.policyRevision else {
            return false
        }
        return true
    }

    private static func isValidCoverage(complete: Bool, truncated: Bool, missingReasons: [String]) -> Bool {
        guard missingReasons.count <= 16,
              missingReasons.allSatisfy({ isValidString($0, maxUnits: 128) }) else {
            return false
        }
        if complete { return !truncated && missingReasons.isEmpty }
        return !missingReasons.isEmpty
    }

    private static func isValidTextSnapshot(
        instanceId: String,
        nextSeq: Int64,
        target: WireTarget,
        stamp: CaptureStamp,
        nodeId: String,
        source: String,
        scope: String,
        read: TextRead,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        buildExactMessage: (() -> JSONValue)?
    ) -> Bool {
        guard isValidResolvedEnvelope(instanceId: instanceId, nextSeq: nextSeq, target: target, stamp: stamp, captureStartMs: captureStartMs, captureEndMs: captureEndMs, monotonicMs: monotonicMs, gate: gate),
              isValidString(nodeId),
              ["fixture", "ax.value", "ax.range", "ax.marker", "uia.value", "uia.text"].contains(source),
              ["field", "accessible-range"].contains(scope),
              isValidCoverage(complete: read.complete, truncated: read.truncated, missingReasons: read.missingReasons) else {
            return false
        }
        let textUnits = read.text.utf16.count
        guard textUnits <= 8_192,
              read.rangeStart >= 0, Int64(read.rangeStart) <= maxSafeInt,
              Int64(textUnits) <= maxSafeInt - Int64(read.rangeStart) else {
            return false
        }
        if let total = read.totalLength {
            guard total >= 0, Int64(total) <= maxSafeInt,
                  Int64(read.rangeStart) + Int64(textUnits) <= Int64(total) else { return false }
        }
        if scope == "field" && read.complete && (read.rangeStart != 0 || read.totalLength != textUnits) {
            return false
        }
        if let selection = read.selection {
            guard selection.start >= 0, selection.length >= 0, selection.length <= 8_192,
                  Int64(selection.start) <= maxSafeInt,
                  Int64(selection.length) <= maxSafeInt - Int64(selection.start) else { return false }
            if let total = read.totalLength, Int64(selection.start) + Int64(selection.length) > Int64(total) {
                return false
            }
        }
        if read.rangeBasis == "prefix" {
            guard read.rangeStart == 0 else { return false }
        } else if read.rangeBasis == "visible" {
            guard ["fixture", "ax.range", "ax.marker", "uia.text"].contains(source),
                  scope == "accessible-range", !read.complete,
                  let total = read.totalLength,
                  read.missingReasons.contains("visible-range-only"),
                  read.rangeStart <= total, textUnits <= total - read.rangeStart,
                  total == 0 || textUnits > 0 else { return false }
            let end = Int64(read.rangeStart) + Int64(textUnits)
            guard end <= maxSafeInt else { return false }
            if let selection = read.selection {
                guard Int64(selection.start) >= Int64(read.rangeStart),
                      Int64(selection.start) <= end,
                      Int64(selection.length) <= end - Int64(selection.start) else { return false }
            }
        } else {
            return false
        }
        var upperBytes = resolvedEnvelopeUpperBoundBytes(instanceId: instanceId, target: target, gate: gate)
        upperBytes += 640 + encodedJSONStringByteCount(nodeId) + encodedJSONStringByteCount(read.text)
        for reason in read.missingReasons { upperBytes += 4 + encodedJSONStringByteCount(reason) }
        return fitsMaxFrameBytes(conservativeUpperBound: upperBytes, buildExactMessage: buildExactMessage)
    }

    private static func isValidSelectionSnapshot(
        instanceId: String,
        nextSeq: Int64,
        target: WireTarget,
        stamp: CaptureStamp,
        surfaceId: String,
        source: String,
        selection: SelectionReadResult,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        buildExactMessage: (() -> JSONValue)?
    ) -> Bool {
        let textUnits = selection.text.utf16.count
        guard isValidResolvedEnvelope(instanceId: instanceId, nextSeq: nextSeq, target: target, stamp: stamp, captureStartMs: captureStartMs, captureEndMs: captureEndMs, monotonicMs: monotonicMs, gate: gate),
              isValidString(surfaceId),
              ["ax.range", "ax.marker", "uia.text", "fixture"].contains(source),
              textUnits <= 8_192,
              selection.rangeStart >= 0, Int64(selection.rangeStart) <= maxSafeInt,
              Int64(textUnits) <= maxSafeInt - Int64(selection.rangeStart),
              isValidCoverage(complete: false, truncated: selection.truncated, missingReasons: selection.missingReasons),
              selection.missingReasons.contains("selection-only") else {
            return false
        }
        var upperBytes = resolvedEnvelopeUpperBoundBytes(instanceId: instanceId, target: target, gate: gate)
        upperBytes += 400 + encodedJSONStringByteCount(surfaceId) + encodedJSONStringByteCount(selection.text)
        for reason in selection.missingReasons { upperBytes += 4 + encodedJSONStringByteCount(reason) }
        return fitsMaxFrameBytes(conservativeUpperBound: upperBytes, buildExactMessage: buildExactMessage)
    }

    private static func isValidSurfaceSnapshot(
        instanceId: String,
        nextSeq: Int64,
        target: WireTarget,
        stamp: CaptureStamp,
        source: String,
        surface: SurfaceReadResult,
        captureStartMs: Int64,
        captureEndMs: Int64,
        monotonicMs: Int64,
        gate: ContentGate,
        buildExactMessage: (() -> JSONValue)?
    ) -> Bool {
        guard isValidResolvedEnvelope(instanceId: instanceId, nextSeq: nextSeq, target: target, stamp: stamp, captureStartMs: captureStartMs, captureEndMs: captureEndMs, monotonicMs: monotonicMs, gate: gate),
              isValidString(surface.surfaceId),
              isSafeInt(surface.revision, min: 1),
              ["ax.tree", "uia.tree", "vision.ocr", "fixture"].contains(source),
              ["region", "window"].contains(surface.scope),
              source != "vision.ocr" || surface.scope == "window",
              ["full", "diff"].contains(surface.mode),
              surface.nodes.count <= 96,
              isValidCoverage(complete: surface.complete, truncated: surface.truncated, missingReasons: surface.missingReasons) else {
            return false
        }
        if let geometry = surface.geometry {
            guard geometry.isValid,
                  isSafeInt(geometry.observedAtMs),
                  geometry.observedAtMs >= captureStartMs,
                  geometry.observedAtMs <= captureEndMs else { return false }
        }
        var upperBytes = resolvedEnvelopeUpperBoundBytes(instanceId: instanceId, target: target, gate: gate)
        upperBytes += 640 + encodedJSONStringByteCount(surface.surfaceId)
        for reason in surface.missingReasons { upperBytes += 4 + encodedJSONStringByteCount(reason) }
        var focusedCount = 0
        var byID: [[UInt16]: SurfaceNodeRead] = [:]
        byID.reserveCapacity(surface.nodes.count)
        var textUnits = 0
        for node in surface.nodes {
            guard isValidString(node.id, maxUnits: 96),
                  ["text", "editable", "container", "terminal", "other"].contains(node.role),
                  isSafeInt(node.observedAtMs),
                  node.observedAtMs >= captureStartMs,
                  node.observedAtMs <= captureEndMs else { return false }
            if let parentId = node.parentId, !isValidString(parentId, maxUnits: 96) { return false }
            if let axRole = node.axRole, !isValidAXRole(axRole) { return false }
            guard (node.bounds == nil) == (node.boundsObservedAtMs == nil) else { return false }
            if let bounds = node.bounds {
                guard bounds.isValid, surface.geometry != nil,
                      let observed = node.boundsObservedAtMs,
                      isSafeInt(observed),
                      observed >= captureStartMs, observed <= captureEndMs else { return false }
            }
            if node.focused == true {
                focusedCount += 1
                guard focusedCount <= 1 else { return false }
            }
            if let text = node.text {
                let units = text.utf16.count
                guard units <= 8_192 else { return false }
                textUnits += units
                guard textUnits <= 8_192 else { return false }
            }
            let key = Array(node.id.utf16)
            guard byID[key] == nil else { return false }
            byID[key] = node
            upperBytes += 304 + encodedJSONStringByteCount(node.id)
            if let parentId = node.parentId { upperBytes += encodedJSONStringByteCount(parentId) }
            if let axRole = node.axRole { upperBytes += encodedJSONStringByteCount(axRole) }
            if let text = node.text { upperBytes += encodedJSONStringByteCount(text) }
        }
        for node in surface.nodes {
            var seen: Set<[UInt16]> = [Array(node.id.utf16)]
            var parentKey = node.parentId.map { Array($0.utf16) }
            while let key = parentKey {
                guard !seen.contains(key), let ancestor = byID[key] else { return false }
                seen.insert(key)
                parentKey = ancestor.parentId.map { Array($0.utf16) }
            }
        }
        if surface.mode == "diff" {
            guard let base = surface.baseRevision,
                  isSafeInt(base, min: 1),
                  base < surface.revision,
                  surface.added.count <= 96, surface.updated.count <= 96, surface.removed.count <= 96 else {
                return false
            }
            var changeKeys = Set<[UInt16]>()
            changeKeys.reserveCapacity(surface.added.count + surface.updated.count + surface.removed.count)
            for id in surface.added {
                guard isValidString(id, maxUnits: 96) else { return false }
                let key = Array(id.utf16)
                guard changeKeys.insert(key).inserted, byID[key] != nil else { return false }
                upperBytes += 4 + encodedJSONStringByteCount(id)
            }
            for id in surface.updated {
                guard isValidString(id, maxUnits: 96) else { return false }
                let key = Array(id.utf16)
                guard changeKeys.insert(key).inserted, byID[key] != nil else { return false }
                upperBytes += 4 + encodedJSONStringByteCount(id)
            }
            for id in surface.removed {
                guard isValidString(id, maxUnits: 96) else { return false }
                let key = Array(id.utf16)
                guard changeKeys.insert(key).inserted, byID[key] == nil else { return false }
                upperBytes += 4 + encodedJSONStringByteCount(id)
            }
            guard surface.complete || surface.removed.isEmpty else { return false }
        }
        return fitsMaxFrameBytes(conservativeUpperBound: upperBytes, buildExactMessage: buildExactMessage)
    }
}
