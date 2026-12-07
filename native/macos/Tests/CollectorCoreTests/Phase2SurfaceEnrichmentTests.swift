import XCTest
import HistoryContract
@testable import CollectorCore

final class Phase2SurfaceEnrichmentTests: XCTestCase {
    private struct MockNode {
        var role: String
        var subrole: TextSecurityGate.SubroleRead = .noValue
        var protectedContent: TextSecurityGate.ProtectedContentRead = .value(false)
        var children: [Int] = []
        var parent: Int? = nil
        var isFocused = false
        var isEnabled: Bool? = true
        var text: String? = nil
        var title: String? = nil
        var description: String? = nil
        var displayText: String? = nil
        var bounds: SurfaceAbsoluteRect? = nil
        var controlRawValue: AXControlRawValue? = nil
        var controlValueDescription: String? = nil
        var controlValuePruned: WeightedSurfaceTraversalReason? = nil
        var controlValueFatal: SurfaceReadFailure? = nil
    }

    private final class MockBackend: AXSurfaceBackend {
        var nodes: [Int: MockNode]
        var windowRect: SurfaceAbsoluteRect?
        var inspected: [Int] = []
        var securityInspected: [Int] = []
        var childPages: [(Int, Int, Int)] = []
        var textReads: [Int] = []
        var controlValueReads: [Int] = []
        var onSecurityReverify: ((Int) -> AXBackendSecurityInspection?)?

        init(_ nodes: [Int: MockNode], windowRect: SurfaceAbsoluteRect? = SurfaceAbsoluteRect(x: 100, y: 200, width: 1000, height: 700)) {
            self.nodes = nodes
            self.windowRect = windowRect
        }

        func verifyDesktopAndApplication() -> SurfaceReadFailure? { nil }

        func inspectBackendNode(_ index: Int, isRoot: Bool) -> AXBackendInspection {
            inspected.append(index)
            guard let node = nodes[index] else { return .pruned(.providerRefused) }
            let composed = node.displayText ?? SafeAXDisplayText.compose(
                role: node.role,
                title: node.title,
                description: node.description,
                url: nil,
                maxUnits: 256
            )
            let label = SafeAXDisplayText.label(title: node.title, description: node.description, maxUnits: 256)
            return .allowed(
                role: node.role,
                subrole: node.subrole,
                protectedContent: node.protectedContent,
                childCount: node.children.count,
                isFocused: node.isFocused,
                observedAtMs: Int64(1_000 + index),
                isEnabled: node.isEnabled,
                displayText: composed,
                windowTitle: isRoot ? node.title : nil,
                absoluteRect: node.bounds,
                identifier: nil,
                label: label,
                title: node.title,
                description: node.description
            )
        }

        func inspectBackendNodeSecurity(_ index: Int, isRoot: Bool) -> AXBackendSecurityInspection {
            securityInspected.append(index)
            if let override = onSecurityReverify?(index) {
                return override
            }
            guard let node = nodes[index] else { return .pruned(.providerRefused) }
            return .allowed(
                role: node.role,
                subrole: node.subrole,
                protectedContent: node.protectedContent,
                isFocused: node.isFocused
            )
        }

        func parentBackendNode(of index: Int) -> Int? { nodes[index]?.parent }

        func childrenBackendPage(of index: Int, expectedRole: String, offset: Int, limit: Int) -> WeightedSurfaceChildrenRead<Int> {
            childPages.append((index, offset, limit))
            guard let node = nodes[index], node.role == expectedRole else { return .unavailable(.providerRefused) }
            return .values(Array(node.children.dropFirst(offset).prefix(limit)))
        }

        func readBackendNodeText(_ index: Int, expectedRole: String, maxUnits: Int, staticTextProbe: StaticTextPolicy) -> AXBackendTextRead {
            textReads.append(index)
            guard let node = nodes[index], node.role == expectedRole, let text = node.text else {
                return .unavailable(reasons: ["node-text-unavailable"])
            }
            let slice = boundedUTF16Slice(text, start: 0, length: min(text.utf16.count, maxUnits)) ?? ""
            return .text(value: slice, complete: slice.utf16.count == text.utf16.count, reasons: [])
        }

        func readBackendControlValue(_ index: Int, expectedRole: String, maxUnits: Int) -> AXBackendControlValueRead {
            controlValueReads.append(index)
            guard let node = nodes[index], node.role == expectedRole else { return .unavailable }
            if let fatal = node.controlValueFatal { return .fatal(fatal) }
            if let pruned = node.controlValuePruned { return .pruned(pruned) }
            if node.controlRawValue == nil && node.controlValueDescription == nil {
                return .unavailable
            }
            return .value(rawValue: node.controlRawValue, valueDescription: node.controlValueDescription)
        }

        func readBackendNodeBounds(_ index: Int, windowRect: SurfaceAbsoluteRect) -> (SurfaceBounds, Int64)? {
            guard let rect = nodes[index]?.bounds, let rel = rect.relative(to: windowRect) else { return nil }
            return (rel, Int64(1_000 + index))
        }

        func readBackendWindowRect() -> SurfaceAbsoluteRect? { windowRect }
        func verifyFinalSurfaceBoundary() -> SurfaceReadFailure? { nil }
    }

    private final class FixedClock: CollectorClock {
        var monotonicMs: Int64 = 100
        var unixMs: Int64 = 1_700_000_000_000
    }

    // MARK: - 1. SafeAXControlValue formatting & policy rules

