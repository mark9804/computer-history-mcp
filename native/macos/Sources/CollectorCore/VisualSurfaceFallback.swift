import Foundation

/// Platform-free window entry used to match a verified on-screen layer-0 window
/// owned by the target process without relying on private SPIs.
public struct CGWindowCandidate: Equatable, Sendable {
    public let windowId: UInt32
    public let ownerPID: Int32
    public let layer: Int
    public let bounds: QuantizedBounds
    public let title: String?

    public init(
        windowId: UInt32,
        ownerPID: Int32,
        layer: Int,
        bounds: QuantizedBounds,
        title: String? = nil
    ) {
        self.windowId = windowId
        self.ownerPID = ownerPID
        self.layer = layer
        self.bounds = bounds
        self.title = title
    }
}

/// Fail-closed resolver mapping an AX-anchored window `(pid, bounds, title)` to a
/// unique layer-0 `CGWindowID`. Ambiguous matches always return `nil`.
public enum CGWindowIdResolver {
    public static func resolve(
        pid: Int32,
        windowBounds: QuantizedBounds,
        windowTitle: String?,
        candidates: [CGWindowCandidate],
        tolerance: Int = 8
    ) -> UInt32? {
        let matched = candidates.filter { candidate in
            candidate.ownerPID == pid
                && candidate.layer == 0
                && candidate.bounds.matches(windowBounds, tolerance: tolerance)
        }
        if matched.count == 1 {
            return matched[0].windowId
        }
        if matched.count > 1,
           let normalizedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !normalizedTitle.isEmpty {
            let narrowed = matched.filter { candidate in
                candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedTitle
            }
            if narrowed.count == 1 {
                return narrowed[0].windowId
            }
        }
        return nil
    }
}

/// Pure structural classifier deciding whether an already-read AX window tree is
/// opaque (GPU-drawn chrome-only surface) and eligible for Layer 1 visual OCR.
public enum OpaqueSurfaceClassifier {
    public static let minWindowWidth: Double = 200
    public static let minWindowHeight: Double = 150
    public static let maxTitlebarTextY: Double = 44

    /// Counts readable non-root nodes beyond standard macOS window chrome and
    /// duplicate titlebar `AXStaticText` mirroring `AXWindow.title`.
    public static func interiorSemanticNodeCount(
        nodes: [SurfaceNodeRead],
        windowTitle: String?
    ) -> Int {
        let rootWindow = nodes.first(where: { $0.parentId == nil && $0.axRole == "AXWindow" })
            ?? (nodes.first?.axRole == "AXWindow" ? nodes.first : nil)
        let normalizedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootText = rootWindow?.text?.trimmingCharacters(in: .whitespacesAndNewlines)

        var count = 0
        for node in nodes {
            if let rootWindow, node.id == rootWindow.id {
                continue
            }
            if rootWindow == nil && node.parentId == nil && node.axRole == "AXWindow" {
                continue
            }
            guard let rawText = node.text else { continue }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Exclude top titlebar AXStaticText duplicating the window title.
            if node.axRole == "AXStaticText" {
                let inTitlebarBand = node.bounds == nil || node.bounds!.y <= maxTitlebarTextY
                if inTitlebarBand {
                    if let normalizedTitle, !normalizedTitle.isEmpty, trimmed == normalizedTitle {
                        continue
                    }
                    if let rootText, !rootText.isEmpty,
                       rootText == trimmed || rootText.hasPrefix(trimmed + " (") {
                        continue
                    }
                }
            }
            count += 1
        }
        return count
    }

    /// Benign non-fatal reasons that may appear on a genuinely opaque GPU window
    /// (zero interior controls). Any security pruning (`tree-security-pruned`,
    /// `node-security-excluded`), geometry drift (`geometry-window-moved`,
    /// `geometry-unavailable`), traversal budget exhaustion, or provider refusal
    /// MUST fail closed and block visual OCR.
    public static let benignOpaqueReasons: Set<String> = [
        "bounded-ax-tree",
        "tree-role-unsupported",
    ]

    /// Returns true only when the window is structurally opaque (no focused AX
    /// control, zero interior semantic AX nodes, non-trivial valid window area,
    /// and zero security-pruned or budget-aborted AX traversal reasons).
    /// Native OS sheets/dialogs (e.g. `NSSavePanel`) expose focused controls and
    /// interior AX nodes, so they stay automatically on pure AX with zero OCR.
    public static func shouldUseVisualFallback(
        nodes: [SurfaceNodeRead],
        focusAbsent: Bool,
        windowSize: SurfaceWindowSize?,
        windowTitle: String?,
        surfaceMode: SurfaceCaptureMode,
        missingReasons: [String] = []
    ) -> Bool {
        guard surfaceMode != .axOnly, focusAbsent else { return false }
        guard missingReasons.allSatisfy({ benignOpaqueReasons.contains($0) }) else {
            return false
        }
        guard let size = windowSize,
              size.isValid,
              size.width >= minWindowWidth, size.height >= minWindowHeight else {
            return false
        }
        return interiorSemanticNodeCount(nodes: nodes, windowTitle: windowTitle) == 0
    }
}

