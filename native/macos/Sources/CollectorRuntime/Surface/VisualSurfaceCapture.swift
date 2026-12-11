import Foundation
import CoreGraphics
import ScreenCaptureKit
import Vision
import CollectorCore

/// Thread-safe one-shot result box bridging ScreenCaptureKit / Vision async
/// callbacks onto `SurfaceReadWorker`'s bounded synchronous dispatch loop.
private final class LockedResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T?

    func set(_ value: T) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Thread-safe cancel handle wrapping `VNRecognizeTextRequest` for Swift 6 strict concurrency.
private final class CancellableTextRequest: @unchecked Sendable {
    let request: VNRecognizeTextRequest

    init(languages: [String]) {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.recognitionLanguages = languages.isEmpty ? ["en-US"] : languages
        // ~10pt on a 1250pt window and ~2.4pt on a 300pt ROI crop; avoids Vision's
        // expensive micro-pyramid scan (`0.0`) while retaining small parameter readouts.
        req.minimumTextHeight = 0.008
        self.request = req
    }

    func cancel() {
        request.cancel()
    }
}

/// Thread-safe single-flight and one-time ANE warmup gate for `ocrQueue`.
/// Prevents overlapping `CGImage` allocations and avoids cancelling macOS
/// `ANECompilerService`'s one-time per-CDHash neural-network compilation.
private final class VisionEngineGate: @unchecked Sendable {
    enum WarmupAttempt {
        case alreadyReady
        case busy
        case startWarmup
    }

    private let lock = NSLock()
    private var readyLanguageKeys: Set<String> = []
    private var failureCounts: [String: Int] = [:]
    private var backoffUntilMs: [String: Int64] = [:]
    private var busy = false

    func isReady(languageKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return readyLanguageKeys.contains(languageKey)
    }

    var hasAnyReadyLanguage: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !readyLanguageKeys.isEmpty
    }

    func beginWarmupCheck(languageKey: String, nowMs: Int64) -> WarmupAttempt {
        lock.lock()
        defer { lock.unlock() }
        if busy { return .busy }
        if readyLanguageKeys.contains(languageKey) { return .alreadyReady }
        if let until = backoffUntilMs[languageKey], nowMs < until { return .busy }
        busy = true
        return .startWarmup
    }

    func completeWarmup(languageKey: String, succeeded: Bool, nowMs: Int64) {
        lock.lock()
        if succeeded {
            readyLanguageKeys.insert(languageKey)
            failureCounts.removeValue(forKey: languageKey)
            backoffUntilMs.removeValue(forKey: languageKey)
        } else {
            let nextFailures = min(10, (failureCounts[languageKey] ?? 0) + 1)
            failureCounts[languageKey] = nextFailures
            let delayMs = min(Int64(60_000), Int64(1_000) << min(6, nextFailures - 1))
            backoffUntilMs[languageKey] = nowMs + delayMs
        }
        busy = false
        lock.unlock()
    }

    func tryBeginOcr() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !busy else { return false }
        busy = true
        return true
    }

    func finishOcr() {
        lock.lock()
        busy = false
        lock.unlock()
    }
}

/// Captured visual fallback candidate held in memory only until `SurfaceWorkerSession`
/// completes its mandatory post-capture focus/security/desktop validation gates.
public struct VisualCaptureProposal: Sendable {
    public let updatedCache: VisualSurfaceCache
    public let observedAtMs: Int64
    public let prioritizeCurrentGeneration: Bool
    public let decision: TileDiffDecision
    public let screenshotMs: Int64
    public let ocrMs: Int64
    public let matchedWindowId: UInt32
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let rawObservationCount: Int
}

/// Isolated Pipe B visual OCR provider backed by macOS `ScreenCaptureKit`
/// (single-window capture, never full screen) and offline `Vision` text recognition.
/// Holds zero persistent pixel buffers and never writes pixels to disk.
public enum VisualSurfaceCapture {
    private static let maxPixelDimension = 7680
    private static let warmupProbeMaxMs: Int64 = 350
    private static let visionGate = VisionEngineGate()
    private static let ocrQueue = DispatchQueue(
        label: "computer-history.surface-worker.vision-ocr",
        qos: .userInitiated
    )

    /// True once at least one Vision `.accurate` language model has completed
    /// one-time per-CDHash ANE/CoreML warmup in this process.
    public static var isVisionReady: Bool {
        visionGate.hasAnyReadyLanguage
    }

    /// True once the specified recognition language set has completed warmup.
    public static func isVisionReady(for languages: [String]) -> Bool {
        visionGate.isReady(languageKey: normalizedLanguageKey(languages))
    }

