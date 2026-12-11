import XCTest
@testable import CollectorCore
import HistoryContract

final class VisualSurfaceFallbackTests: XCTestCase {
    func testPolicyValidationAndTwoKeyVisualFallbackAuthorization() {
        let basePolicy = CapturePolicy(
            enabled: true,
            allowedApplicationIds: [],
            maxTextCodeUnits: 4096,
            maxPending: 16,
            debounceMs: 150,
            maxWaitMs: 1000,
            readTimeoutMs: 1500,
            applicationScope: "denylist",
            excludedApplicationIds: ["com.example.excluded"],
            allowBrowserContent: true,
            captureScope: "window",
            maxTreeNodes: 48,
            fieldSecurity: "denylist",
            visualFallbackApplicationIds: ["org.blenderfoundation.blender"],
            visualOcrLanguages: nil
        )
        XCTAssertTrue(basePolicy.hasValidTextSettings)
        XCTAssertEqual(basePolicy.resolvedVisualOcrLanguages, ["en-US"])

        // Authorized generic app with normal privateState passes.
        XCTAssertTrue(ApplicationPolicy.allowsVisualFallback(
            "org.blenderfoundation.blender",
            privateState: "normal",
            isBrowserCandidate: false,
            surfaceMode: DeclarativeAdapter.generic.spec.surfaceMode,
            blockPrivateWindows: false,
            policy: basePolicy
        ))
        // Case-insensitive match works.
        XCTAssertTrue(ApplicationPolicy.allowsVisualFallback(
            "ORG.BLENDERFOUNDATION.BLENDER",
            privateState: "normal",
            isBrowserCandidate: false,
            surfaceMode: .axWithVisualFallback,
            blockPrivateWindows: false,
            policy: basePolicy
        ))

        // Unlisted app denied even in denylist mode.
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback(
            "com.example.other-app",
            privateState: "normal",
            isBrowserCandidate: false,
            surfaceMode: .axWithVisualFallback,
            blockPrivateWindows: false,
            policy: basePolicy
        ))