/// Diff outcome between consecutive `128x128` pt tile-hash grids for one window.
public enum TileDiffDecision: Equatable, Sendable {
    case unchanged
    case roi(paddedRectPt: SurfaceBounds, coreRectPt: SurfaceBounds, dirtyTileCount: Int, totalTileCount: Int)
    case fullWindow(dirtyTileCount: Int, totalTileCount: Int)
}

/// Compact per-window 64-bit FNV-1a tile-hash grid (~2-4 KB). Retains zero pixel
/// bytes and detects unchanged frames vs localized slider ROIs vs full redraws.
public struct TileHashGrid: Equatable, Sendable {
    public static let maxPixelDimension = 16_384
    public static let maxBytesPerPixel = 16
    public static let tileSizePt: Double = 128
    public static let maxGridDimension = 64
    public static let maxRoiAreaFraction: Double = 0.30
    public static let roiPaddingPt: Double = 16
    public static let roiCoreMarginPt: Double = 8
    public static let sampleStridePx = 4

    private static let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037
    private static let fnvPrime: UInt64 = 1_099_511_628_211

    public let cols: Int
    public let rows: Int
    public let windowWidthPt: Double
    public let windowHeightPt: Double
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let hashes: [UInt64]

    public init(
        cols: Int,
        rows: Int,
        windowWidthPt: Double,
        windowHeightPt: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        hashes: [UInt64]
    ) {
        self.cols = cols
        self.rows = rows
        self.windowWidthPt = windowWidthPt
        self.windowHeightPt = windowHeightPt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.hashes = hashes
    }

    public static func compute(
        pixelWidth: Int,
        pixelHeight: Int,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        windowWidthPt: Double,
        windowHeightPt: Double,
        bytes: [UInt8]
    ) -> TileHashGrid? {
        bytes.withUnsafeBufferPointer { buffer in
            compute(
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                bytesPerRow: bytesPerRow,
                bytesPerPixel: bytesPerPixel,
                windowWidthPt: windowWidthPt,
                windowHeightPt: windowHeightPt,
                buffer: buffer
            )
        }
    }