    private static func normalizedLanguages(_ languages: [String]) -> [String] {
        languages.isEmpty ? ["en-US"] : languages
    }

    private static func normalizedLanguageKey(_ languages: [String]) -> String {
        normalizedLanguages(languages).joined(separator: ",")
    }

    /// Captures the single verified target window, runs 64-bit tile-hash ROI diffing,
    /// and executes offline `VNRecognizeTextRequest(.accurate)` only on dirty regions.
    /// Returns `nil` (graceful fallback to Layer 0 AX) if Screen Recording permission
    /// is not granted, the target window cannot be uniquely verified, or the bounded
    /// visual deadline is exhausted.
    public static func capture(
        expectedPID: Int32,
        expectedBundleId: String? = nil,
        expectedWindowId: UInt32?,
        windowBounds: QuantizedBounds,
        windowSize: SurfaceWindowSize,
        windowTitle: String?,
        languages: [String],
        priorCache: VisualSurfaceCache,
        visualDeadlineMs: Int64,
        clock: CollectorClock = SystemCollectorClock(),
        canProceed: () -> Bool
    ) -> VisualCaptureProposal? {
        // Ensure CoreGraphics WindowServer initialization in headless CLI workers
        // before calling CGPreflightScreenCaptureAccess / SCContentFilter.
        _ = CGMainDisplayID()
        // Never prompt for Screen Recording from a background worker; fail closed to AX.
        guard CGPreflightScreenCaptureAccess(),
              canProceed(),
              clock.monotonicMs < visualDeadlineMs,
              windowSize.isValid,
              windowSize.width >= OpaqueSurfaceClassifier.minWindowWidth,
              windowSize.height >= OpaqueSurfaceClassifier.minWindowHeight else {
            return nil
        }

        // Single-flight + non-cancelling background warmup before capturing any pixels.
        // Avoids wedging SurfaceReadWorker during macOS's one-time ~29s ANE compile on a new binary.
        guard ensureVisionReady(
            languages: languages,
            visualDeadlineMs: visualDeadlineMs,
            clock: clock
        ), canProceed(), clock.monotonicMs < visualDeadlineMs else {
            return nil
        }

        let captureStartMono = clock.monotonicMs
        guard let matchedWindow = fetchVerifiedSCWindow(
            expectedPID: expectedPID,
            expectedBundleId: expectedBundleId,
            expectedWindowId: expectedWindowId,
            windowBounds: windowBounds,
            windowTitle: windowTitle,
            deadlineMs: visualDeadlineMs,
            clock: clock
        ) else {
            return nil
        }

        guard canProceed(), clock.monotonicMs < visualDeadlineMs else {
            return nil
        }

        return autoreleasepool {
            guard let cgImage = captureSingleWindowImage(
                window: matchedWindow,
                deadlineMs: visualDeadlineMs,
                clock: clock
            ) else {
                return nil
            }

            let screenshotDoneMono = clock.monotonicMs
            let screenshotMs = max(0, screenshotDoneMono - captureStartMono)
            let observedAtMs = clock.unixMs
            guard canProceed(), clock.monotonicMs < visualDeadlineMs else {
                return nil
            }

            guard let grid = computeTileHashGrid(
                from: cgImage,
                windowSize: windowSize
            ) else {
                return nil
            }

            let decision = grid.diff(against: priorCache.tileGrid)
            var nextCache = priorCache

            switch decision {
            case .unchanged:
                nextCache.applyUnchanged(grid: grid)
                // Preserve `prioritizeCurrentGeneration: true` so `.roi -> .unchanged`
                // materializes the exact same node set as the preceding `.roi` frame
                // (while `.fullWindow -> .unchanged` stays identical since all items share `generation`).
                return VisualCaptureProposal(
                    updatedCache: nextCache,
                    observedAtMs: observedAtMs,
                    prioritizeCurrentGeneration: true,
                    decision: decision,
                    screenshotMs: screenshotMs,
                    ocrMs: 0,
                    matchedWindowId: matchedWindow.windowID,
                    pixelWidth: cgImage.width,
                    pixelHeight: cgImage.height,
                    rawObservationCount: 0
                )

            case .roi(_, let baseCoreRectPt, _, _):
                let ocrStartMono = clock.monotonicMs
                if let expanded = priorCache.expandedRoiRects(
                    coreRectPt: baseCoreRectPt,
                    windowSize: windowSize
                ), let crop = pixelCropRect(
                    forTopLeftPt: expanded.paddedRectPt,
                    windowSize: windowSize,
                    imageWidth: cgImage.width,
                    imageHeight: cgImage.height
                ), let cropped = cgImage.cropping(to: crop.cropPx) {
                    guard let observations = recognizeText(
                        in: cropped,
                        languages: languages,
                        deadlineMs: visualDeadlineMs,
                        clock: clock
                    ) else {
                        return nil
                    }
                    let ocrMs = max(0, clock.monotonicMs - ocrStartMono)
                    nextCache.applyRoi(
                        grid: grid,
                        paddedRectPt: crop.actualRectPt,
                        coreRectPt: expanded.coreRectPt,
                        observations: observations,
                        windowSize: windowSize
                    )
                    return VisualCaptureProposal(
                        updatedCache: nextCache,
                        observedAtMs: observedAtMs,
                        prioritizeCurrentGeneration: true,
                        decision: .roi(
                            paddedRectPt: crop.actualRectPt,
                            coreRectPt: expanded.coreRectPt,
                            dirtyTileCount: {
                                if case .roi(_, _, let d, _) = decision { return d }
                                return 0
                            }(),
                            totalTileCount: grid.hashes.count
                        ),
                        screenshotMs: screenshotMs,
                        ocrMs: ocrMs,
                        matchedWindowId: matchedWindow.windowID,
                        pixelWidth: cgImage.width,
                        pixelHeight: cgImage.height,
                        rawObservationCount: observations.count
                    )
                }
                // Fall back to full-window OCR if expanded ROI exceeds 30% area or crop is degenerate.
                guard let observations = recognizeText(
                    in: cgImage,
                    languages: languages,
                    deadlineMs: visualDeadlineMs,
                    clock: clock
                ) else {
                    return nil
                }
                let ocrMs = max(0, clock.monotonicMs - ocrStartMono)
                nextCache.applyFullWindow(
                    grid: grid,
                    observations: observations,
                    windowSize: windowSize
                )
                return VisualCaptureProposal(
                    updatedCache: nextCache,
                    observedAtMs: observedAtMs,
                    prioritizeCurrentGeneration: false,
                    decision: .fullWindow(dirtyTileCount: grid.hashes.count, totalTileCount: grid.hashes.count),
                    screenshotMs: screenshotMs,
                    ocrMs: ocrMs,
                    matchedWindowId: matchedWindow.windowID,
                    pixelWidth: cgImage.width,
                    pixelHeight: cgImage.height,
                    rawObservationCount: observations.count
                )

            case .fullWindow:
                let ocrStartMono = clock.monotonicMs
                guard let observations = recognizeText(
                    in: cgImage,
                    languages: languages,
                    deadlineMs: visualDeadlineMs,
                    clock: clock
                ) else {
                    return nil
                }
                let ocrMs = max(0, clock.monotonicMs - ocrStartMono)
                nextCache.applyFullWindow(
                    grid: grid,
                    observations: observations,
                    windowSize: windowSize
                )
                return VisualCaptureProposal(
                    updatedCache: nextCache,
                    observedAtMs: observedAtMs,
                    prioritizeCurrentGeneration: false,
                    decision: decision,
                    screenshotMs: screenshotMs,
                    ocrMs: ocrMs,
                    matchedWindowId: matchedWindow.windowID,
                    pixelWidth: cgImage.width,
                    pixelHeight: cgImage.height,
                    rawObservationCount: observations.count
                )
            }
        }
    }