    func testSafeAXControlValueFormatsAllSevenRolesCleanlyAndEnforcesPolicy() {
        XCTAssertEqual(SafeAXControlValue.allowedRoles, [
            "AXSlider", "AXValueIndicator", "AXPopUpButton", "AXComboBox",
            "AXCheckBox", "AXRadioButton", "AXIncrementor",
        ])

        // Slider with AXValueDescription preferred over raw float.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXSlider",
                title: "Exposure",
                description: nil,
                rawValue: .number(0.725),
                valueDescription: "+1.5 EV",
                maxUnits: 128
            ),
            "Exposure: +1.5 EV"
        )
        // Slider with raw float cleans floating-point noise & integers.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXSlider",
                title: "Gain",
                description: nil,
                rawValue: .number(72.0),
                valueDescription: nil,
                maxUnits: 128
            ),
            "Gain: 72"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXValueIndicator",
                title: "Progress",
                description: nil,
                rawValue: .number(0.30000000000000004),
                valueDescription: nil,
                maxUnits: 128
            ),
            "Progress: 0.3"
        )
        XCTAssertEqual(SafeAXControlValue.formatNumber(-0.0), "0")
        XCTAssertEqual(SafeAXControlValue.formatNumber(-3.5), "-3.5")
        XCTAssertEqual(SafeAXControlValue.formatNumber(0.0005), "0.0005")
        XCTAssertNil(SafeAXControlValue.formatNumber(.nan))
        XCTAssertNil(SafeAXControlValue.formatNumber(.infinity))
        XCTAssertNil(SafeAXControlValue.formatNumber(1e16))

        // NSPopUpButton label deduplication (AXTitle mirrors selected item, AXDescription holds parameter name).
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXPopUpButton",
                title: "sRGB",
                description: "Color Space",
                rawValue: .string("sRGB"),
                valueDescription: nil,
                maxUnits: 128
            ),
            "Color Space: sRGB"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXPopUpButton",
                title: "sRGB",
                description: nil,
                rawValue: .string("sRGB"),
                valueDescription: nil,
                maxUnits: 128
            ),
            "sRGB"
        )

        // Toggle states on AXCheckBox & AXRadioButton across Bool / Number / String.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXCheckBox", title: "Auto Mode", description: nil, rawValue: .number(1), valueDescription: nil, maxUnits: 128),
            "Auto Mode: on"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXCheckBox", title: "Auto Mode", description: nil, rawValue: .number(0), valueDescription: nil, maxUnits: 128),
            "Auto Mode: off"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXCheckBox", title: "All Tracks", description: nil, rawValue: .number(2), valueDescription: nil, maxUnits: 128),
            "All Tracks: mixed"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXCheckBox", title: "AppKit Mixed", description: nil, rawValue: .number(-1), valueDescription: nil, maxUnits: 128),
            "AppKit Mixed: mixed"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXRadioButton", title: "Linear", description: nil, rawValue: .bool(true), valueDescription: nil, maxUnits: 128),
            "Linear: on"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXRadioButton", title: "Log", description: nil, rawValue: .string("0"), valueDescription: nil, maxUnits: 128),
            "Log: off"
        )

        // Incrementor & unlabeled control & unavailable value fallback & PUA/noise stripping & UTF-16 clamping.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXIncrementor", title: "Steps", description: nil, rawValue: .number(16), valueDescription: nil, maxUnits: 128),
            "Steps: 16"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXSlider", title: "\u{E001}", description: "\u{200B} ", rawValue: .number(42.5), valueDescription: nil, maxUnits: 128),
            "42.5"
        )
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(role: "AXCheckBox", title: "Fallback Label", description: nil, rawValue: nil, valueDescription: nil, maxUnits: 128),
            "Fallback Label"
        )
        // Verbose AXDescription must truncate the label first so the value readout is preserved.
        let verboseDesc = String(repeating: "Exposure compensation setting help ", count: 6)
        let preserved = SafeAXControlValue.formatReadout(
            role: "AXSlider",
            title: nil,
            description: verboseDesc,
            rawValue: .number(1.5),
            valueDescription: "+1.5 EV",
            maxUnits: 32
        )
        XCTAssertEqual(preserved?.hasSuffix(": +1.5 EV"), true, "Expected value preserved, got \(String(describing: preserved))")
        XCTAssertLessThanOrEqual(preserved?.utf16.count ?? 0, 32)

        // UTF-16 surrogate pair boundary must never split astral character 𠮷 (2 UTF-16 units).
        // With maxUnits = 7, "T" (1) + ": " (2) + "A𠮷B" (4) = 7 preserves the full value.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXComboBox",
                title: "Tag",
                description: nil,
                rawValue: .string("A𠮷B"),
                valueDescription: nil,
                maxUnits: 7
            ),
            "T: A𠮷B"
        )
        // With maxUnits = 6, not enough room for 1-char label + ": " + 4-unit value -> emits value alone.
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXComboBox",
                title: "Tag",
                description: nil,
                rawValue: .string("A𠮷B"),
                valueDescription: nil,
                maxUnits: 6
            ),
            "A𠮷B"
        )
        // With maxUnits = 2, slicing "A𠮷B" must stop before the surrogate pair -> "A".
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXComboBox",
                title: nil,
                description: nil,
                rawValue: .string("A𠮷B"),
                valueDescription: nil,
                maxUnits: 2
            ),
            "A"
        )
        let labelClamped = SafeAXControlValue.formatReadout(
            role: "AXComboBox",
            title: "A𠮷B",
            description: nil,
            rawValue: .string("1"),
            valueDescription: nil,
            maxUnits: 5
        )
        XCTAssertEqual(labelClamped, "A: 1")

        // Non-whitelisted roles always return nil.
        XCTAssertNil(SafeAXControlValue.formatReadout(role: "AXButton", title: "Save", description: nil, rawValue: .number(1), valueDescription: nil, maxUnits: 128))
        XCTAssertNil(SafeAXControlValue.formatReadout(role: "AXSecureTextField", title: "Password", description: nil, rawValue: .string("secret"), valueDescription: nil, maxUnits: 128))

        // Strict fieldSecurity blocks free-text AXComboBox value read while allowing fixed controls;
        // invalid fieldSecurity fails closed for all 7 control roles.
        let strictPolicy = CapturePolicy(allowedApplicationIds: ["org.test"], fieldSecurity: "strict")
        let denylistPolicy = CapturePolicy(allowedApplicationIds: ["org.test"], fieldSecurity: "denylist")
        let invalidPolicy = CapturePolicy(allowedApplicationIds: ["org.test"], fieldSecurity: "invalid-mode")
        XCTAssertFalse(SafeAXControlValue.allowsValueRead(role: "AXComboBox", policy: strictPolicy))
        XCTAssertTrue(SafeAXControlValue.allowsValueRead(role: "AXComboBox", policy: denylistPolicy))
        for role in SafeAXControlValue.allowedRoles {
            XCTAssertFalse(SafeAXControlValue.allowsValueRead(role: role, policy: invalidPolicy), "\(role) must fail closed on invalid fieldSecurity")
        }
        for role in ["AXSlider", "AXValueIndicator", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXIncrementor"] {
            XCTAssertTrue(SafeAXControlValue.allowsValueRead(role: role, policy: strictPolicy), "\(role) allowed under strict")
            XCTAssertTrue(SafeAXControlValue.allowsValueRead(role: role, policy: denylistPolicy), "\(role) allowed under denylist")
        }
    }

    // MARK: - 2. SurfaceBounds geometry intersection helpers

    func testSurfaceBoundsIntersectionAndZeroAreaSemantics() {
        let viewport = SurfaceBounds(x: 0, y: 40, width: 260, height: 860)
        // Strictly inside.
        XCTAssertTrue(SurfaceBounds(x: 10, y: 100, width: 200, height: 24).intersects(viewport))
        // Partially overlapping top edge.
        XCTAssertTrue(SurfaceBounds(x: 10, y: 30, width: 200, height: 24).intersects(viewport))
        // Touching edge only (zero overlap area) -> disjoint.
        XCTAssertFalse(SurfaceBounds(x: 10, y: 16, width: 200, height: 24).intersects(viewport))
        XCTAssertFalse(SurfaceBounds(x: 10, y: 900, width: 200, height: 24).intersects(viewport))
        // Zero-height / zero-width virtualized row -> never intersects.
        XCTAssertFalse(SurfaceBounds(x: 10, y: 100, width: 200, height: 0).intersects(viewport))
        XCTAssertFalse(SurfaceBounds(x: 10, y: 100, width: 0, height: 24).intersects(viewport))
        // Unclipped AppKit table document bounds intersected with scroll viewport preserves viewport clip.
        let unclippedTable = SurfaceBounds(x: 0, y: -2400, width: 260, height: 12_000)
        XCTAssertEqual(viewport.intersection(unclippedTable), viewport)
    }

    // MARK: - 3. Role policies, outputRank prioritization, and viewport clipping in WeightedSurfaceTraversal

    func testValueControlRolesHaveControlPolicyAndOutrankToolbarButtonsUnderOutputCap() {
        for role in SafeAXControlValue.allowedRoles {
            let policy = WeightedSurfaceTraversal.rolePolicy(for: role)
            XCTAssertEqual(policy, .control, "\(role) should map to .control")
            XCTAssertEqual(policy?.readsText, false)
            XCTAssertEqual(policy?.readsControlValue, true)
            XCTAssertEqual(policy?.inspectionCost(childCount: 0), 2)
        }

        // Crowded window: 20 titled AXButton toolbar items inspected BEFORE 10 parameter controls + 5 text labels.
        // Under maxOutputNodes = 18, all 10 parameter controls + 5 text labels must survive ahead of toolbar buttons.
        var graph: [Int: (role: String, children: [Int], displayText: String?, controlText: String?, text: String?)] = [
            0: ("AXWindow", [1, 2], nil, nil, nil),
            1: ("AXToolbar", Array(10..<30), nil, nil, nil),
            2: ("AXGroup", Array(40..<55), nil, nil, nil),
        ]
        for id in 10..<30 {
            graph[id] = ("AXButton", [], "Tool \(id)", nil, nil)
        }
        for id in 40..<50 {
            graph[id] = ("AXSlider", [], nil, "Param \(id): \(id).5", nil)
        }
        for id in 50..<55 {
            graph[id] = ("AXStaticText", [], nil, nil, "Readout \(id)")
        }

        var textCalls: [Int] = []
        var controlCalls: [Int] = []
        let result = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 18, maxWork: 384, maxProbes: 384, pageSize: 32),
            inspect: { id in
                guard let n = graph[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, observedAtMs: Int64(id), displayText: n.displayText))
            },
            children: { id, offset, limit in
                guard let n = graph[id] else { return .unavailable(.providerRefused) }
                return .values(Array(n.children.dropFirst(offset).prefix(limit)))
            },
            text: { id in
                textCalls.append(id)
                guard let t = graph[id]?.text else { return nil }
                return SurfaceNodeRead(id: "t-\(id)", role: "text", text: t, observedAtMs: Int64(id))
            },
            controlValue: { id in
                controlCalls.append(id)
                guard let c = graph[id]?.controlText else { return .unavailable }
                return .value(SurfaceNodeRead(id: "c-\(id)", role: "other", text: c, observedAtMs: Int64(id)))
            }
        )

        XCTAssertEqual(Set(controlCalls), Set(40..<50), "All 10 sliders must invoke controlValue callback")
        XCTAssertEqual(Set(textCalls), Set(50..<55), "Only text roles must invoke text callback")
        XCTAssertEqual(result.counters.controlValueReads, 10)
        let retainedHandles = Set(result.nodes.map(\.handle))
        for paramId in 40..<55 {
            XCTAssertTrue(retainedHandles.contains(paramId), "Visible parameter/text node \(paramId) must outrank toolbar buttons")
        }
    }

    func testScrollableContainerViewportClippingPrunesOffscreenAndZeroSizeRowsAndFailsOpenWhenBoundsMissing() {
        // AXWindow (0,0,1000,700) -> AXScrollArea (0,40,300,400) -> AXTable (unclipped 0,-2000,300,8000):
        // - Row 10: above viewport (y = -400, h = 24) with child text 100 -> clipped before children/text!
        // - Row 11: below viewport (y = 600, h = 24) with child slider 110 -> clipped before children/controlValue!
        // - Row 12: zero-size virtual row (y = 100, w = 0, h = 0) with child text 120 -> clipped!
        // - Row 13: visible row (y = 120, h = 24) with child text 130 -> KEPT!
        // - Row 14: partially visible top edge (y = 30, h = 24) with child text 140 -> KEPT!
        // - Row 15: bounds == nil (missing geometry) with child text 150 -> FAIL-OPEN KEPT!
        // - Row 16: offscreen (y = 900, h = 24) BUT isFocused == true -> NEVER CLIPPED!
        struct Node {
            var role: String
            var children: [Int] = []
            var bounds: SurfaceBounds? = nil
            var focused = false
            var text: String? = nil
        }
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1], bounds: SurfaceBounds(x: 0, y: 0, width: 1000, height: 700)),
            1: Node(role: "AXScrollArea", children: [2], bounds: SurfaceBounds(x: 0, y: 40, width: 300, height: 400)),
            2: Node(role: "AXTable", children: [10, 11, 12, 13, 14, 15, 16], bounds: SurfaceBounds(x: 0, y: -2000, width: 300, height: 8000)),
            10: Node(role: "AXRow", children: [100], bounds: SurfaceBounds(x: 0, y: -400, width: 300, height: 24)),
            100: Node(role: "AXStaticText", bounds: SurfaceBounds(x: 8, y: -400, width: 200, height: 20), text: "Offscreen above"),
            11: Node(role: "AXRow", children: [110], bounds: SurfaceBounds(x: 0, y: 600, width: 300, height: 24)),
            110: Node(role: "AXSlider", bounds: SurfaceBounds(x: 8, y: 600, width: 200, height: 20), text: "Offscreen slider"),
            12: Node(role: "AXRow", children: [120], bounds: SurfaceBounds(x: 0, y: 100, width: 0, height: 0)),
            120: Node(role: "AXStaticText", bounds: SurfaceBounds(x: 8, y: 100, width: 0, height: 0), text: "Zero-size virtual"),
            13: Node(role: "AXRow", children: [130], bounds: SurfaceBounds(x: 0, y: 120, width: 300, height: 24)),
            130: Node(role: "AXStaticText", bounds: SurfaceBounds(x: 8, y: 120, width: 200, height: 20), text: "Visible row"),
            14: Node(role: "AXRow", children: [140], bounds: SurfaceBounds(x: 0, y: 30, width: 300, height: 24)),
            140: Node(role: "AXStaticText", bounds: SurfaceBounds(x: 8, y: 30, width: 200, height: 20), text: "Partial edge row"),
            15: Node(role: "AXRow", children: [150], bounds: nil),
            150: Node(role: "AXStaticText", bounds: nil, text: "Missing bounds fail-open"),
            16: Node(role: "AXRow", children: [160], bounds: SurfaceBounds(x: 0, y: 900, width: 300, height: 24), focused: true),
            // Child of focused offscreen AXRow is NOT itself focused (single-focus Wire v1 invariant)
            // yet must survive because focused non-scrollable containers clear outer scroll clipping.
            160: Node(role: "AXStaticText", bounds: SurfaceBounds(x: 8, y: 900, width: 200, height: 20), focused: false, text: "Focused offscreen"),
        ]

        var inspected: [Int] = []
        var textReads: [Int] = []
        var controlReads: [Int] = []
        let result = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 48, maxWork: 384, maxProbes: 384, pageSize: 16),
            inspect: { id in
                inspected.append(id)
                guard let n = graph[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, isFocused: n.focused, observedAtMs: Int64(id), bounds: n.bounds))
            },
            children: { id, offset, limit in
                guard let n = graph[id] else { return .unavailable(.providerRefused) }
                return .values(Array(n.children.dropFirst(offset).prefix(limit)))
            },
            text: { id in
                textReads.append(id)
                guard let t = graph[id]?.text else { return nil }
                return SurfaceNodeRead(id: "t-\(id)", role: "text", text: t, observedAtMs: Int64(id))
            },
            controlValue: { id in
                controlReads.append(id)
                guard let t = graph[id]?.text else { return .unavailable }
                return .value(SurfaceNodeRead(id: "c-\(id)", role: "other", text: t, observedAtMs: Int64(id)))
            }
        )

        XCTAssertEqual(result.counters.viewportClipped, 3, "Rows 10, 11, 12 must be clipped")
        XCTAssertTrue(result.reasons.contains(.viewportClipped))
        XCTAssertFalse(result.complete, "Viewport-clipped traversal must report partial coverage")

        // Descendants of clipped rows must never be inspected or read.
        XCTAssertFalse(inspected.contains(100))
        XCTAssertFalse(inspected.contains(110))
        XCTAssertFalse(inspected.contains(120))
        XCTAssertTrue(controlReads.isEmpty)

        // Visible, partially visible, missing-bounds fail-open, and focused rows must all survive.
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertEqual(texts, ["Visible row", "Partial edge row", "Missing bounds fail-open", "Focused offscreen"])
    }

    func testZeroAreaScrollAreaWithNoWindowViewportFailsOpenCompletely() {
        // Buggy provider reports (0,0,0,0) on AXScrollArea and no window viewport -> must fail-open and keep children.
        let result = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 16, maxWork: 64, maxProbes: 64),
            inspect: { id in
                switch id {
                case 0: return .allowed(.init(role: "AXScrollArea", childCount: 1, observedAtMs: 1, bounds: SurfaceBounds(x: 0, y: 0, width: 0, height: 0)))
                case 1: return .allowed(.init(role: "AXStaticText", childCount: 0, observedAtMs: 2, bounds: SurfaceBounds(x: 10, y: 10, width: 100, height: 20)))
                default: return .pruned(.providerRefused)
                }
            },
            children: { id, _, _ in id == 0 ? .values([1]) : .values([]) },
            text: { id in id == 1 ? SurfaceNodeRead(id: "t-1", role: "text", text: "Kept fail-open", observedAtMs: 2) : nil }
        )
        XCTAssertEqual(result.counters.viewportClipped, 0)
        XCTAssertTrue(result.complete)
        XCTAssertTrue(result.nodes.contains { $0.textRead?.text == "Kept fail-open" })
    }

    // MARK: - 4. End-to-end SurfaceCaptureRunner + SafeAXContext integration & privacy red lines

    func testEndToEndIndustrialPanelEnrichesVisibleControlsSkipsOffscreenAndRespectsPrivacyGates() {
        let clock = FixedClock()
        let winRect = SurfaceAbsoluteRect(x: 100, y: 200, width: 1000, height: 700)!
        let graph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1], title: "Camera Rig Inspector", bounds: winRect),
            1: MockNode(
                role: "AXScrollArea",
                children: [2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
                parent: 0,
                bounds: SurfaceAbsoluteRect(x: 100, y: 240, width: 400, height: 500)
            ),
            // Visible value-bearing controls (all 7 roles).
            2: MockNode(role: "AXSlider", parent: 1, isFocused: true, title: "Exposure", bounds: SurfaceAbsoluteRect(x: 120, y: 260, width: 200, height: 20), controlRawValue: .number(72.5)),
            3: MockNode(role: "AXValueIndicator", parent: 1, title: "Temperature", bounds: SurfaceAbsoluteRect(x: 120, y: 290, width: 200, height: 20), controlRawValue: .number(5600), controlValueDescription: "5600 K"),
            4: MockNode(role: "AXPopUpButton", parent: 1, title: "Rec.709", description: "Color Space", bounds: SurfaceAbsoluteRect(x: 120, y: 320, width: 200, height: 24), controlRawValue: .string("Rec.709")),
            5: MockNode(role: "AXComboBox", parent: 1, title: "Preset", bounds: SurfaceAbsoluteRect(x: 120, y: 350, width: 200, height: 24), controlRawValue: .string("Studio-A")),
            6: MockNode(role: "AXCheckBox", parent: 1, title: "Auto ISO", bounds: SurfaceAbsoluteRect(x: 120, y: 380, width: 160, height: 20), controlRawValue: .number(1)),
            7: MockNode(role: "AXRadioButton", parent: 1, title: "RAW", bounds: SurfaceAbsoluteRect(x: 120, y: 410, width: 120, height: 20), controlRawValue: .bool(true)),
            8: MockNode(role: "AXIncrementor", parent: 1, title: "Frame Step", bounds: SurfaceAbsoluteRect(x: 120, y: 440, width: 120, height: 20), controlRawValue: .number(24)),
            // Offscreen slider below scroll area viewport -> MUST NOT invoke readBackendControlValue!
            9: MockNode(role: "AXSlider", parent: 1, title: "Hidden Gain", bounds: SurfaceAbsoluteRect(x: 120, y: 1200, width: 200, height: 20), controlRawValue: .number(99)),
            // Sensitive control (protectedContent = true) -> MUST NEVER invoke readBackendControlValue!
            10: MockNode(role: "AXComboBox", protectedContent: .value(true), parent: 1, title: "API Key", bounds: SurfaceAbsoluteRect(x: 120, y: 470, width: 200, height: 24), controlRawValue: .string("SECRET-TOKEN")),
            // Sensitive subrole control -> MUST NEVER invoke readBackendControlValue!
            11: MockNode(role: "AXSlider", subrole: .value("AXSecureSlider"), parent: 1, title: "PIN", bounds: SurfaceAbsoluteRect(x: 120, y: 500, width: 200, height: 20), controlRawValue: .number(1234)),
        ]

        let app = ApplicationIdentity(applicationId: "org.example.camera", processId: 500, processStartTime: "boot")
        let denylistPolicy = CapturePolicy(allowedApplicationIds: ["org.example.camera"], captureScope: "window", fieldSecurity: "denylist")
        let backend = MockBackend(graph, windowRect: winRect)

        let outcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: denylistPolicy,
            scope: "window",
            maxOutputNodes: 48,
            focus: AXNodeHandle(index: 2),
            budget: ReadBudget(deadlineMs: 5_000),
            clock: clock,
            backend: backend
        )
        guard case .success(let tree) = outcome else {
            return XCTFail("Expected capture success, got \(outcome)")
        }

        let textByAxRole = Dictionary(grouping: tree.nodes, by: { $0.axRole ?? "" })
        XCTAssertEqual(textByAxRole["AXSlider"]?.compactMap(\.text), ["Exposure: 72.5"])
        XCTAssertEqual(textByAxRole["AXValueIndicator"]?.compactMap(\.text), ["Temperature: 5600 K"])
        XCTAssertEqual(textByAxRole["AXPopUpButton"]?.compactMap(\.text), ["Color Space: Rec.709"])
        XCTAssertEqual(textByAxRole["AXComboBox"]?.compactMap(\.text), ["Preset: Studio-A"])
        XCTAssertEqual(textByAxRole["AXCheckBox"]?.compactMap(\.text), ["Auto ISO: on"])
        XCTAssertEqual(textByAxRole["AXRadioButton"]?.compactMap(\.text), ["RAW: on"])
        XCTAssertEqual(textByAxRole["AXIncrementor"]?.compactMap(\.text), ["Frame Step: 24"])

        // Wire v1 role mapping: AXComboBox -> editable, other controls -> other.
        XCTAssertEqual(textByAxRole["AXComboBox"]?.first?.role, "editable")
        XCTAssertEqual(textByAxRole["AXSlider"]?.first?.role, "other")
        XCTAssertEqual(textByAxRole["AXCheckBox"]?.first?.role, "other")

        // Zero control-value IPCs on offscreen (9), protected (10), or sensitive subrole (11).
        XCTAssertFalse(backend.controlValueReads.contains(9), "Offscreen slider must be viewport-clipped before value read")
        XCTAssertFalse(backend.controlValueReads.contains(10), "Protected control must never call readBackendControlValue")
        XCTAssertFalse(backend.controlValueReads.contains(11), "Sensitive subrole control must never call readBackendControlValue")
        XCTAssertFalse(tree.nodes.contains { ($0.text ?? "").contains("SECRET-TOKEN") })
        XCTAssertTrue(tree.reasons.contains("tree-viewport-clipped"))

        // Validate the materialized surface snapshot end-to-end against Wire v1 HistoryContract.
        let wireEnvelope: JSONValue = .object([
            "protocolVersion": .number(1),
            "type": .string("observation"),
            "eventId": .string("inst-1:1"),
            "instanceId": .string("inst-1"),
            "seq": .number(1),
            "eventTimeMs": .number(1_700_000_000_000),
            "monotonicMs": .number(100),
            "target": .object([
                "kind": .string("resolved"),
                "identity": .object([
                    "deviceId": .string("dev-1"),
                    "osSessionId": .string("sess-1"),
                    "desktopId": .string("desk-1"),
                    "processId": .number(500),
                    "processStartTime": .string("boot"),
                    "applicationId": .string("org.example.camera"),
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
                "snapshotId": .string("snap-1"),
                "surfaceId": .string("surf-1"),
                "revision": .number(1),
                "source": .string("ax.tree"),
                "scope": .string("window"),
                "mode": .string("full"),
                "nodes": .array(tree.nodes.map(\.json)),
                "geometry": tree.geometry!.json,
                "captureStartMs": .number(1_000),
                "captureEndMs": .number(1_700_000_000_000),
                "coverage": .object([
                    "status": .string(tree.complete ? "complete" : "partial"),
                    "truncated": .bool(tree.truncated),
                    "missingReasons": .array(tree.reasons.map(JSONValue.string)),
                ]),
                "gate": .object([
                    "secure": .string("not-declared-sensitive"),
                    "privateState": .string("normal"),
                    "policyRevision": .number(1),
                ]),
                "consistency": .string("non-atomic"),
            ]),
        ])
        XCTAssertNoThrow(try ContractValidator().validateMessage(wireEnvelope), "Enriched 7-control snapshot must satisfy Wire v1 schema")

        // Strict fieldSecurity blocks AXComboBox AXValue read while preserving non-free-text controls and combo label.
        let strictPolicy = CapturePolicy(allowedApplicationIds: ["org.example.camera"], captureScope: "window", fieldSecurity: "strict")
        let strictBackend = MockBackend(graph, windowRect: winRect)
        let strictOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: strictPolicy,
            scope: "window",
            maxOutputNodes: 48,
            focus: AXNodeHandle(index: 2),
            budget: ReadBudget(deadlineMs: 5_000),
            clock: clock,
            backend: strictBackend
        )
        guard case .success(let strictTree) = strictOutcome else {
            return XCTFail("Expected strict capture success, got \(strictOutcome)")
        }
        XCTAssertFalse(strictBackend.controlValueReads.contains(5), "Strict mode must not call readBackendControlValue on AXComboBox")
        XCTAssertTrue(strictTree.nodes.contains { $0.axRole == "AXComboBox" && $0.text == "Preset" })
        XCTAssertTrue(strictTree.nodes.contains { $0.axRole == "AXSlider" && $0.text == "Exposure: 72.5" })
    }

    func testControlValueTOCTOUSecurityFlipPurgesRadioDisplayTextAndBlocksValueReadWithExactBudget() {
        let clock = FixedClock()
        let winRect = SurfaceAbsoluteRect(x: 0, y: 0, width: 800, height: 600)!
        let graph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1, 2, 3], bounds: winRect),
            // Node 1: AXRadioButton gets displayText="Design" (6 units), then controlValue enriches to "Design: on" (10 units -> +4 delta).
            1: MockNode(role: "AXRadioButton", parent: 0, title: "Design", bounds: SurfaceAbsoluteRect(x: 10, y: 10, width: 100, height: 24), controlRawValue: .bool(true)),
            // Node 2: AXRadioButton gets displayText="Secret Option" initially, then flips protectedContent=true on pre-read security re-check!
            // Its prior displayText, axRole, and bounds must be completely purged from tree.nodes!
            2: MockNode(role: "AXRadioButton", parent: 0, title: "Secret Option", bounds: SurfaceAbsoluteRect(x: 10, y: 40, width: 120, height: 24), controlRawValue: .bool(true)),
            // Node 3: AXSlider passes pre-read gate, then fails post-read security verification (.pruned(.securityPruned))!
            3: MockNode(role: "AXSlider", parent: 0, title: "PostFlip Knob", bounds: SurfaceAbsoluteRect(x: 10, y: 70, width: 120, height: 24), controlValuePruned: .securityPruned),
        ]
        let backend = MockBackend(graph, windowRect: winRect)
        backend.onSecurityReverify = { index in
            if index == 2 {
                return .allowed(role: "AXRadioButton", subrole: .noValue, protectedContent: .value(true), isFocused: false)
            }
            return nil
        }

        let app = ApplicationIdentity(applicationId: "org.example.budget", processId: 501, processStartTime: "boot")
        let policy = CapturePolicy(allowedApplicationIds: ["org.example.budget"], captureScope: "window", fieldSecurity: "denylist")
        // Give ample text budget so Node 3 reaches readBackendControlValue and exercises post-read .pruned(.securityPruned).
        let outcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 16,
            focus: nil,
            budget: ReadBudget(deadlineMs: 5_000, maxTextUnits: 64),
            clock: clock,
            backend: backend
        )
        guard case .success(let tree) = outcome else {
            return XCTFail("Expected capture success with pruned TOCTOU nodes, got \(outcome)")
        }
        XCTAssertTrue(tree.nodes.contains { $0.axRole == "AXRadioButton" && $0.text == "Design: on" })
        // Pre-read TOCTOU flipped AXRadioButton must be completely removed (no leaked displayText, no bounds).
        XCTAssertFalse(backend.controlValueReads.contains(2), "Pre-read TOCTOU flip must block readBackendControlValue")
        XCTAssertFalse(tree.nodes.contains { ($0.text ?? "").contains("Secret Option") }, "Purged radio displayText must never leak")
        XCTAssertFalse(tree.nodes.contains { $0.bounds == SurfaceBounds(x: 10, y: 40, width: 120, height: 24) })
        // Post-read TOCTOU flipped AXSlider must also be completely removed.
        XCTAssertTrue(backend.controlValueReads.contains(3))
        XCTAssertFalse(tree.nodes.contains { ($0.text ?? "").contains("PostFlip") })
        XCTAssertFalse(tree.nodes.contains { $0.bounds == SurfaceBounds(x: 10, y: 70, width: 120, height: 24) })
        // Tree must report partial coverage with security pruning reasons (never falsely complete).
        XCTAssertFalse(tree.complete)
        XCTAssertTrue(tree.reasons.contains("tree-security-pruned"))
        XCTAssertTrue(tree.reasons.contains("node-security-excluded"))

        // Exact incremental budget test: maxTextUnits = 10 fits "Design" (6) + ": on" delta (4) = 10 without double-charging (6 + 10 = 16).
        let exactGraph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1], bounds: winRect),
            1: MockNode(role: "AXRadioButton", parent: 0, title: "Design", bounds: SurfaceAbsoluteRect(x: 10, y: 10, width: 100, height: 24), controlRawValue: .bool(true)),
        ]
        let exactBackend = MockBackend(exactGraph, windowRect: winRect)
        let exactOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 8,
            focus: nil,
            budget: ReadBudget(deadlineMs: 5_000, maxTextUnits: 10),
            clock: clock,
            backend: exactBackend
        )
        guard case .success(let exactTree) = exactOutcome else {
            return XCTFail("Expected exact 10-unit incremental budget capture to succeed, got \(exactOutcome)")
        }
        XCTAssertTrue(exactTree.nodes.contains { $0.axRole == "AXRadioButton" && $0.text == "Design: on" })

        // Post-read fatal security exclusion must abort the whole capture.
        let fatalGraph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1], bounds: winRect),
            1: MockNode(role: "AXSlider", parent: 0, isFocused: true, title: "Gain", bounds: SurfaceAbsoluteRect(x: 10, y: 10, width: 100, height: 24), controlValueFatal: .securityExcluded),
        ]
        let fatalBackend = MockBackend(fatalGraph, windowRect: winRect)
        let fatalOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 8,
            focus: AXNodeHandle(index: 1),
            budget: ReadBudget(deadlineMs: 5_000),
            clock: clock,
            backend: fatalBackend
        )
        XCTAssertEqual(fatalOutcome, .failure(.securityExcluded))

        // Zero remaining text budget on an already-charged AXRadioButton must preserve its existing label without wasting a value IPC.
        let tightGraph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1], bounds: winRect),
            1: MockNode(role: "AXRadioButton", parent: 0, title: "on", description: "Power", bounds: SurfaceAbsoluteRect(x: 10, y: 10, width: 80, height: 24), controlRawValue: .bool(true)),
        ]
        let tightBackend = MockBackend(tightGraph, windowRect: winRect)
        let tightOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 8,
            focus: nil,
            budget: ReadBudget(deadlineMs: 5_000, maxTextUnits: 2),
            clock: clock,
            backend: tightBackend
        )
        guard case .success(let tightTree) = tightOutcome else {
            return XCTFail("Expected tight-budget radio preservation, got \(tightOutcome)")
        }
        XCTAssertTrue(tightBackend.controlValueReads.isEmpty, "Zero remaining text budget must not waste a value IPC")
        XCTAssertTrue(tightTree.nodes.contains { $0.axRole == "AXRadioButton" && $0.text == "on" }, "Existing label must not be corrupted into a truncated prefix")
    }

    func testFocusedScrollableContainerStillClipsOffscreenChildrenAndHeaderBandDoesNotDoubleCountRadioHit() {
        // 1. Focused AXTable (scrollable container) must STILL clip its own offscreen rows.
        let tableResult = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 16, maxWork: 64, maxProbes: 64),
            inspect: { id in
                switch id {
                case 0: return .allowed(.init(role: "AXTable", childCount: 2, isFocused: true, observedAtMs: 1, bounds: SurfaceBounds(x: 0, y: 0, width: 300, height: 200)))
                case 1: return .allowed(.init(role: "AXRow", childCount: 0, observedAtMs: 2, displayText: "Visible", bounds: SurfaceBounds(x: 0, y: 20, width: 300, height: 20)))
                case 2: return .allowed(.init(role: "AXRow", childCount: 0, observedAtMs: 3, displayText: "Offscreen", bounds: SurfaceBounds(x: 0, y: 500, width: 300, height: 20)))
                default: return .pruned(.providerRefused)
                }
            },
            children: { id, _, _ in id == 0 ? .values([1, 2]) : .values([]) },
            text: { _ in nil }
        )
        XCTAssertEqual(tableResult.counters.viewportClipped, 1)
        XCTAssertTrue(tableResult.nodes.contains { $0.handle == 1 })
        XCTAssertFalse(tableResult.nodes.contains { $0.handle == 2 })

        // 2. AXRadioButton with displayText + controlValue inside a headerBand (maxTextHits = 2)
        // must only count 1 header text hit so the subsequent AXStaticText chat title stays prioritized.
        let headerNodes: [Int: (role: String, parent: Int?, children: [Int], bounds: SurfaceBounds, displayText: String?, text: String?, control: String?, focused: Bool)] = [
            0: ("AXWindow", nil, [1], SurfaceBounds(x: 0, y: 0, width: 800, height: 600), nil, nil, nil, false),
            1: ("AXGroup", 0, [2, 3], SurfaceBounds(x: 0, y: 0, width: 800, height: 600), nil, nil, nil, false),
            2: ("AXGroup", 1, [4, 5], SurfaceBounds(x: 0, y: 0, width: 800, height: 50), nil, nil, nil, false),
            3: ("AXTextArea", 1, [], SurfaceBounds(x: 0, y: 60, width: 800, height: 540), nil, "Draft", nil, true),
            4: ("AXRadioButton", 2, [], SurfaceBounds(x: 10, y: 10, width: 80, height: 24), "Tab", nil, "Tab: on", false),
            5: ("AXStaticText", 2, [], SurfaceBounds(x: 100, y: 10, width: 200, height: 24), nil, "Chat Title", nil, false),
        ]
        let prep = SurfaceFocusAnchors.collect(
            root: 0,
            focus: 3,
            inspect: { id in
                guard let n = headerNodes[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, isFocused: n.focused, observedAtMs: Int64(id), displayText: n.displayText, bounds: n.bounds))
            },
            parent: { headerNodes[$0]?.parent }
        )
        let headerResult = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 4, maxWork: 128, maxProbes: 128),
            paneHeaderBand: PaneHeaderBandPolicy(minContentHeight: 120, minHeaderHeight: 24, maxHeaderHeight: 120, topTolerance: 4, bottomTolerance: 4, maxRelativeDepth: 4, maxProbes: 12, maxTextHits: 2),
            preparationWork: prep.work,
            preparationProbes: prep.probes,
            focusAnchors: prep.plan,
            inspect: { id in
                guard let n = headerNodes[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, isFocused: n.focused, observedAtMs: Int64(id), displayText: n.displayText, bounds: n.bounds))
            },
            children: { id, offset, limit in
                guard let n = headerNodes[id] else { return .unavailable(.providerRefused) }
                return .values(Array(n.children.dropFirst(offset).prefix(limit)))
            },
            text: { id in
                guard let t = headerNodes[id]?.text else { return nil }
                return SurfaceNodeRead(id: "t-\(id)", role: "text", text: t, observedAtMs: Int64(id))
            },
            controlValue: { id in
                guard let c = headerNodes[id]?.control else { return .unavailable }
                return .value(SurfaceNodeRead(id: "c-\(id)", role: "other", text: c, observedAtMs: Int64(id)))
            }
        )
        let retainedTexts = Set(headerResult.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(retainedTexts.contains("Tab: on"))
        XCTAssertTrue(retainedTexts.contains("Chat Title"), "Radio button must not double-count headerBand textHits and crowd out Chat Title")
    }

    func testSecurityPrunedControlSkipsQueuedChildrenAndPurgesAlreadySampledDescendants() {
        // Case A: controlValue runs before queued children -> stepChildren must skip without calling children callback.
        var childrenCallsA: [Int] = []
        let resultA = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 16, maxWork: 128, maxProbes: 64),
            inspect: { id in
                switch id {
                case 0: return .allowed(.init(role: "AXWindow", childCount: 1, observedAtMs: 1, bounds: SurfaceBounds(x: 0, y: 0, width: 800, height: 600)))
                case 1: return .allowed(.init(role: "AXComboBox", childCount: 1, observedAtMs: 2, bounds: SurfaceBounds(x: 10, y: 10, width: 200, height: 24)))
                case 2: return .allowed(.init(role: "AXTextField", childCount: 0, observedAtMs: 3, bounds: SurfaceBounds(x: 10, y: 10, width: 180, height: 24)))
                default: return .pruned(.providerRefused)
                }
            },
            children: { id, _, _ in
                childrenCallsA.append(id)
                switch id {
                case 0: return .values([1])
                case 1: return .values([2])
                default: return .values([])
                }
            },
            text: { id in id == 2 ? SurfaceNodeRead(id: "t-2", role: "editable", text: "SECRET-COMBO-CHILD", observedAtMs: 3) : nil },
            controlValue: { id in id == 1 ? .pruned(.securityPruned) : .unavailable }
        )
        XCTAssertFalse(childrenCallsA.contains(1), "Queued .children on security-pruned control must never run")
        XCTAssertFalse(resultA.nodes.contains { $0.handle == 1 || $0.handle == 2 })
        XCTAssertTrue(resultA.reasons.contains(.securityPruned))
        XCTAssertFalse(resultA.complete)

        // Case B: descendant is ALREADY sampled (and its text already read) BEFORE parent control
        // returns .securityPruned — e.g. focus is on the inner AXTextField of an AXComboBox so
        // SurfaceFocusAnchors seeds both and runs .text(2) at priority 13_000 before .controlValue(1) at 11_800.
        // Both the security-pruned control AND its already-sampled descendant must be purged with zero outputBudget false positive.
        let comboNodes: [Int: (role: String, parent: Int?, children: [Int], bounds: SurfaceBounds, focused: Bool)] = [
            0: ("AXWindow", nil, [1], SurfaceBounds(x: 0, y: 0, width: 800, height: 600), false),
            1: ("AXComboBox", 0, [2], SurfaceBounds(x: 10, y: 10, width: 200, height: 24), false),
            2: ("AXTextField", 1, [], SurfaceBounds(x: 10, y: 10, width: 180, height: 24), true),
        ]
        let comboPrep = SurfaceFocusAnchors.collect(
            root: 0,
            focus: 2,
            inspect: { id in
                guard let n = comboNodes[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, isFocused: n.focused, observedAtMs: Int64(id), bounds: n.bounds))
            },
            parent: { comboNodes[$0]?.parent }
        )
        var eventsB: [String] = []
        let resultB = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 16, maxWork: 128, maxProbes: 64),
            preparationWork: comboPrep.work,
            preparationProbes: comboPrep.probes,
            focusAnchors: comboPrep.plan,
            inspect: { id in
                guard let n = comboNodes[id] else { return .pruned(.providerRefused) }
                return .allowed(.init(role: n.role, childCount: n.children.count, isFocused: n.focused, observedAtMs: Int64(id), bounds: n.bounds))
            },
            children: { id, _, _ in .values(comboNodes[id]?.children ?? []) },
            text: { id in
                eventsB.append("text:\(id)")
                return id == 2 ? SurfaceNodeRead(id: "t-2", role: "editable", text: "SECRET-COMBO-CHILD", observedAtMs: 3) : nil
            },
            controlValue: { id in
                eventsB.append("control:\(id)")
                return id == 1 ? .pruned(.securityPruned) : .unavailable
            }
        )
        XCTAssertEqual(eventsB, ["text:2", "control:1"], "Child text must have been sampled before parent control security prune")
        XCTAssertFalse(resultB.nodes.contains { $0.handle == 1 || $0.handle == 2 }, "Both security-pruned control and its descendants must be excluded")
        XCTAssertFalse(resultB.reasons.contains(.outputBudget), "Purged subtree must not trigger false outputBudget")
        XCTAssertTrue(resultB.reasons.contains(.securityPruned))
        XCTAssertFalse(resultB.complete)

        // Case C: End-to-end SurfaceCaptureRunner.run when pre-read security re-verify flips protectedContent = true
        // AND clock crosses explorationDeadlineMs into the final-validation reserve window [4_850, 5_000).
        // Even though acceptsCompletedWork() returns false and final validation succeeds (< 5_000), explicit
        // security evidence must win over timeBudget and purge the AXRadioButton + its prior displayText from output.
        let winRect = SurfaceAbsoluteRect(x: 0, y: 0, width: 800, height: 600)!
        let radioGraph: [Int: MockNode] = [
            0: MockNode(role: "AXWindow", children: [1], bounds: winRect),
            1: MockNode(role: "AXRadioButton", parent: 0, title: "Secret Radio", bounds: SurfaceAbsoluteRect(x: 10, y: 10, width: 120, height: 24), controlRawValue: .bool(true)),
        ]
        let app = ApplicationIdentity(applicationId: "org.example.radio", processId: 600, processStartTime: "boot")
        let policy = CapturePolicy(allowedApplicationIds: ["org.example.radio"], captureScope: "window", fieldSecurity: "denylist")

        let reserveClock = FixedClock()
        let reserveBackend = MockBackend(radioGraph, windowRect: winRect)
        reserveBackend.onSecurityReverify = { idx in
            guard idx == 1 else { return nil }
            reserveClock.monotonicMs = 4_900 // inside reserve window [4_850, 5_000)
            return .allowed(role: "AXRadioButton", subrole: .noValue, protectedContent: .value(true), isFocused: false)
        }
        let reserveOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 8,
            focus: nil,
            budget: ReadBudget(deadlineMs: 5_000, finalValidationReserveMs: 150),
            clock: reserveClock,
            backend: reserveBackend
        )
        guard case .success(let reserveTree) = reserveOutcome else {
            return XCTFail("Expected reserve-window capture to finish with pruned radio excluded, got \(reserveOutcome)")
        }
        XCTAssertTrue(reserveBackend.controlValueReads.isEmpty)
        XCTAssertFalse(reserveTree.nodes.contains { $0.axRole == "AXRadioButton" || ($0.text ?? "").contains("Secret Radio") },
                       "Security-pruned AXRadioButton must be excluded even when exploration deadline is crossed in the reserve window")
        XCTAssertTrue(reserveTree.reasons.contains("tree-security-pruned"))
        XCTAssertTrue(reserveTree.reasons.contains("tree-time-budget"))
        XCTAssertFalse(reserveTree.complete)

        // Case D: Backend directly returns .pruned(.securityPruned) from inspectBackendNodeSecurity (e.g. PID/boundary
        // mismatch) right as explorationDeadlineMs is crossed -> fetchAndGateNodeSecurity must preserve .securityPruned
        // and purge prior AXRadioButton displayText & bounds instead of downgrading to .timeBudget.
        let directPruneClock = FixedClock()
        let directPruneBackend = MockBackend(radioGraph, windowRect: winRect)
        directPruneBackend.onSecurityReverify = { idx in
            guard idx == 1 else { return nil }
            directPruneClock.monotonicMs = 4_900 // inside reserve window [4_850, 5_000)
            return .pruned(.securityPruned)
        }
        let directPruneOutcome = SurfaceCaptureRunner.run(
            adapter: DeclarativeAdapter.generic,
            application: app,
            policy: policy,
            scope: "window",
            maxOutputNodes: 8,
            focus: nil,
            budget: ReadBudget(deadlineMs: 5_000, finalValidationReserveMs: 150),
            clock: directPruneClock,
            backend: directPruneBackend
        )
        guard case .success(let directPruneTree) = directPruneOutcome else {
            return XCTFail("Expected direct backend securityPruned capture to succeed with radio excluded, got \(directPruneOutcome)")
        }
        XCTAssertTrue(directPruneBackend.controlValueReads.isEmpty)
        XCTAssertFalse(directPruneTree.nodes.contains { $0.axRole == "AXRadioButton" || ($0.text ?? "").contains("Secret Radio") })
        XCTAssertTrue(directPruneTree.reasons.contains("tree-security-pruned"))
        XCTAssertFalse(directPruneTree.complete)
    }

    func testZeroAreaNonEmptyWrapperInsideScrollAreaPreservesPositionedChildrenAndFormatEdgeCases() {
        // Zero-area AXGroup (e.g. CSS height: 0 React portal / positioning anchor in Electron/Web)
        // with childCount > 0 must NOT be viewport-clipped, while its offscreen children and zero-area
        // virtualized AXRow siblings ARE still clipped.
        let result = WeightedSurfaceTraversal.run(
            root: 0,
            limits: .init(maxOutputNodes: 16, maxWork: 128, maxProbes: 64),
            inspect: { id in
                switch id {
                case 0: return .allowed(.init(role: "AXWindow", childCount: 1, observedAtMs: 1, bounds: SurfaceBounds(x: 0, y: 0, width: 800, height: 600)))
                case 1: return .allowed(.init(role: "AXScrollArea", childCount: 2, observedAtMs: 2, bounds: SurfaceBounds(x: 0, y: 0, width: 800, height: 400)))
                case 2: return .allowed(.init(role: "AXGroup", childCount: 2, observedAtMs: 3, bounds: SurfaceBounds(x: 0, y: 0, width: 0, height: 0)))
                case 3: return .allowed(.init(role: "AXStaticText", childCount: 0, observedAtMs: 4, bounds: SurfaceBounds(x: 20, y: 40, width: 200, height: 24)))
                case 4: return .allowed(.init(role: "AXStaticText", childCount: 0, observedAtMs: 5, bounds: SurfaceBounds(x: 20, y: 900, width: 200, height: 24)))
                case 5: return .allowed(.init(role: "AXRow", childCount: 1, observedAtMs: 6, bounds: SurfaceBounds(x: 0, y: 0, width: 0, height: 0)))
                default: return .pruned(.providerRefused)
                }
            },
            children: { id, _, _ in
                switch id {
                case 0: return .values([1])
                case 1: return .values([2, 5])
                case 2: return .values([3, 4])
                default: return .values([])
                }
            },
            text: { id in
                switch id {
                case 3: return SurfaceNodeRead(id: "t-3", role: "text", text: "Portal Visible", observedAtMs: 4)
                case 4: return SurfaceNodeRead(id: "t-4", role: "text", text: "Portal Offscreen", observedAtMs: 5)
                default: return nil
                }
            }
        )
        XCTAssertTrue(result.nodes.contains { $0.textRead?.text == "Portal Visible" })
        XCTAssertFalse(result.nodes.contains { $0.textRead?.text == "Portal Offscreen" })
        XCTAssertFalse(result.nodes.contains { $0.handle == 5 }, "Zero-area non-wrapper AXRow must still be viewport-clipped")
        XCTAssertEqual(result.counters.viewportClipped, 2)

        // Formatting edge cases: string "-1" mixed state + trailing whitespace trim on truncated label.
        XCTAssertEqual(
            SafeAXControlValue.formatValue(role: "AXCheckBox", rawValue: .string("-1"), valueDescription: nil),
            "mixed"
        )
        // "Exposure Gain" + ": +1.5 EV" = 22 units; maxUnits = 18 -> label budget = 18 - 7 - 2 = 9 -> "Exposure " -> trimmed to "Exposure: +1.5 EV".
        XCTAssertEqual(
            SafeAXControlValue.formatReadout(
                role: "AXSlider",
                title: "Exposure Gain",
                description: nil,
                rawValue: .number(1.5),
                valueDescription: "+1.5 EV",
                maxUnits: 18
            ),
            "Exposure: +1.5 EV"
        )
    }
}