    public static func compute(
        pixelWidth: Int,
        pixelHeight: Int,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        windowWidthPt: Double,
        windowHeightPt: Double,
        buffer: UnsafeBufferPointer<UInt8>
    ) -> TileHashGrid? {
        guard pixelWidth > 0, pixelHeight > 0,
              pixelWidth <= maxPixelDimension, pixelHeight <= maxPixelDimension,
              bytesPerPixel >= 3, bytesPerPixel <= maxBytesPerPixel,
              windowWidthPt.isFinite, windowHeightPt.isFinite,
              windowWidthPt > 0, windowHeightPt > 0,
              windowWidthPt <= 1_000_000, windowHeightPt <= 1_000_000 else {
            return nil
        }
        let (minRowBytes, rowBytesOverflow) = pixelWidth.multipliedReportingOverflow(by: bytesPerPixel)
        guard !rowBytesOverflow, bytesPerRow >= minRowBytes else {
            return nil
        }
        let (prevRowsBytes, prevOverflow) = (pixelHeight - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (requiredBytes, totalOverflow) = prevRowsBytes.addingReportingOverflow(minRowBytes)
        guard !prevOverflow, !totalOverflow, buffer.count >= requiredBytes, let base = buffer.baseAddress else {
            return nil
        }

        let clampedColsDouble = min(Double(maxGridDimension), max(1.0, ceil(windowWidthPt / tileSizePt)))
        let clampedRowsDouble = min(Double(maxGridDimension), max(1.0, ceil(windowHeightPt / tileSizePt)))
        let cols = Int(clampedColsDouble)
        let rows = Int(clampedRowsDouble)
        var hashes = [UInt64](repeating: 0, count: rows * cols)
        let stridePx = max(1, sampleStridePx)
        let channelsToHash = min(4, bytesPerPixel)

        for row in 0..<rows {
            let yStart = (row * pixelHeight) / rows
            let yEnd = max(yStart + 1, ((row + 1) * pixelHeight) / rows)
            for col in 0..<cols {
                let xStart = (col * pixelWidth) / cols
                let xEnd = max(xStart + 1, ((col + 1) * pixelWidth) / cols)
                var hash = fnvOffsetBasis
                var y = yStart
                while y < yEnd {
                    let rowBase = y * bytesPerRow
                    var x = xStart
                    while x < xEnd {
                        let px = rowBase + x * bytesPerPixel
                        for ch in 0..<channelsToHash {
                            hash = (hash ^ UInt64(base[px + ch])) &* fnvPrime
                        }
                        x += stridePx
                    }
                    // Always include the rightmost pixel of the sampled row.
                    let lastX = xEnd - 1
                    if lastX >= xStart && (lastX - xStart) % stridePx != 0 {
                        let px = rowBase + lastX * bytesPerPixel
                        for ch in 0..<channelsToHash {
                            hash = (hash ^ UInt64(base[px + ch])) &* fnvPrime
                        }
                    }
                    y += stridePx
                }
                // Include bottom-right corner of the tile so 1-3px edge edits register.
                let lastRowBase = (yEnd - 1) * bytesPerRow + (xEnd - 1) * bytesPerPixel
                for ch in 0..<channelsToHash {
                    hash = (hash ^ UInt64(base[lastRowBase + ch])) &* fnvPrime
                }
                hashes[row * cols + col] = hash
            }
        }

        return TileHashGrid(
            cols: cols,
            rows: rows,
            windowWidthPt: windowWidthPt,
            windowHeightPt: windowHeightPt,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            hashes: hashes
        )
    }

    public func diff(against previous: TileHashGrid?) -> TileDiffDecision {
        let total = hashes.count
        guard cols > 0, rows > 0,
              let expectedCount = cols.multipliedReportingOverflow(by: rows).overflow ? nil : cols * rows,
              expectedCount == total,
              windowWidthPt.isFinite, windowHeightPt.isFinite,
              windowWidthPt > 0, windowHeightPt > 0,
              windowWidthPt <= 1_000_000, windowHeightPt <= 1_000_000,
              let previous,
              previous.cols == cols,
              previous.rows == rows,
              previous.hashes.count == total,
              previous.windowWidthPt.isFinite, previous.windowHeightPt.isFinite,
              abs(previous.windowWidthPt - windowWidthPt) <= 1.0,
              abs(previous.windowHeightPt - windowHeightPt) <= 1.0 else {
            return .fullWindow(dirtyTileCount: total, totalTileCount: total)
        }

        var dirtyCount = 0
        var minCol = cols
        var maxCol = -1
        var minRow = rows
        var maxRow = -1

        for row in 0..<rows {
            let offset = row * cols
            for col in 0..<cols {
                if hashes[offset + col] != previous.hashes[offset + col] {
                    dirtyCount += 1
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                }
            }
        }

        if dirtyCount == 0 {
            return .unchanged
        }

        let tileW = windowWidthPt / Double(cols)
        let tileH = windowHeightPt / Double(rows)
        let rawMinX = Double(minCol) * tileW
        let rawMinY = Double(minRow) * tileH
        let rawMaxX = Double(maxCol + 1) * tileW
        let rawMaxY = Double(maxRow + 1) * tileH
        let dirtyArea = max(0.0, rawMaxX - rawMinX) * max(0.0, rawMaxY - rawMinY)
        let windowArea = windowWidthPt * windowHeightPt
        let areaFraction = windowArea > 0 ? (dirtyArea / windowArea) : Double.infinity

        if !areaFraction.isFinite || areaFraction > Self.maxRoiAreaFraction {
            return .fullWindow(dirtyTileCount: dirtyCount, totalTileCount: total)
        }

        let coreMinX = max(0.0, rawMinX - Self.roiCoreMarginPt)
        let coreMinY = max(0.0, rawMinY - Self.roiCoreMarginPt)
        let coreMaxX = min(windowWidthPt, rawMaxX + Self.roiCoreMarginPt)
        let coreMaxY = min(windowHeightPt, rawMaxY + Self.roiCoreMarginPt)
        let coreRect = SurfaceBounds(
            x: coreMinX,
            y: coreMinY,
            width: max(0.0, coreMaxX - coreMinX),
            height: max(0.0, coreMaxY - coreMinY)
        )

        let padMinX = max(0.0, rawMinX - Self.roiPaddingPt)
        let padMinY = max(0.0, rawMinY - Self.roiPaddingPt)
        let padMaxX = min(windowWidthPt, rawMaxX + Self.roiPaddingPt)
        let padMaxY = min(windowHeightPt, rawMaxY + Self.roiPaddingPt)
        let paddedRect = SurfaceBounds(
            x: padMinX,
            y: padMinY,
            width: max(0.0, padMaxX - padMinX),
            height: max(0.0, padMaxY - padMinY)
        )

        return .roi(
            paddedRectPt: paddedRect,
            coreRectPt: coreRect,
            dirtyTileCount: dirtyCount,
            totalTileCount: total
        )
    }
}

/// Normalized OCR text observation relative to the recognized image (full window
/// or cropped ROI) using top-left `[0, 1]` coordinates.
public struct VisualOcrObservation: Equatable, Sendable {
    public let text: String
    public let normalizedTopLeftRect: SurfaceBounds
    public let confidence: Float