    // MARK: - ScreenCaptureKit Window Resolution & Single-Window Capture

    private static func fetchVerifiedSCWindow(
        expectedPID: Int32,
        expectedBundleId: String?,
        expectedWindowId: UInt32?,
        windowBounds: QuantizedBounds,
        windowTitle: String?,
        deadlineMs: Int64,
        clock: CollectorClock
    ) -> SCWindow? {
        let remainingMs = deadlineMs - clock.monotonicMs
        guard remainingMs > 0 else { return nil }

        let semaphore = DispatchSemaphore(value: 0)
        let box = LockedResultBox<SCShareableContent>()
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
            if let content {
                box.set(content)
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + .milliseconds(Int(remainingMs))) == .success,
              let content = box.get() else {
            return nil
        }

        let normalizedExpectedBundle = expectedBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let owned = content.windows.filter { win in
            guard let app = win.owningApplication,
                  app.processID == expectedPID,
                  win.windowLayer == 0 else {
                return false
            }
            if let normalizedExpectedBundle, !normalizedExpectedBundle.isEmpty,
               !app.bundleIdentifier.isEmpty {
                return app.bundleIdentifier.caseInsensitiveCompare(normalizedExpectedBundle) == .orderedSame
            }
            return true
        }

        // Always resolve uniquely via CGWindowIdResolver (fail-closed on multi-window ambiguity);
        // an optional `expectedWindowId` strengthens verification rather than bypassing ambiguity checks.
        let candidates: [CGWindowCandidate] = owned.compactMap { win in
            guard let rect = SurfaceAbsoluteRect(
                x: Double(win.frame.origin.x),
                y: Double(win.frame.origin.y),
                width: Double(win.frame.size.width),
                height: Double(win.frame.size.height)
            ) else {
                return nil
            }
            return CGWindowCandidate(
                windowId: win.windowID,
                ownerPID: expectedPID,
                layer: Int(win.windowLayer),
                bounds: QuantizedBounds(rect),
                title: win.title
            )
        }
        guard let resolvedId = CGWindowIdResolver.resolve(
            pid: expectedPID,
            windowBounds: windowBounds,
            windowTitle: windowTitle,
            candidates: candidates
        ) else {
            return nil
        }
        if let expectedWindowId, resolvedId != expectedWindowId {
            return nil
        }
        return owned.first(where: { $0.windowID == resolvedId })
    }