        // Hard privacy gates cannot be overridden even if bundle ID is injected into visualFallbackApplicationIds.
        let injectedPolicy = CapturePolicy(
            enabled: true,
            allowedApplicationIds: [],
            maxTextCodeUnits: 4096,
            maxPending: 16,
            debounceMs: 150,
            maxWaitMs: 1000,
            readTimeoutMs: 1500,
            applicationScope: "denylist",
            allowBrowserContent: true,
            captureScope: "window",
            fieldSecurity: "denylist",
            visualFallbackApplicationIds: [
                "com.1password.1password",
                "com.apple.Safari",
                "com.google.Chrome",
                "com.apple.loginwindow",
                "org.blenderfoundation.blender",
            ]
        )
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("com.1password.1password", policy: injectedPolicy))
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("com.apple.Safari", policy: injectedPolicy))
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("com.google.Chrome", policy: injectedPolicy))
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("com.apple.loginwindow", policy: injectedPolicy))

        // Unlisted browser candidate ('user-authorized') is strictly denied.
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback(
            "org.blenderfoundation.blender",
            privateState: "user-authorized",
            isBrowserCandidate: true,
            policy: basePolicy
        ))
        // Non-window scope, fieldSecurity: strict, and .axOnly adapters are denied.
        var regionPolicy = basePolicy
        regionPolicy.captureScope = "region"
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("org.blenderfoundation.blender", policy: regionPolicy))
        var strictPolicy = basePolicy
        strictPolicy.fieldSecurity = "strict"
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("org.blenderfoundation.blender", policy: strictPolicy))
        var omittedFieldSecPolicy = basePolicy
        omittedFieldSecPolicy.fieldSecurity = nil
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback("org.blenderfoundation.blender", policy: omittedFieldSecPolicy))
        XCTAssertFalse(ApplicationPolicy.allowsVisualFallback(
            "org.blenderfoundation.blender",
            surfaceMode: DeclarativeAdapter.vscodeFamily.spec.surfaceMode,
            policy: basePolicy
        ))
        XCTAssertEqual(DeclarativeAdapter.vscodeFamily.spec.surfaceMode, .axOnly)
        XCTAssertEqual(DeclarativeAdapter.browserFamily.spec.surfaceMode, .axOnly)
        XCTAssertEqual(DeclarativeAdapter.slack.spec.surfaceMode, .axOnly)
        XCTAssertEqual(DeclarativeAdapter.generic.spec.surfaceMode, .axWithVisualFallback)

        // Invalid language lists and case-duplicate fallback IDs fail `hasValidTextSettings`.
        var badLangs = basePolicy
        badLangs.visualOcrLanguages = []
        XCTAssertFalse(badLangs.hasValidTextSettings)
        badLangs.visualOcrLanguages = ["en-US", "en-US"]
        XCTAssertFalse(badLangs.hasValidTextSettings)
        badLangs.visualOcrLanguages = ["fr-FR"]
        XCTAssertFalse(badLangs.hasValidTextSettings)
        badLangs.visualOcrLanguages = ["en-US", "zh-Hans"]
        XCTAssertTrue(badLangs.hasValidTextSettings)
        XCTAssertEqual(badLangs.resolvedVisualOcrLanguages, ["en-US", "zh-Hans"])

        var dupIds = basePolicy
        dupIds.visualFallbackApplicationIds = ["org.blender.App", "org.blender.app"]
        XCTAssertFalse(dupIds.hasValidTextSettings)
    }

    func testCGWindowIdResolverFailsClosedOnAmbiguity() {
        let targetBounds = QuantizedBounds(x: 0, y: 32, width: 1920, height: 1248)
        let unique = CGWindowIdResolver.resolve(
            pid: 1214,
            windowBounds: targetBounds,
            windowTitle: "scene.blend — Blender",
            candidates: [
                CGWindowCandidate(windowId: 10, ownerPID: 999, layer: 0, bounds: targetBounds, title: "Other"),
                CGWindowCandidate(windowId: 11, ownerPID: 1214, layer: 25, bounds: targetBounds, title: "Overlay"),
                CGWindowCandidate(windowId: 29292, ownerPID: 1214, layer: 0, bounds: QuantizedBounds(x: 0, y: 30, width: 1920, height: 1250), title: nil),
            ]
        )
        XCTAssertEqual(unique, 29292)

        // Two same-bounds windows disambiguated by exact title.
        let disambiguated = CGWindowIdResolver.resolve(
            pid: 1214,
            windowBounds: targetBounds,
            windowTitle: "Main Window",
            candidates: [
                CGWindowCandidate(windowId: 101, ownerPID: 1214, layer: 0, bounds: targetBounds, title: "Background Window"),
                CGWindowCandidate(windowId: 102, ownerPID: 1214, layer: 0, bounds: targetBounds, title: "Main Window"),
            ]
        )
        XCTAssertEqual(disambiguated, 102)

        // Ambiguous same-bounds windows without unique title fail closed to nil.
        let ambiguous = CGWindowIdResolver.resolve(
            pid: 1214,
            windowBounds: targetBounds,
            windowTitle: nil,
            candidates: [
                CGWindowCandidate(windowId: 101, ownerPID: 1214, layer: 0, bounds: targetBounds, title: nil),
                CGWindowCandidate(windowId: 102, ownerPID: 1214, layer: 0, bounds: targetBounds, title: nil),
            ]
        )
        XCTAssertNil(ambiguous)
    }

    func testOpaqueSurfaceClassifierDistinguishesBlenderCanvasFromNativeSaveDialog() {
        let winSize = SurfaceWindowSize(width: 1920, height: 1250)
        // Blender-style opaque window: root AXWindow with title (document) + duplicate titlebar AXStaticText + empty chrome buttons.
        let blenderNodes: [SurfaceNodeRead] = [
            SurfaceNodeRead(
                id: "node-1",
                parentId: nil,
                role: "container",
                text: "* splash.blend — Blender 5.3.1 (/Users/test/splash.blend)",
                observedAtMs: 100,
                bounds: SurfaceBounds(x: 0, y: 0, width: 1920, height: 1250),
                boundsObservedAtMs: 100,
                axRole: "AXWindow"
            ),
            SurfaceNodeRead(
                id: "node-2",
                parentId: "node-1",
                role: "text",
                text: "* splash.blend — Blender 5.3.1",
                observedAtMs: 100,
                bounds: SurfaceBounds(x: 700, y: 6, width: 320, height: 18),
                boundsObservedAtMs: 100,
                axRole: "AXStaticText"
            ),
            SurfaceNodeRead(
                id: "node-3",
                parentId: "node-1",
                role: "other",
                text: nil,
                observedAtMs: 100,
                bounds: SurfaceBounds(x: 10, y: 8, width: 14, height: 14),
                boundsObservedAtMs: 100,
                axRole: "AXButton"
            ),
        ]
        XCTAssertEqual(
            OpaqueSurfaceClassifier.interiorSemanticNodeCount(
                nodes: blenderNodes,
                windowTitle: "* splash.blend — Blender 5.3.1"
            ),
            0
        )
        XCTAssertTrue(OpaqueSurfaceClassifier.shouldUseVisualFallback(
            nodes: blenderNodes,
            focusAbsent: true,
            windowSize: winSize,
            windowTitle: "* splash.blend — Blender 5.3.1",
            surfaceMode: .axWithVisualFallback,
            missingReasons: ["bounded-ax-tree", "tree-role-unsupported"]
        ))
        // Security-pruned subtrees, traversal budget exhaustion, provider refusal, and geometry drift MUST fail closed.
        for blockingReason in [
            "tree-security-pruned",
            "node-security-excluded",
            "tree-time-budget",
            "tree-call-budget",
            "weighted-work-budget",
            "tree-provider-refused",
            "geometry-window-moved",
            "geometry-unavailable",
        ] {
            XCTAssertFalse(
                OpaqueSurfaceClassifier.shouldUseVisualFallback(
                    nodes: blenderNodes,
                    focusAbsent: true,
                    windowSize: winSize,
                    windowTitle: "* splash.blend — Blender 5.3.1",
                    surfaceMode: .axWithVisualFallback,
                    missingReasons: [blockingReason]
                ),
                "OpaqueSurfaceClassifier must fail closed on reason \(blockingReason)"
            )
        }
        // Tiny palette/tooltip below 200x150 stays AX.
        XCTAssertFalse(OpaqueSurfaceClassifier.shouldUseVisualFallback(
            nodes: blenderNodes,
            focusAbsent: true,
            windowSize: SurfaceWindowSize(width: 180, height: 120),
            windowTitle: "* splash.blend — Blender 5.3.1",
            surfaceMode: .axWithVisualFallback
        ))

        // Native NSSavePanel dialog (focus present OR interior AX controls) automatically returns to AX.
        XCTAssertFalse(OpaqueSurfaceClassifier.shouldUseVisualFallback(
            nodes: blenderNodes,
            focusAbsent: false,
            windowSize: winSize,
            windowTitle: "Save",
            surfaceMode: .visualPreferred
        ))
        let saveDialogNodes = blenderNodes + [
            SurfaceNodeRead(
                id: "node-4",
                parentId: "node-1",
                role: "editable",
                text: "splash.blend",
                observedAtMs: 100,
                bounds: SurfaceBounds(x: 220, y: 80, width: 300, height: 24),
                boundsObservedAtMs: 100,
                axRole: "AXTextField"
            ),
        ]
        XCTAssertEqual(
            OpaqueSurfaceClassifier.interiorSemanticNodeCount(nodes: saveDialogNodes, windowTitle: "Save"),
            1
        )
        XCTAssertFalse(OpaqueSurfaceClassifier.shouldUseVisualFallback(
            nodes: saveDialogNodes,
            focusAbsent: true,
            windowSize: winSize,
            windowTitle: "Save",
            surfaceMode: .axWithVisualFallback
        ))
    }

    func testTileHashGridUnchangedRoiFullWindowAndFourthChannelSensitivity() {
        let width = 512
        let height = 512
        let bpp = 4
        let bpr = width * bpp
        let frameA = [UInt8](repeating: 40, count: height * bpr)

        guard let gridA = TileHashGrid.compute(
            pixelWidth: width,
            pixelHeight: height,
            bytesPerRow: bpr,
            bytesPerPixel: bpp,
            windowWidthPt: 512,
            windowHeightPt: 512,
            bytes: frameA
        ) else {
            return XCTFail("expected valid TileHashGrid")
        }
        XCTAssertEqual(gridA.cols, 4)
        XCTAssertEqual(gridA.rows, 4)

        // First frame with nil previous triggers fullWindow.
        if case .fullWindow(let dirty, let total) = gridA.diff(against: nil) {
            XCTAssertEqual(dirty, 16)
            XCTAssertEqual(total, 16)
        } else {
            XCTFail("expected .fullWindow against nil")
        }

        // Identical frame => .unchanged (0 ms Vision OCR).
        XCTAssertEqual(gridA.diff(against: gridA), .unchanged)

        // Mutate ONLY the 4th channel (e.g. Blue in ARGB) inside a single 128x128 tile (1/16 = 6.25% <= 30%).
        var frameRoi = frameA
        for y in 260..<280 {
            for x in 260..<280 {
                frameRoi[y * bpr + x * bpp + 3] = 220
            }
        }
        guard let gridRoi = TileHashGrid.compute(
            pixelWidth: width,
            pixelHeight: height,
            bytesPerRow: bpr,
            bytesPerPixel: bpp,
            windowWidthPt: 512,
            windowHeightPt: 512,
            bytes: frameRoi
        ) else {
            return XCTFail("expected valid ROI grid")
        }
        if case .roi(let padded, let core, let dirty, let total) = gridRoi.diff(against: gridA) {
            XCTAssertEqual(dirty, 1)
            XCTAssertEqual(total, 16)
            XCTAssertEqual(core.x, 256 - TileHashGrid.roiCoreMarginPt, accuracy: 0.01)
            XCTAssertEqual(padded.x, 256 - TileHashGrid.roiPaddingPt, accuracy: 0.01)
            XCTAssertTrue(padded.width > core.width)
        } else {
            XCTFail("expected .roi for single dirty tile")
        }

        // Mutate > 30% of tiles (e.g. diagonal opposite corners so bounding box covers 100%) => .fullWindow.
        var frameLarge = frameA
        frameLarge[4 * bpr + 4 * bpp] = 200
        frameLarge[480 * bpr + 480 * bpp] = 200
        guard let gridLarge = TileHashGrid.compute(
            pixelWidth: width,
            pixelHeight: height,
            bytesPerRow: bpr,
            bytesPerPixel: bpp,
            windowWidthPt: 512,
            windowHeightPt: 512,
            bytes: frameLarge
        ) else {
            return XCTFail("expected valid large-diff grid")
        }
        if case .fullWindow(let dirty, _) = gridLarge.diff(against: gridA) {
            XCTAssertEqual(dirty, 2)
        } else {
            XCTFail("expected .fullWindow when dirty bbox exceeds 30% area")
        }
    }

    func testVisualSurfaceCacheCoalescingQuantizationStableIdsRoiPriorityAndSourceTransition() throws {
        let winSize = SurfaceWindowSize(width: 1000, height: 800)
        let dummyGrid = TileHashGrid(cols: 8, rows: 7, windowWidthPt: 1000, windowHeightPt: 800, pixelWidth: 2000, pixelHeight: 1600, hashes: [UInt64](repeating: 1, count: 56))
        var cache = VisualSurfaceCache()

        // Same-row label + value should coalesce; distant column on same Y must NOT merge.
        let obs1: [VisualOcrObservation] = [
            // Row at y=100 (top-left): "Roughness" at x=100..170 and "0.250" at x=182..220 (gap = 12pt -> merge!)
            VisualOcrObservation(text: "Roughness", normalizedTopLeftRect: SurfaceBounds(x: 0.100, y: 0.125, width: 0.070, height: 0.020)),
            VisualOcrObservation(text: "0.250", normalizedTopLeftRect: SurfaceBounds(x: 0.182, y: 0.126, width: 0.038, height: 0.020)),
            // Separate right panel column at x=750..850 (gap > 500pt -> MUST stay separate!)
            VisualOcrObservation(text: "Outliner", normalizedTopLeftRect: SurfaceBounds(x: 0.750, y: 0.125, width: 0.100, height: 0.020)),
        ]
        cache.applyFullWindow(grid: dummyGrid, observations: obs1, windowSize: winSize)
        XCTAssertEqual(cache.items.count, 2)
        XCTAssertEqual(cache.items[0].text, "Roughness 0.250")
        XCTAssertEqual(cache.items[1].text, "Outliner")
        let roughnessId1 = cache.items[0].id
        let roughnessBounds1 = cache.items[0].bounds

        // 1pt OCR jitter on the same slider + value edit "0.250" -> "0.380" in localized ROI preserves EXACT ID & quantized bounds!
        let roiPadded = SurfaceBounds(x: 80, y: 80, width: 200, height: 60)
        let roiCore = SurfaceBounds(x: 90, y: 90, width: 180, height: 40)
        let roiObs: [VisualOcrObservation] = [
            VisualOcrObservation(text: "Roughness", normalizedTopLeftRect: SurfaceBounds(x: (101.0 - 80.0) / 200.0, y: (101.0 - 80.0) / 60.0, width: 70.0 / 200.0, height: 16.0 / 60.0)),
            VisualOcrObservation(text: "0.380", normalizedTopLeftRect: SurfaceBounds(x: (183.0 - 80.0) / 200.0, y: (101.0 - 80.0) / 60.0, width: 38.0 / 200.0, height: 16.0 / 60.0)),
        ]
        cache.applyRoi(grid: dummyGrid, paddedRectPt: roiPadded, coreRectPt: roiCore, observations: roiObs, windowSize: winSize)
        XCTAssertEqual(cache.items.count, 2)
        XCTAssertEqual(cache.items[0].id, roughnessId1)
        XCTAssertEqual(cache.items[0].bounds, roughnessBounds1)
        XCTAssertEqual(cache.items[0].text, "Roughness 0.380")
        XCTAssertEqual(cache.items[1].text, "Outliner")

        // Active-ROI priority under tight maxNodes budget: populate 60 items, update #55 in ROI, materialize maxNodes = 8.
        var denseObs: [VisualOcrObservation] = []
        for i in 0..<60 {
            denseObs.append(VisualOcrObservation(
                text: "Row \(i) Value \(i)",
                normalizedTopLeftRect: SurfaceBounds(x: 0.05, y: Double(i) * 0.015, width: 0.20, height: 0.012)
            ))
        }
        cache.applyFullWindow(grid: dummyGrid, observations: denseObs, windowSize: winSize)
        XCTAssertEqual(cache.items.count, 60)
        let bottomY = 55.0 * 0.015 * 800.0 // 660pt
        let bottomPadded = SurfaceBounds(x: 20, y: bottomY - 10, width: 260, height: 32)
        let bottomCore = SurfaceBounds(x: 30, y: bottomY - 4, width: 240, height: 20)
        cache.applyRoi(
            grid: dummyGrid,
            paddedRectPt: bottomPadded,
            coreRectPt: bottomCore,
            observations: [
                VisualOcrObservation(
                    text: "Row 55 Value 999",
                    normalizedTopLeftRect: SurfaceBounds(x: (50.0 - 20.0) / 260.0, y: 10.0 / 32.0, width: 200.0 / 260.0, height: 10.0 / 32.0)
                ),
            ],
            windowSize: winSize
        )
        let rootNode = SurfaceNodeRead(
            id: "node-1",
            parentId: nil,
            role: "container",
            text: "scene.blend — Blender 5.3.1 (/Users/test/scene.blend)",
            observedAtMs: 500,
            bounds: SurfaceBounds(x: 0, y: 0, width: 1000, height: 800),
            boundsObservedAtMs: 500,
            axRole: "AXWindow"
        )
        let materialized = cache.materialize(
            rootNode: rootNode,
            windowSize: winSize,
            maxNodes: 8,
            maxTextUnits: 4096,
            observedAtMs: 500,
            prioritizeCurrentGeneration: true
        )
        XCTAssertEqual(materialized.nodes.count, 8)
        XCTAssertEqual(materialized.nodes[0].id, "node-1")
        XCTAssertEqual(materialized.nodes[0].axRole, "AXWindow")
        XCTAssertTrue(materialized.truncated)
        XCTAssertEqual(materialized.missingReasons, ["node-budget"])
        XCTAssertTrue(
            materialized.nodes.contains(where: { $0.text == "Row 55 Value 999" }),
            "Freshly updated ROI control at bottom of window must never be evicted by node budget"
        )
        // Children are emitted with nil axRole and root parentId.
        for child in materialized.nodes.dropFirst() {
            XCTAssertEqual(child.parentId, "node-1")
            XCTAssertEqual(child.role, "text")
            XCTAssertNil(child.axRole)
        }

        // Defensive rootNode text budget clamping when maxTextUnits < root text length.
        let tinyText = cache.materialize(
            rootNode: rootNode,
            windowSize: winSize,
            maxNodes: 8,
            maxTextUnits: 10,
            observedAtMs: 500,
            prioritizeCurrentGeneration: false
        )
        let totalUnits = tinyText.nodes.reduce(0) { $0 + ($1.text?.utf16.count ?? 0) }
        XCTAssertLessThanOrEqual(totalUnits, 10)
        XCTAssertTrue(tinyText.truncated)
        XCTAssertTrue(tinyText.missingReasons.contains("text-budget"))

        // SurfaceBaseline transitions cleanly between "ax.tree" and "vision.ocr" with monotonically increasing revision.
        let baseline = SurfaceBaseline()
        let geom = SurfaceGeometry(windowSize: winSize, observedAtMs: 500)
        let s1 = baseline.snapshot(surfaceId: "surf-1", scope: "window", nodes: [rootNode], complete: true, matchingKnown: true, truncated: false, missingReasons: [], geometry: geom, source: "ax.tree")
        XCTAssertEqual(s1.revision, 1)
        XCTAssertEqual(s1.mode, "full")
        XCTAssertEqual(s1.source, "ax.tree")

        let ocrChild1 = SurfaceNodeRead(id: "ocr-r8-c6", parentId: "node-1", role: "text", text: "Roughness 0.250", observedAtMs: 500, bounds: SurfaceBounds(x: 100, y: 100, width: 120, height: 16), boundsObservedAtMs: 500)
        let s2 = baseline.snapshot(surfaceId: "surf-1", scope: "window", nodes: [rootNode, ocrChild1], complete: true, matchingKnown: true, truncated: false, missingReasons: [], geometry: geom, source: "vision.ocr")
        XCTAssertEqual(s2.revision, 2)
        XCTAssertEqual(s2.mode, "full", "Source switch from ax.tree to vision.ocr must emit full keyframe, not diff")
        XCTAssertEqual(s2.source, "vision.ocr")

        let ocrChild2 = SurfaceNodeRead(id: "ocr-r8-c6", parentId: "node-1", role: "text", text: "Roughness 0.380", observedAtMs: 600, bounds: SurfaceBounds(x: 100, y: 100, width: 120, height: 16), boundsObservedAtMs: 600)
        let geom2 = SurfaceGeometry(windowSize: winSize, observedAtMs: 600)
        let root2 = SurfaceNodeRead(id: "node-1", parentId: nil, role: "container", text: rootNode.text, observedAtMs: 600, bounds: rootNode.bounds, boundsObservedAtMs: 600, axRole: "AXWindow")
        let s3 = baseline.snapshot(surfaceId: "surf-1", scope: "window", nodes: [root2, ocrChild2], complete: true, matchingKnown: true, truncated: false, missingReasons: [], geometry: geom2, source: "vision.ocr")
        XCTAssertEqual(s3.revision, 3)
        XCTAssertEqual(s3.mode, "diff")
        XCTAssertEqual(s3.baseRevision, 2)
        XCTAssertEqual(s3.updated, ["ocr-r8-c6"])
        XCTAssertEqual(s3.added, [])
        XCTAssertEqual(s3.removed, [])

        // Validate wire serialization through ContractValidator!
        let validator = try ContractValidator()
        let wireMsg: JSONValue = .object([
            "protocolVersion": .number(1),
            "type": .string("observation"),
            "instanceId": .string("inst-1"),
            "eventId": .string("inst-1:3"),
            "seq": .number(3),
            "eventTimeMs": .number(600),
            "monotonicMs": .number(600),
            "target": .object([
                "kind": .string("resolved"),
                "identity": .object([
                    "deviceId": .string("dev-1"),
                    "osSessionId": .string("sess-1"),
                    "desktopId": .string("desk-1"),
                    "processId": .number(1214),
                    "processStartTime": .string("unix-ms:1700000000000.000"),
                    "applicationId": .string("org.blenderfoundation.blender"),
                    "windowId": .string("win-1"),
                    "windowGeneration": .number(1),
                ]),
            ]),
            "stamp": .object([
                "captureEpoch": .number(1),
                "foregroundGeneration": .number(1),
                "focusGeneration": .number(1),
                "policyRevision": .number(1),
            ]),
            "actor": .string("unknown"),
            "relatedActionIds": .array([]),
            "payload": .object([
                "kind": .string("surface.snapshot"),
                "snapshotId": .string("snap-3"),
                "surfaceId": .string(s3.surfaceId),
                "revision": .number(Double(s3.revision)),
                "source": .string(s3.source),
                "scope": .string(s3.scope),
                "mode": .string(s3.mode),
                "baseRevision": .number(Double(s3.baseRevision!)),
                "changes": .object([
                    "added": .array([]),
                    "updated": .array([.string("ocr-r8-c6")]),
                    "removed": .array([]),
                ]),
                "nodes": .array(s3.nodes.map(\.json)),
                "geometry": geom2.json,
                "captureStartMs": .number(600),
                "captureEndMs": .number(600),
                "coverage": .object([
                    "status": .string("complete"),
                    "truncated": .bool(false),
                    "missingReasons": .array([]),
                ]),
                "gate": .object([
                    "secure": .string("not-declared-sensitive"),
                    "privateState": .string("normal"),
                    "policyRevision": .number(1),
                ]),
                "consistency": .string("non-atomic"),
            ]),
        ])
        XCTAssertNoThrow(try validator.validateMessage(wireMsg))
    }

    func testWireEnvelopeBuilderAndSnapshotDeduplicatorPreserveVisionOcrSourceAndSuppressDuplicates() throws {
        let winSize = SurfaceWindowSize(width: 1920, height: 1250)
        let geom1 = SurfaceGeometry(windowSize: winSize, observedAtMs: 1000)
        let root1 = SurfaceNodeRead(
            id: "node-1",
            parentId: nil,
            role: "container",
            text: "scene.blend — Blender 5.3.1",
            observedAtMs: 1000,
            bounds: SurfaceBounds(x: 0, y: 0, width: 1920, height: 1250),
            boundsObservedAtMs: 1000,
            axRole: "AXWindow"
        )
        let child1 = SurfaceNodeRead(
            id: "ocr-r40-c89",
            parentId: "node-1",
            role: "text",
            text: "Roughness 0.250",
            observedAtMs: 1000,
            bounds: SurfaceBounds(x: 1424, y: 480, width: 128, height: 16),
            boundsObservedAtMs: 1000
        )
        let snap1 = SurfaceReadResult(
            surfaceId: "surf-1",
            revision: 1,
            scope: "window",
            mode: "full",
            nodes: [root1, child1],
            baseRevision: nil,
            added: [],
            updated: [],
            removed: [],
            truncated: false,
            missingReasons: [],
            complete: true,
            geometry: geom1,
            source: "vision.ocr"
        )
        let gate = ContentGate(secure: "not-declared-sensitive", privateState: "normal", policyRevision: 1)
        let payload = WireEnvelopeBuilder.surfaceSnapshotPayload(
            surface: snap1,
            fixture: false,
            captureStartMs: 1000,
            captureEndMs: 1010,
            gate: gate,
            rebaseDiffToFull: false
        )
        XCTAssertEqual(payload["source"], .string("vision.ocr"))

        let target = WireTarget.resolved(
            deviceId: "dev-1",
            osSessionId: "sess-1",
            desktopId: "desk-1",
            application: ApplicationIdentity(
                applicationId: "org.blenderfoundation.blender",
                processId: 1214,
                processStartTime: "unix-ms:1700000000000.000"
            ),
            windowId: "win-1",
            windowGeneration: 1
        )
        let stamp = CaptureStamp(captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1)
        var dedup = SnapshotDeduplicator()

        // First vision.ocr window snapshot is emitted.
        XCTAssertEqual(
            dedup.decideSurface(
                target: target,
                stamp: stamp,
                focusAbsent: true,
                fixture: false,
                surface: snap1,
                captureStartMs: 1000,
                captureEndMs: 1010,
                monotonicMs: 1010,
                gate: gate
            ),
            .emit(rebaseDiffToFull: false)
        )

        // Identical content/bounds with later timestamps is suppressed.
        var snapSame = snap1
        snapSame.revision = 2
        snapSame.nodes = snap1.nodes.map {
            var n = $0
            n.observedAtMs = 2000
            n.boundsObservedAtMs = 2000
            return n
        }
        snapSame.geometry = SurfaceGeometry(windowSize: winSize, observedAtMs: 2000)
        XCTAssertEqual(
            dedup.decideSurface(
                target: target,
                stamp: stamp,
                focusAbsent: true,
                fixture: false,
                surface: snapSame,
                captureStartMs: 2000,
                captureEndMs: 2010,
                monotonicMs: 2010,
                gate: gate
            ),
            .skip
        )

        // Region-scoped vision.ocr snapshot fails SnapshotDeduplicator validation (never cached as a valid fingerprint).
        var badRegion = snap1
        badRegion.scope = "region"
        badRegion.revision = 3
        XCTAssertEqual(
            dedup.decideSurface(
                target: target,
                stamp: stamp,
                focusAbsent: true,
                fixture: false,
                surface: badRegion,
                captureStartMs: 2500,
                captureEndMs: 2510,
                monotonicMs: 2510,
                gate: gate
            ),
            .emit(rebaseDiffToFull: false)
        )
        // Repeating the exact same invalid region-scoped vision.ocr snapshot is NEVER deduplicated (.skip) because current == nil.
        XCTAssertEqual(
            dedup.decideSurface(
                target: target,
                stamp: stamp,
                focusAbsent: true,
                fixture: false,
                surface: badRegion,
                captureStartMs: 2500,
                captureEndMs: 2510,
                monotonicMs: 2510,
                gate: gate
            ),
            .emit(rebaseDiffToFull: false)
        )
    }

    func testSplitColumnNumericPairingAndParameterPriorityUnderBudget() {
        let winSize = SurfaceWindowSize(width: 1920, height: 1250)
        let dummyGrid = TileHashGrid(cols: 15, rows: 10, windowWidthPt: 1920, windowHeightPt: 1250, pixelWidth: 3840, pixelHeight: 2500, hashes: [UInt64](repeating: 7, count: 150))
        var cache = VisualSurfaceCache()

        // Blender-style split properties panel: label ends at x=1740, numeric value starts at x=1812 (72pt gap).
        // Meanwhile two non-numeric labels separated by 72pt must NOT merge across columns.
        let obs: [VisualOcrObservation] = [
            VisualOcrObservation(text: "Noise Threshold", normalizedTopLeftRect: SurfaceBounds(x: 1652.0 / 1920.0, y: 244.0 / 1250.0, width: 88.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "0.1000", normalizedTopLeftRect: SurfaceBounds(x: 1812.0 / 1920.0, y: 244.0 / 1250.0, width: 40.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "Max Samples", normalizedTopLeftRect: SurfaceBounds(x: 1668.0 / 1920.0, y: 400.0 / 1250.0, width: 72.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "700", normalizedTopLeftRect: SurfaceBounds(x: 1812.0 / 1920.0, y: 404.0 / 1250.0, width: 20.0 / 1920.0, height: 8.0 / 1250.0)),
            VisualOcrObservation(text: "LeftHeader", normalizedTopLeftRect: SurfaceBounds(x: 100.0 / 1920.0, y: 40.0 / 1250.0, width: 80.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "RightHeader", normalizedTopLeftRect: SurfaceBounds(x: 252.0 / 1920.0, y: 40.0 / 1250.0, width: 80.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "Filter Glossy", normalizedTopLeftRect: SurfaceBounds(x: 1672.0 / 1920.0, y: 860.0 / 1250.0, width: 68.0 / 1920.0, height: 14.0 / 1250.0)),
            VisualOcrObservation(text: "1.00", normalizedTopLeftRect: SurfaceBounds(x: 1812.0 / 1920.0, y: 860.0 / 1250.0, width: 28.0 / 1920.0, height: 14.0 / 1250.0)),
        ]
        cache.applyFullWindow(grid: dummyGrid, observations: obs, windowSize: winSize)

        let texts = Set(cache.items.map(\.text))
        XCTAssertTrue(texts.contains("Noise Threshold 0.1000"), "Expected split-column label + numeric value coalescing: \(texts)")
        XCTAssertTrue(texts.contains("Max Samples 700"), "Expected slight-Y-offset split-column pairing: \(texts)")
        XCTAssertTrue(texts.contains("Filter Glossy 1.00"), "Expected bottom property pairing: \(texts)")
        XCTAssertTrue(texts.contains("LeftHeader") && texts.contains("RightHeader"), "Non-numeric labels 72pt apart must never merge")

        // Under a tight maxNodes = 4 budget (1 root + 3 OCR slots), all 3 parameter+value readouts must beat plain static headers!
        let root = SurfaceNodeRead(id: "node-1", parentId: nil, role: "container", text: "scene.blend", observedAtMs: 100, bounds: SurfaceBounds(x: 0, y: 0, width: 1920, height: 1250), boundsObservedAtMs: 100, axRole: "AXWindow")
        let mat = cache.materialize(rootNode: root, windowSize: winSize, maxNodes: 4, maxTextUnits: 4096, observedAtMs: 100, prioritizeCurrentGeneration: false)
        let selectedTexts = Set(mat.nodes.dropFirst().compactMap(\.text))
        XCTAssertEqual(selectedTexts, ["Noise Threshold 0.1000", "Max Samples 700", "Filter Glossy 1.00"])
    }

    func testCrossTileBoundaryRoiExpansionEvictsMergedBlenderRowCleanly() {
        // Real 1920x1250 Blender geometry: cols=15, tileW=128pt, Tile 14 starts at x=1792.
        let winSize = SurfaceWindowSize(width: 1920, height: 1250)
        let dummyGrid = TileHashGrid(
            cols: 15,
            rows: 10,
            windowWidthPt: 1920,
            windowHeightPt: 1250,
            pixelWidth: 3840,
            pixelHeight: 2500,
            hashes: [UInt64](repeating: 1, count: 150)
        )
        var cache = VisualSurfaceCache()
        // Row "Noise Threshold 0.1000" spans x=1652..1852 (center cx=1752 in Tile 13; value "0.1000" in Tile 14).
        cache.applyFullWindow(
            grid: dummyGrid,
            observations: [
                VisualOcrObservation(
                    text: "Noise Threshold",
                    normalizedTopLeftRect: SurfaceBounds(x: 1652.0 / 1920.0, y: 244.0 / 1250.0, width: 124.0 / 1920.0, height: 16.0 / 1250.0)
                ),
                VisualOcrObservation(
                    text: "0.1000",
                    normalizedTopLeftRect: SurfaceBounds(x: 1796.0 / 1920.0, y: 244.0 / 1250.0, width: 56.0 / 1920.0, height: 16.0 / 1250.0)
                ),
                VisualOcrObservation(
                    text: "Outliner",
                    normalizedTopLeftRect: SurfaceBounds(x: 1260.0 / 1920.0, y: 128.0 / 1250.0, width: 100.0 / 1920.0, height: 16.0 / 1250.0)
                ),
            ],
            windowSize: winSize
        )
        XCTAssertEqual(cache.items.count, 2)
        XCTAssertTrue(cache.items.contains(where: { $0.text == "Noise Threshold 0.1000" }))

        // Only Tile 14 goes dirty (core starts at x=1784, right of originalRow's center cx=1752).
        let rawCore = SurfaceBounds(x: 1784, y: 200, width: 136, height: 144)
        guard let expanded = cache.expandedRoiRects(coreRectPt: rawCore, windowSize: winSize) else {
            return XCTFail("expected expanded ROI within 30% area")
        }
        // Expanded core must enclose the entire left half of "Noise Threshold" (<= 1652).
        XCTAssertLessThanOrEqual(expanded.coreRectPt.x, 1652.0)

        // Simulate cropped OCR on expanded.paddedRectPt recognizing the updated value "0.2500".
        let p = expanded.paddedRectPt
        cache.applyRoi(
            grid: dummyGrid,
            paddedRectPt: p,
            coreRectPt: expanded.coreRectPt,
            observations: [
                VisualOcrObservation(
                    text: "Noise Threshold",
                    normalizedTopLeftRect: SurfaceBounds(x: (1652.0 - p.x) / p.width, y: (244.0 - p.y) / p.height, width: 124.0 / p.width, height: 16.0 / p.height)
                ),
                VisualOcrObservation(
                    text: "0.2500",
                    normalizedTopLeftRect: SurfaceBounds(x: (1796.0 - p.x) / p.width, y: (244.0 - p.y) / p.height, width: 56.0 / p.width, height: 16.0 / p.height)
                ),
            ],
            windowSize: winSize
        )
        XCTAssertEqual(cache.items.count, 2, "Old cross-tile row must be cleanly evicted without duplicating old + new values")
        XCTAssertFalse(cache.items.contains(where: { $0.text.contains("0.1000") }))
        XCTAssertTrue(cache.items.contains(where: { $0.text == "Noise Threshold 0.2500" }))
        XCTAssertTrue(cache.items.contains(where: { $0.text == "Outliner" }))
    }

    func testExpandedRoiRectsConvergesAcrossThreeHopStaircaseAndRoiToUnchangedIsIdempotent() {
        let winSize = SurfaceWindowSize(width: 1000, height: 1000)
        let dummyGrid = TileHashGrid(
            cols: 8,
            rows: 8,
            windowWidthPt: 1000,
            windowHeightPt: 1000,
            pixelWidth: 1000,
            pixelHeight: 1000,
            hashes: [UInt64](repeating: 3, count: 64)
        )
        var cache = VisualSurfaceCache()
        // 3-hop overlapping staircase chain A -> B -> C in same vertical band:
        // rawCore = (500, 100, 144, 144) intersects A(400..520), A intersects B(300..420), B intersects C(200..320).
        cache.applyFullWindow(
            grid: dummyGrid,
            observations: [
                VisualOcrObservation(text: "RowA", normalizedTopLeftRect: SurfaceBounds(x: 0.400, y: 0.110, width: 0.120, height: 0.016)),
                VisualOcrObservation(text: "RowB", normalizedTopLeftRect: SurfaceBounds(x: 0.300, y: 0.150, width: 0.120, height: 0.016)),
                VisualOcrObservation(text: "RowC", normalizedTopLeftRect: SurfaceBounds(x: 0.200, y: 0.190, width: 0.120, height: 0.016)),
            ],
            windowSize: winSize
        )
        let rawCore = SurfaceBounds(x: 500, y: 100, width: 144, height: 144)
        guard let expanded = cache.expandedRoiRects(coreRectPt: rawCore, windowSize: winSize) else {
            return XCTFail("expected 3-hop staircase expansion to converge under 30% area")
        }
        // True fixed point must enclose all 3 hops down to x <= 200.
        XCTAssertLessThanOrEqual(expanded.coreRectPt.x, 200.0)
        XCTAssertNil(cache.expandedRoiRects(coreRectPt: SurfaceBounds(x: .nan, y: 0, width: 100, height: 100), windowSize: winSize))

        // Dense window .roi -> .unchanged idempotency: materialized node set must stay identical!
        var denseCache = VisualSurfaceCache()
        var denseObs: [VisualOcrObservation] = []
        for i in 0..<60 {
            denseObs.append(VisualOcrObservation(
                text: "Param \(i) \(i).00",
                normalizedTopLeftRect: SurfaceBounds(x: 0.05, y: Double(i) * 0.015, width: 0.20, height: 0.012)
            ))
        }
        denseCache.applyFullWindow(grid: dummyGrid, observations: denseObs, windowSize: winSize)
        let bottomY = 55.0 * 0.015 * 1000.0
        let padded = SurfaceBounds(x: 20, y: bottomY - 12, width: 260, height: 36)
        let core = SurfaceBounds(x: 30, y: bottomY - 4, width: 240, height: 20)
        denseCache.applyRoi(
            grid: dummyGrid,
            paddedRectPt: padded,
            coreRectPt: core,
            observations: [
                VisualOcrObservation(
                    text: "Param 55 99.99",
                    normalizedTopLeftRect: SurfaceBounds(x: (50.0 - 20.0) / 260.0, y: 12.0 / 36.0, width: 200.0 / 260.0, height: 12.0 / 36.0)
                ),
            ],
            windowSize: winSize
        )
        let root = SurfaceNodeRead(id: "node-1", parentId: nil, role: "container", text: "scene.blend", observedAtMs: 100, bounds: SurfaceBounds(x: 0, y: 0, width: 1000, height: 1000), boundsObservedAtMs: 100, axRole: "AXWindow")
        let afterRoi = denseCache.materialize(rootNode: root, windowSize: winSize, maxNodes: 10, maxTextUnits: 4096, observedAtMs: 100, prioritizeCurrentGeneration: true)
        denseCache.applyUnchanged(grid: dummyGrid)
        let afterUnchanged = denseCache.materialize(rootNode: root, windowSize: winSize, maxNodes: 10, maxTextUnits: 4096, observedAtMs: 200, prioritizeCurrentGeneration: true)
        XCTAssertEqual(afterRoi.nodes.map(\.id), afterUnchanged.nodes.map(\.id))
        XCTAssertEqual(afterRoi.nodes.map(\.text), afterUnchanged.nodes.map(\.text))
        XCTAssertTrue(afterUnchanged.nodes.contains(where: { $0.text == "Param 55 99.99" }))
    }

    func testDaemonSurfaceValidationGatesVisionOcrAndRejectsPipeAVision() {
        let app = ApplicationIdentity(applicationId: "org.blenderfoundation.blender", processId: 1214, processStartTime: "t1")
        let identity = WorkerSurfaceIdentity(sessionId: "s1", windowId: "w1", nodeId: "n1", surfaceId: "surf-1", windowGeneration: 1, focusGeneration: 1)
        let allowedPolicy = CapturePolicy(
            enabled: true,
            allowedApplicationIds: [],
            maxTextCodeUnits: 4096,
            maxPending: 16,
            debounceMs: 150,
            maxWaitMs: 1000,
            readTimeoutMs: 1500,
            applicationScope: "denylist",
            captureScope: "window",
            maxTreeNodes: 48,
            fieldSecurity: "denylist",
            visualFallbackApplicationIds: ["org.blenderfoundation.blender"]
        )
        let visionSurface = SurfaceReadResult(
            surfaceId: "surf-1",
            revision: 1,
            scope: "window",
            mode: "full",
            nodes: [SurfaceNodeRead(id: "node-1", role: "container", text: "Blender", observedAtMs: 100, axRole: "AXWindow")],
            baseRevision: nil,
            added: [],
            updated: [],
            removed: [],
            truncated: false,
            missingReasons: [],
            complete: true,
            geometry: SurfaceGeometry(windowSize: SurfaceWindowSize(width: 1920, height: 1250), observedAtMs: 100),
            source: "vision.ocr"
        )
        let pipeBResponse = SurfaceReadResponse(
            token: "tok-1",
            application: app,
            sessionIdentity: identity,
            surface: visionSurface,
            captureStartMs: 100,
            captureEndMs: 120
        )

        // Authorized unfocused normal window vision.ocr passes daemon validation.
        XCTAssertTrue(pipeBResponse.validSurface(
            policy: allowedPolicy,
            expectedApplication: app,
            expectedIdentity: identity,
            expectedFocusAbsent: true,
            expectedPrivateState: "normal"
        ))
        // Focused (focusAbsent=false), user-authorized browser candidate, strict fieldSecurity, or unauthorized app all fail closed.
        XCTAssertFalse(pipeBResponse.validSurface(
            policy: allowedPolicy,
            expectedApplication: app,
            expectedIdentity: identity,
            expectedFocusAbsent: false,
            expectedPrivateState: "normal"
        ))
        XCTAssertFalse(pipeBResponse.validSurface(
            policy: allowedPolicy,
            expectedApplication: app,
            expectedIdentity: identity,
            expectedFocusAbsent: true,
            expectedPrivateState: "user-authorized"
        ))
        var strictPolicy = allowedPolicy
        strictPolicy.fieldSecurity = "strict"
        XCTAssertFalse(pipeBResponse.validSurface(
            policy: strictPolicy,
            expectedApplication: app,
            expectedIdentity: identity,
            expectedFocusAbsent: true,
            expectedPrivateState: "normal"
        ))
        var unauthorizedPolicy = allowedPolicy
        unauthorizedPolicy.visualFallbackApplicationIds = []
        XCTAssertFalse(pipeBResponse.validSurface(
            policy: unauthorizedPolicy,
            expectedApplication: app,
            expectedIdentity: identity,
            expectedFocusAbsent: true,
            expectedPrivateState: "normal"
        ))
        // Pipe A ReadResult.validSurface strictly rejects non-ax.tree surface sources.
        var pipeAResult = ReadResult(token: "tok-a", application: app, captureStartMs: 100, captureEndMs: 120)
        pipeAResult.sessionIdentity = identity
        pipeAResult.surface = visionSurface
        XCTAssertFalse(pipeAResult.validSurface(policy: allowedPolicy))
    }

    func testNumericSafetyRejectsNonFiniteAndOversizedInputsWithoutTrapping() {
        // Non-finite Vision rect must fail closed to zero rect, never fabricate full width/height.
        let nanObs = VisualOcrObservation(
            text: "Bad",
            visionBottomLeftRect: SurfaceBounds(x: .nan, y: 0.1, width: .nan, height: .infinity)
        )
        XCTAssertEqual(nanObs.normalizedTopLeftRect, SurfaceBounds(x: 0, y: 0, width: 0, height: 0))

        // Huge windowWidthPt and invalid dimensions fail closed without integer overflow traps.
        XCTAssertNil(TileHashGrid.compute(
            pixelWidth: 100,
            pixelHeight: 100,
            bytesPerRow: 400,
            bytesPerPixel: 4,
            windowWidthPt: 1e300,
            windowHeightPt: 800,
            bytes: [UInt8](repeating: 0, count: 40_000)
        ))
        XCTAssertNil(TileHashGrid.compute(
            pixelWidth: Int.max,
            pixelHeight: 10,
            bytesPerRow: 100,
            bytesPerPixel: 4,
            windowWidthPt: 800,
            windowHeightPt: 600,
            bytes: []
        ))
        // Malformed public TileHashGrid init with mismatched hashes/cols/rows fails closed to .fullWindow without out-of-bounds crash.
        let badGrid = TileHashGrid(cols: 10, rows: 10, windowWidthPt: .infinity, windowHeightPt: 800, pixelWidth: 100, pixelHeight: 100, hashes: [1, 2])
        if case .fullWindow = badGrid.diff(against: badGrid) {
            // Expected fail-closed fullWindow.
        } else {
            XCTFail("expected fail-closed .fullWindow for malformed TileHashGrid")
        }
        // Invalid windowSize (> 1_000_000 or non-finite) returns zero bounds safely.
        XCTAssertEqual(
            VisualSurfaceCache.quantizeBounds(SurfaceBounds(x: 10, y: 10, width: 50, height: 20), windowSize: SurfaceWindowSize(width: .infinity, height: 800)),
            SurfaceBounds(x: 0, y: 0, width: 0, height: 0)
        )
        XCTAssertFalse(OpaqueSurfaceClassifier.shouldUseVisualFallback(
            nodes: [],
            focusAbsent: true,
            windowSize: SurfaceWindowSize(width: 2_000_000, height: 800),
            windowTitle: nil,
            surfaceMode: .axWithVisualFallback
        ))
    }
}