    public init(text: String, normalizedTopLeftRect: SurfaceBounds, confidence: Float = 1.0) {
        self.text = text
        self.normalizedTopLeftRect = normalizedTopLeftRect
        self.confidence = confidence
    }

    /// Converts Vision's bottom-left normalized `[0, 1]` bounding box to top-left origin.
    public init(text: String, visionBottomLeftRect: SurfaceBounds, confidence: Float = 1.0) {
        self.text = text
        self.confidence = confidence
        guard visionBottomLeftRect.x.isFinite,
              visionBottomLeftRect.y.isFinite,
              visionBottomLeftRect.width.isFinite,
              visionBottomLeftRect.height.isFinite,
              visionBottomLeftRect.width > 0,
              visionBottomLeftRect.height > 0 else {
            self.normalizedTopLeftRect = SurfaceBounds(x: 0, y: 0, width: 0, height: 0)
            return
        }
        let clampedX = max(0.0, min(1.0, visionBottomLeftRect.x))
        let clampedY = max(0.0, min(1.0, visionBottomLeftRect.y))
        let clampedW = max(0.0, min(1.0 - clampedX, visionBottomLeftRect.width))
        let clampedH = max(0.0, min(1.0 - clampedY, visionBottomLeftRect.height))
        let topY = max(0.0, min(1.0, 1.0 - (clampedY + clampedH)))
        self.normalizedTopLeftRect = SurfaceBounds(x: clampedX, y: topY, width: clampedW, height: clampedH)
    }
}

/// One coalesced visual text item retained in RAM per window (`<= 256` items).
public struct CachedVisualItem: Equatable, Sendable {
    public var id: String
    public var text: String
    public var bounds: SurfaceBounds
    public var updatedGeneration: UInt64

    public init(id: String, text: String, bounds: SurfaceBounds, updatedGeneration: UInt64) {
        self.id = id
        self.text = text
        self.bounds = bounds
        self.updatedGeneration = updatedGeneration
    }
}

/// Output of `VisualSurfaceCache.materialize(...)`, ready for `SurfaceBaseline.snapshot`.
public struct MaterializedVisualSurface: Equatable, Sendable {
    public let nodes: [SurfaceNodeRead]
    public let complete: Bool
    public let truncated: Bool
    public let missingReasons: [String]
}

/// Pure per-window visual OCR cache performing 4pt bounds quantization, same-row
/// label+value coalescing, deterministic spatial IDs, ROI merging, and budgeted
/// `SurfaceNodeRead` materialization with active-ROI priority.
public struct VisualSurfaceCache: Equatable, Sendable {
    public static let maxCachedItems = 256
    public static let maxCoalescedNodeTextUnits = 256
    public static let xQuantizeStepPt: Double = 4
    public static let yQuantizeStepPt: Double = 4
    public static let widthQuantizeStepPt: Double = 4
    public static let heightQuantizeStepPt: Double = 2
    public static let maxHorizontalMergeGapPt: Double = 36
    public static let maxLabelToValueMergeGapPt: Double = 104
    public static let maxNumericReadoutWidthPt: Double = 140

    public private(set) var tileGrid: TileHashGrid?
    public private(set) var items: [CachedVisualItem] = []
    public private(set) var generation: UInt64 = 0

    public init() {}

    public mutating func reset() {
        tileGrid = nil
        items = []
        generation = 0
    }

    public mutating func applyUnchanged(grid: TileHashGrid) {
        tileGrid = grid
    }

    public mutating func applyFullWindow(
        grid: TileHashGrid,
        observations: [VisualOcrObservation],
        windowSize: SurfaceWindowSize
    ) {
        generation &+= 1
        tileGrid = grid
        let fullRect = SurfaceBounds(x: 0, y: 0, width: windowSize.width, height: windowSize.height)
        let mapped = Self.projectAndCoalesce(
            observations: observations,
            sourceRectPt: fullRect,
            windowSize: windowSize
        )
        let capped = Array(mapped.prefix(Self.maxCachedItems))
        let fresh = capped.map { entry in
            CachedVisualItem(id: "", text: entry.text, bounds: entry.bounds, updatedGeneration: generation)
        }
        items = Self.assignSpatialIds(fresh)
    }