    private static func captureSingleWindowImage(
        window: SCWindow,
        deadlineMs: Int64,
        clock: CollectorClock
    ) -> CGImage? {
        let remainingMs = deadlineMs - clock.monotonicMs
        guard remainingMs > 0 else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let rawScale = Double(filter.pointPixelScale)
        let scale = (rawScale.isFinite && rawScale > 0) ? min(4.0, max(1.0, rawScale)) : 1.0
        let rawW = Double(window.frame.width)
        let rawH = Double(window.frame.height)
        guard rawW.isFinite, rawH.isFinite, rawW > 0, rawH > 0 else { return nil }
        // Uniform aspect-preserving clamp so ultrawide windows never letterbox.
        let fitScale = min(scale, Double(maxPixelDimension) / rawW, Double(maxPixelDimension) / rawH)
        guard fitScale.isFinite, fitScale > 0 else { return nil }
        let targetWidth = Int(max(1.0, min(Double(maxPixelDimension), (rawW * fitScale).rounded())))
        let targetHeight = Int(max(1.0, min(Double(maxPixelDimension), (rawH * fitScale).rounded())))

        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.showsCursor = false
        config.scalesToFit = false
        // Exclude macOS drop-shadow padding and attached child popovers/sheets so
        // pixel coordinates match AX `window-top-left-point` 1:1 with zero boundary bleed.
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.width = targetWidth
        config.height = targetHeight
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let semaphore = DispatchSemaphore(value: 0)
        let box = LockedResultBox<CGImage>()
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
            if let image {
                box.set(image)
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + .milliseconds(Int(remainingMs))) == .success else {
            return nil
        }
        return box.get()
    }

    // MARK: - Zero-Copy Tile Hash & ROI Cropping

    private static func computeTileHashGrid(
        from image: CGImage,
        windowSize: SurfaceWindowSize
    ) -> TileHashGrid? {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel >= 24,
              image.bitsPerPixel % 8 == 0,
              let provider = image.dataProvider,
              let cfData = provider.data else {
            return nil
        }
        let bytesPerPixel = image.bitsPerPixel / 8
        let length = CFDataGetLength(cfData)
        guard length > 0 else {
            return nil
        }
        return withExtendedLifetime(cfData) {
            guard let ptr = CFDataGetBytePtr(cfData) else { return nil }
            let buffer = UnsafeBufferPointer(start: ptr, count: length)
            return TileHashGrid.compute(
                pixelWidth: image.width,
                pixelHeight: image.height,
                bytesPerRow: image.bytesPerRow,
                bytesPerPixel: bytesPerPixel,
                windowWidthPt: windowSize.width,
                windowHeightPt: windowSize.height,
                buffer: buffer
            )
        }
    }