    /// Expands a tile-diff ROI to enclose any cached merged rows (such as a
    /// `"Label Value"` readout spanning a 128pt tile boundary) intersecting
    /// `coreRectPt`, then applies `TileHashGrid.roiPaddingPt`. Returns `nil` when
    /// the expanded core exceeds `TileHashGrid.maxRoiAreaFraction`, signaling the
    /// caller to fall back to `.fullWindow` OCR.
    public func expandedRoiRects(
        coreRectPt: SurfaceBounds,
        windowSize: SurfaceWindowSize
    ) -> (paddedRectPt: SurfaceBounds, coreRectPt: SurfaceBounds)? {
        guard windowSize.isValid, windowSize.width > 0, windowSize.height > 0,
              coreRectPt.x.isFinite, coreRectPt.y.isFinite,
              coreRectPt.width.isFinite, coreRectPt.height.isFinite,
              coreRectPt.width >= 0, coreRectPt.height >= 0 else {
            return nil
        }
        let windowArea = windowSize.width * windowSize.height
        guard windowArea > 0 else { return nil }

        var minX = max(0.0, min(windowSize.width, coreRectPt.x))
        var minY = max(0.0, min(windowSize.height, coreRectPt.y))
        var maxX = max(minX, min(windowSize.width, coreRectPt.x + coreRectPt.width))
        var maxY = max(minY, min(windowSize.height, coreRectPt.y + coreRectPt.height))

        // True fixed-point closure (bounded by `maxCachedItems + 1`) so every cached
        // item intersecting `expandedCore` is 100% enclosed before `applyRoi` eviction.
        var converged = false
        for _ in 0..<(Self.maxCachedItems + 1) {
            let current = SurfaceBounds(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            var grew = false
            for item in items where Self.intersects(item.bounds, current) {
                let nMinX = max(0.0, min(minX, item.bounds.x))
                let nMinY = max(0.0, min(minY, item.bounds.y))
                let nMaxX = min(windowSize.width, max(maxX, item.bounds.x + item.bounds.width))
                let nMaxY = min(windowSize.height, max(maxY, item.bounds.y + item.bounds.height))
                if nMinX < minX || nMinY < minY || nMaxX > maxX || nMaxY > maxY {
                    minX = nMinX; minY = nMinY; maxX = nMaxX; maxY = nMaxY
                    grew = true
                }
            }
            let ratio = (max(0.0, maxX - minX) * max(0.0, maxY - minY)) / windowArea
            guard ratio.isFinite, ratio <= TileHashGrid.maxRoiAreaFraction else {
                return nil
            }
            if !grew {
                converged = true
                break
            }
        }
        guard converged else { return nil }

        let expandedCore = SurfaceBounds(x: minX, y: minY, width: max(0.0, maxX - minX), height: max(0.0, maxY - minY))

        let padMinX = max(0.0, expandedCore.x - TileHashGrid.roiPaddingPt)
        let padMinY = max(0.0, expandedCore.y - TileHashGrid.roiPaddingPt)
        let padMaxX = min(windowSize.width, expandedCore.x + expandedCore.width + TileHashGrid.roiPaddingPt)
        let padMaxY = min(windowSize.height, expandedCore.y + expandedCore.height + TileHashGrid.roiPaddingPt)
        let expandedPadded = SurfaceBounds(
            x: padMinX,
            y: padMinY,
            width: max(0.0, padMaxX - padMinX),
            height: max(0.0, padMaxY - padMinY)
        )
        return (expandedPadded, expandedCore)
    }

    public mutating func applyRoi(
        grid: TileHashGrid,
        paddedRectPt: SurfaceBounds,
        coreRectPt: SurfaceBounds,
        observations: [VisualOcrObservation],
        windowSize: SurfaceWindowSize
    ) {
        generation &+= 1
        tileGrid = grid
        let coalesced = Self.projectAndCoalesce(
            observations: observations,
            sourceRectPt: paddedRectPt,
            windowSize: windowSize
        )
        let accepted = coalesced.filter { entry in
            Self.centerInside(entry.bounds, rect: coreRectPt)
        }

        // Evict all prior items intersecting the expanded core region so cross-tile
        // merged rows are cleanly replaced rather than duplicated alongside fragments.
        var merged = items.filter { item in
            !Self.intersects(item.bounds, coreRectPt)
        }
        for entry in accepted {
            merged.append(
                CachedVisualItem(
                    id: "",
                    text: entry.text,
                    bounds: entry.bounds,
                    updatedGeneration: generation
                )
            )
        }
        if merged.count > Self.maxCachedItems {
            merged.sort { lhs, rhs in
                if lhs.updatedGeneration != rhs.updatedGeneration {
                    return lhs.updatedGeneration > rhs.updatedGeneration
                }
                return Self.readingOrderBefore(lhs.bounds, rhs.bounds, lhs.text, rhs.text)
            }
            merged = Array(merged.prefix(Self.maxCachedItems))
        }
        items = Self.assignSpatialIds(merged)
    }

    public func materialize(
        rootNode: SurfaceNodeRead,
        windowSize: SurfaceWindowSize,
        maxNodes: Int,
        maxTextUnits: Int,
        observedAtMs: Int64,
        prioritizeCurrentGeneration: Bool
    ) -> MaterializedVisualSurface {
        let clampedMaxNodes = max(1, min(96, maxNodes))
        let clampedMaxText = max(0, min(8192, maxTextUnits))
        var hitTextBudget = false
        let rootText: String?
        if let rawRootText = rootNode.text, rawRootText.utf16.count > clampedMaxText {
            rootText = Self.truncateUtf16(rawRootText, maxUnits: clampedMaxText)
            hitTextBudget = true
        } else {
            rootText = rootNode.text
        }
        let sanitizedRoot = SurfaceNodeRead(
            id: rootNode.id,
            parentId: nil,
            role: rootNode.role,
            text: rootText,
            observedAtMs: observedAtMs,
            bounds: rootNode.bounds ?? SurfaceBounds(x: 0, y: 0, width: windowSize.width, height: windowSize.height),
            boundsObservedAtMs: observedAtMs,
            axRole: rootNode.axRole,
            focused: rootNode.focused
        )

        let rootTextUnits = sanitizedRoot.text?.utf16.count ?? 0
        var remainingText = max(0, clampedMaxText - rootTextUnits)
        let maxChildren = clampedMaxNodes - 1

        let ranked = items.sorted { lhs, rhs in
            if prioritizeCurrentGeneration {
                let lhsFresh = lhs.updatedGeneration == generation
                let rhsFresh = rhs.updatedGeneration == generation
                if lhsFresh != rhsFresh { return lhsFresh }
            }
            let lhsTier = Self.signalTier(lhs.text)
            let rhsTier = Self.signalTier(rhs.text)
            if lhsTier != rhsTier { return lhsTier > rhsTier }
            return Self.readingOrderBefore(lhs.bounds, rhs.bounds, lhs.text, rhs.text)
        }

        var selected: [CachedVisualItem] = []
        selected.reserveCapacity(min(maxChildren, ranked.count))
        var hitNodeBudget = false

        for item in ranked {
            guard item.id != sanitizedRoot.id else { continue }
            if selected.count >= maxChildren {
                hitNodeBudget = true
                break
            }
            let units = item.text.utf16.count
            guard units > 0 else { continue }
            if units > remainingText {
                hitTextBudget = true
                continue
            }
            remainingText -= units
            selected.append(item)
        }

        // Emit selected OCR children in deterministic top-to-bottom, left-to-right reading order.
        selected.sort { lhs, rhs in
            Self.readingOrderBefore(lhs.bounds, rhs.bounds, lhs.text, rhs.text)
        }

        var output: [SurfaceNodeRead] = [sanitizedRoot]
        output.reserveCapacity(1 + selected.count)
        for item in selected {
            output.append(
                SurfaceNodeRead(
                    id: item.id,
                    parentId: sanitizedRoot.id,
                    role: "text",
                    text: item.text,
                    observedAtMs: observedAtMs,
                    bounds: item.bounds,
                    boundsObservedAtMs: observedAtMs,
                    axRole: nil,
                    focused: nil
                )
            )
        }

        var reasons: [String] = []
        if hitNodeBudget { reasons.append("node-budget") }
        if hitTextBudget { reasons.append("text-budget") }
        let truncated = !reasons.isEmpty
        return MaterializedVisualSurface(
            nodes: output,
            complete: !truncated,
            truncated: truncated,
            missingReasons: reasons
        )
    }

    // MARK: - Quantization, Coalescing & Spatial IDs

    public static func quantizeBounds(
        _ rect: SurfaceBounds,
        windowSize: SurfaceWindowSize
    ) -> SurfaceBounds {
        guard windowSize.isValid, windowSize.width > 0, windowSize.height > 0,
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return SurfaceBounds(x: 0, y: 0, width: 0, height: 0)
        }
        let maxW = windowSize.width
        let maxH = windowSize.height
        let clampedX = max(0.0, min(maxW, rect.x))
        let clampedY = max(0.0, min(maxH, rect.y))
        let clampedW = max(0.0, min(maxW - clampedX, rect.width))
        let clampedH = max(0.0, min(maxH - clampedY, rect.height))

        let qx = min(maxW, max(0.0, (clampedX / xQuantizeStepPt).rounded() * xQuantizeStepPt))
        let qy = min(maxH, max(0.0, (clampedY / yQuantizeStepPt).rounded() * yQuantizeStepPt))
        let rawQW = max(widthQuantizeStepPt, (clampedW / widthQuantizeStepPt).rounded() * widthQuantizeStepPt)
        let rawQH = max(heightQuantizeStepPt, (clampedH / heightQuantizeStepPt).rounded() * heightQuantizeStepPt)
        let qw = min(max(0.0, maxW - qx), rawQW)
        let qh = min(max(0.0, maxH - qy), rawQH)
        return SurfaceBounds(x: qx, y: qy, width: qw, height: qh)
    }

    public static func normalizeOcrText(_ raw: String) -> String {
        let parts = raw
            .unicodeScalars
            .map { CharacterSet.controlCharacters.contains($0) ? UnicodeScalar(0x20)! : $0 }
        let cleaned = String(String.UnicodeScalarView(parts))
        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private struct RawVisualBox {
        var text: String
        var bounds: SurfaceBounds
        var centerY: Double { bounds.y + bounds.height * 0.5 }
        var maxX: Double { bounds.x + bounds.width }
        var maxY: Double { bounds.y + bounds.height }
    }

    private static func projectAndCoalesce(
        observations: [VisualOcrObservation],
        sourceRectPt: SurfaceBounds,
        windowSize: SurfaceWindowSize
    ) -> [(text: String, bounds: SurfaceBounds)] {
        var tokens: [RawVisualBox] = []
        tokens.reserveCapacity(observations.count)
        for obs in observations {
            let text = normalizeOcrText(obs.text)
            guard !text.isEmpty else { continue }
            let norm = obs.normalizedTopLeftRect
            guard norm.x.isFinite, norm.y.isFinite, norm.width.isFinite, norm.height.isFinite,
                  norm.width > 0, norm.height > 0 else {
                continue
            }
            let winRect = SurfaceBounds(
                x: sourceRectPt.x + norm.x * sourceRectPt.width,
                y: sourceRectPt.y + norm.y * sourceRectPt.height,
                width: norm.width * sourceRectPt.width,
                height: norm.height * sourceRectPt.height
            )
            let q = quantizeBounds(winRect, windowSize: windowSize)
            guard q.width > 0, q.height > 0 else { continue }
            let bounded = truncateUtf16(text, maxUnits: maxCoalescedNodeTextUnits)
            guard !bounded.isEmpty else { continue }
            tokens.append(RawVisualBox(text: bounded, bounds: q))
        }

        // Sort strictly left-to-right so split-column Label -> Value pairs never
        // invert across a vertical rounding bucket boundary.
        tokens.sort { lhs, rhs in
            if lhs.bounds.x != rhs.bounds.x { return lhs.bounds.x < rhs.bounds.x }
            if lhs.centerY != rhs.centerY { return lhs.centerY < rhs.centerY }
            return lhs.bounds.y < rhs.bounds.y
        }

        var rows: [RawVisualBox] = []
        rows.reserveCapacity(tokens.count)
        for token in tokens {
            let tokenIsNumeric = isNumericReadout(token.text) && token.bounds.width <= maxNumericReadoutWidthPt
            var bestRowIndex: Int?
            var bestGap = Double.greatestFiniteMagnitude
            // Inspect open rows to pair same-row tokens without cross-column over-merging.
            for idx in stride(from: rows.count - 1, through: 0, by: -1) {
                let candidate = rows[idx]
                let maxH = max(candidate.bounds.height, token.bounds.height)
                guard abs(candidate.centerY - token.centerY) <= max(6.0, 0.55 * maxH) else { continue }
                let overlapY = min(candidate.maxY, token.maxY) - max(candidate.bounds.y, token.bounds.y)
                let minH = min(candidate.bounds.height, token.bounds.height)
                guard minH > 0, overlapY >= 0.40 * minH else { continue }

                let gap = token.bounds.x - candidate.maxX
                let maxAllowedGap: Double
                if tokenIsNumeric && containsUnicodeLetter(candidate.text) {
                    maxAllowedGap = maxLabelToValueMergeGapPt
                } else {
                    maxAllowedGap = min(maxHorizontalMergeGapPt, max(16.0, 2.2 * maxH))
                }
                guard gap >= -4.0 && gap <= maxAllowedGap else { continue }
                guard candidate.text.utf16.count + 1 + token.text.utf16.count <= maxCoalescedNodeTextUnits else { continue }
                if gap < bestGap {
                    bestGap = gap
                    bestRowIndex = idx
                }
            }

            if let idx = bestRowIndex {
                let prev = rows[idx]
                let unionMinX = min(prev.bounds.x, token.bounds.x)
                let unionMinY = min(prev.bounds.y, token.bounds.y)
                let unionMaxX = max(prev.maxX, token.maxX)
                let unionMaxY = max(prev.maxY, token.maxY)
                let mergedBounds = quantizeBounds(
                    SurfaceBounds(
                        x: unionMinX,
                        y: unionMinY,
                        width: unionMaxX - unionMinX,
                        height: unionMaxY - unionMinY
                    ),
                    windowSize: windowSize
                )
                rows[idx] = RawVisualBox(text: prev.text + " " + token.text, bounds: mergedBounds)
            } else {
                rows.append(token)
            }
        }

        rows.sort { lhs, rhs in
            readingOrderBefore(lhs.bounds, rhs.bounds, lhs.text, rhs.text)
        }
        return rows.map { ($0.text, $0.bounds) }
    }

    private static func assignSpatialIds(_ raw: [CachedVisualItem]) -> [CachedVisualItem] {
        let sorted = raw.sorted { lhs, rhs in
            readingOrderBefore(lhs.bounds, rhs.bounds, lhs.text, rhs.text)
        }
        var seenCounts: [String: Int] = [:]
        seenCounts.reserveCapacity(sorted.count)
        var assigned: [CachedVisualItem] = []
        assigned.reserveCapacity(sorted.count)
        for var item in sorted {
            let clampedY = max(0.0, min(1_000_000.0, item.bounds.y.isFinite ? item.bounds.y : 0.0))
            let clampedX = max(0.0, min(1_000_000.0, item.bounds.x.isFinite ? item.bounds.x : 0.0))
            let row = Int((clampedY / 12.0).rounded())
            let col = Int((clampedX / 16.0).rounded())
            let base = "ocr-r\(row)-c\(col)"
            let count = (seenCounts[base] ?? 0) + 1
            seenCounts[base] = count
            item.id = count == 1 ? base : "\(base)-\(count)"
            assigned.append(item)
        }
        return assigned
    }

    private static func centerInside(_ bounds: SurfaceBounds, rect: SurfaceBounds) -> Bool {
        let cx = bounds.x + bounds.width * 0.5
        let cy = bounds.y + bounds.height * 0.5
        return cx >= rect.x && cx <= rect.x + rect.width
            && cy >= rect.y && cy <= rect.y + rect.height
    }

    private static func intersects(_ lhs: SurfaceBounds, _ rhs: SurfaceBounds) -> Bool {
        lhs.width > 0 && lhs.height > 0 && rhs.width > 0 && rhs.height > 0
            && lhs.x < rhs.x + rhs.width
            && rhs.x < lhs.x + lhs.width
            && lhs.y < rhs.y + rhs.height
            && rhs.y < lhs.y + lhs.height
    }

    private static func containsUnicodeLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
    }