    private static func pixelCropRect(
        forTopLeftPt rect: SurfaceBounds,
        windowSize: SurfaceWindowSize,
        imageWidth: Int,
        imageHeight: Int
    ) -> (cropPx: CGRect, actualRectPt: SurfaceBounds)? {
        guard windowSize.isValid, windowSize.width > 0, windowSize.height > 0,
              imageWidth > 0, imageHeight > 0,
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return nil
        }
        let scaleX = Double(imageWidth) / windowSize.width
        let scaleY = Double(imageHeight) / windowSize.height
        let rawX0 = max(0.0, min(Double(imageWidth - 1), floor(rect.x * scaleX)))
        let rawY0 = max(0.0, min(Double(imageHeight - 1), floor(rect.y * scaleY)))
        let rawX1 = max(rawX0 + 1.0, min(Double(imageWidth), ceil((rect.x + rect.width) * scaleX)))
        let rawY1 = max(rawY0 + 1.0, min(Double(imageHeight), ceil((rect.y + rect.height) * scaleY)))
        let x0 = Int(rawX0)
        let y0 = Int(rawY0)
        let x1 = Int(rawX1)
        let y1 = Int(rawY1)
        let w = x1 - x0
        let h = y1 - y0
        guard w >= 8, h >= 8 else { return nil }
        let actualRectPt = SurfaceBounds(
            x: Double(x0) / scaleX,
            y: Double(y0) / scaleY,
            width: Double(w) / scaleX,
            height: Double(h) / scaleY
        )
        return (CGRect(x: x0, y: y0, width: w, height: h), actualRectPt)
    }

    // MARK: - Bounded Offline Vision OCR & Non-Blocking ANE Warmup

    private static func makeWarmupImage() -> CGImage? {
        let width = 64
        let height = 64
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.setFillColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func ensureVisionReady(
        languages: [String],
        visualDeadlineMs: Int64,
        clock: CollectorClock
    ) -> Bool {
        let langs = normalizedLanguages(languages)
        let key = langs.joined(separator: ",")
        let nowMs = clock.monotonicMs
        switch visionGate.beginWarmupCheck(languageKey: key, nowMs: nowMs) {
        case .alreadyReady:
            return true
        case .busy:
            return false
        case .startWarmup:
            break
        }

        guard let warmupImage = makeWarmupImage() else {
            visionGate.completeWarmup(languageKey: key, succeeded: false, nowMs: clock.monotonicMs)
            return false
        }

        let remainingMs = visualDeadlineMs - clock.monotonicMs
        let probeBudgetMs = min(warmupProbeMaxMs, max(1, remainingMs / 2))
        let handle = CancellableTextRequest(languages: langs)
        let semaphore = DispatchSemaphore(value: 0)

        ocrQueue.async {
            var succeeded = false
            autoreleasepool {
                do {
                    let handler = VNImageRequestHandler(cgImage: warmupImage, options: [:])
                    try handler.perform([handle.request])
                    succeeded = true
                } catch {
                    succeeded = false
                }
            }
            visionGate.completeWarmup(languageKey: key, succeeded: succeeded, nowMs: SystemCollectorClock().monotonicMs)
            semaphore.signal()
        }

        // On warm CDHashes, warmup finishes in ~15-30ms and capture proceeds immediately.
        // On freshly built binaries (~29s macOS ANE compile), return false WITHOUT cancelling
        // so the 16KB synthetic warmup finishes caching in the background while the worker
        // replies promptly with Layer 0 AX.
        guard semaphore.wait(timeout: .now() + .milliseconds(Int(probeBudgetMs))) == .success else {
            return false
        }
        return visionGate.isReady(languageKey: key)
    }

    private static func recognizeText(
        in image: CGImage,
        languages: [String],
        deadlineMs: Int64,
        clock: CollectorClock
    ) -> [VisualOcrObservation]? {
        let remainingMs = deadlineMs - clock.monotonicMs
        guard remainingMs > 0, visionGate.tryBeginOcr() else { return nil }

        let handle = CancellableTextRequest(languages: languages)

        let semaphore = DispatchSemaphore(value: 0)
        let box = LockedResultBox<[VisualOcrObservation]>()
        ocrQueue.async {
            defer {
                visionGate.finishOcr()
                semaphore.signal()
            }
            autoreleasepool {
                do {
                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    try handler.perform([handle.request])
                    let raw = handle.request.results ?? []
                    var out: [VisualOcrObservation] = []
                    out.reserveCapacity(raw.count)
                    for obs in raw {
                        guard let top = obs.topCandidates(1).first else { continue }
                        let b = obs.boundingBox
                        out.append(
                            VisualOcrObservation(
                                text: top.string,
                                visionBottomLeftRect: SurfaceBounds(
                                    x: Double(b.origin.x),
                                    y: Double(b.origin.y),
                                    width: Double(b.width),
                                    height: Double(b.height)
                                ),
                                confidence: top.confidence
                            )
                        )
                    }
                    box.set(out)
                } catch {
                    // Fail closed to nil on Vision error so worker falls back cleanly to Layer 0 AX.
                }
            }
        }

        guard semaphore.wait(timeout: .now() + .milliseconds(Int(remainingMs))) == .success else {
            handle.cancel()
            return nil
        }
        return box.get()
    }
}