    private static func containsAsciiDigit(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 })
    }

    /// True for compact numeric/unit slider readouts like `0.1000`, `100`, `-12.5°`, `24 px`, `5 m`.
    private static func isNumericReadout(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        let validStart = (first.value >= 0x30 && first.value <= 0x39)
            || first == "+" || first == "-" || first == "." || first == "("
        guard validStart, containsAsciiDigit(text) else { return false }
        var letterCount = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            letterCount += 1
            if letterCount > 4 { return false }
        }
        return true
    }

    private static func signalTier(_ text: String) -> Int {
        let hasDigit = containsAsciiDigit(text)
        if hasDigit && containsUnicodeLetter(text) {
            return 2
        }
        if hasDigit || text.utf16.count >= 2 {
            return 1
        }
        return 0
    }

    private static func readingOrderBefore(
        _ lhs: SurfaceBounds,
        _ rhs: SurfaceBounds,
        _ lhsText: String,
        _ rhsText: String
    ) -> Bool {
        if lhs.y != rhs.y { return lhs.y < rhs.y }
        if lhs.x != rhs.x { return lhs.x < rhs.x }
        return lhsText < rhsText
    }

    private static func truncateUtf16(_ text: String, maxUnits: Int) -> String {
        guard text.utf16.count > maxUnits else { return text }
        var units = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let scalarUnits = text[idx].utf16.count
            if units + scalarUnits > maxUnits { break }
            units += scalarUnits
            endIndex = text.index(after: idx)
        }
        return String(text[..<endIndex])
    }
}
