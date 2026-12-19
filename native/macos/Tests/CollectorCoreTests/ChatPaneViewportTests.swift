import XCTest
@testable import CollectorCore

final class ChatPaneViewportTests: XCTestCase {
    private struct Node {
        var role: String = "AXGroup"
        var children: [Int] = []
        var parent: Int? = nil
        var isFocused: Bool = false
        var displayText: String? = nil
        var text: String? = nil
        var bounds: SurfaceBounds? = nil
        var denied: WeightedSurfaceTraversalReason? = nil
    }

    private final class Harness {
        var nodes: [Int: Node]
        var inspected: [Int] = []
        var childPages: [Int] = []
        var textReads: [Int] = []

        init(_ nodes: [Int: Node]) {
            self.nodes = nodes
        }

        func makeAnchors(root: Int = 0, focus: Int) -> SurfaceFocusAnchorPlan<Int> {
            let prep = SurfaceFocusAnchors.collect(
                root: root,
                focus: focus,
                inspect: { id in
                    guard let n = self.nodes[id] else { return .pruned(.providerRefused) }
                    if let denied = n.denied { return .pruned(denied) }
                    return .allowed(WeightedSurfaceMetadata(
                        role: n.role,
                        childCount: n.children.count,
                        isFocused: n.isFocused,
                        observedAtMs: Int64(100 + id),
                        displayText: n.displayText,
                        bounds: n.bounds
                    ))
                },
                parent: { self.nodes[$0]?.parent }
            )
            return prep.plan!
        }

        func run(
            limits: WeightedSurfaceTraversalLimits = WeightedSurfaceTraversalLimits(maxOutputNodes: 48, pageSize: 16),
            chatPaneViewport: ChatPaneViewportPolicy? = .multiColumnChat,
            windowViewport: SurfaceBounds? = SurfaceBounds(x: 0, y: 0, width: 970, height: 784),
            focusAnchors: SurfaceFocusAnchorPlan<Int>? = nil,
            controlValue: ((Int) -> WeightedSurfaceControlRead)? = nil
        ) -> WeightedSurfaceTraversalResult<Int> {
            WeightedSurfaceTraversal.run(
                root: 0,
                limits: limits,
                chatPaneViewport: chatPaneViewport,
                windowViewport: windowViewport,
                preparationWork: focusAnchors?.work ?? 0,
                preparationProbes: focusAnchors?.probes ?? 0,
                focusAnchors: focusAnchors,
                inspect: { id in
                    self.inspected.append(id)
                    guard let node = self.nodes[id] else { return .pruned(.providerRefused) }
                    if let denied = node.denied { return .pruned(denied) }
                    return .allowed(WeightedSurfaceMetadata(
                        role: node.role,
                        childCount: node.children.count,
                        isFocused: node.isFocused,
                        observedAtMs: Int64(100 + id),
                        displayText: node.displayText,
                        bounds: node.bounds
                    ))
                },
                children: { id, offset, limit in
                    self.childPages.append(id)
                    guard let node = self.nodes[id] else { return .unavailable(.providerRefused) }
                    return .values(Array(node.children.dropFirst(offset).prefix(limit)))
                },
                text: { id in
                    self.textReads.append(id)
                    guard let text = self.nodes[id]?.text else { return nil }
                    return SurfaceNodeRead(id: "node-\(id)", role: "text", text: text, observedAtMs: Int64(500 + id))
                },
                controlValue: controlValue
            )
        }
    }

    private func assertValidForest(
        _ result: WeightedSurfaceTraversalResult<Int>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let handles = Set(result.nodes.map(\.handle))
        XCTAssertEqual(handles.count, result.nodes.count, file: file, line: line)
        let parents = Dictionary(uniqueKeysWithValues: result.nodes.compactMap { node in
            node.parent.map { (node.handle, $0) }
        })
        for node in result.nodes {
            var seen: Set<Int> = [node.handle]
            var current = node.parent
            while let parent = current {
                XCTAssertTrue(handles.contains(parent), "Missing retained parent \(parent) for \(node.handle)", file: file, line: line)
                guard seen.insert(parent).inserted else {
                    XCTFail("Output parent cycle", file: file, line: line)
                    break
                }
                current = parents[parent]
            }
        }
    }

    /// Builds a realistic 970x784 macOS QQ NT 106-member group chat AX tree matching observed coordinates.
    private func makeQQGroupGraph(focusedNode: Int) -> [Int: Node] {
        var nodes: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1], displayText: "QQ", bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            1: Node(role: "AXWebArea", children: [2, 3, 4, 5], parent: 0, bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            // Top profile chrome (y < 36)
            2: Node(role: "AXGroup", children: [20, 21], parent: 1, bounds: SurfaceBounds(x: 68, y: 0, width: 120, height: 40)),
            20: Node(role: "AXButton", parent: 2, displayText: "SelfAvatar", bounds: SurfaceBounds(x: 68, y: 8, width: 24, height: 24)),
            21: Node(role: "AXStaticText", parent: 2, text: "SelfNickname", bounds: SurfaceBounds(x: 98, y: 12, width: 84, height: 16)),
            // Far-left nav rail (x: 4..56, h: 612)
            3: Node(role: "AXGroup", children: [30, 31, 32, 33], parent: 1, bounds: SurfaceBounds(x: 4, y: 48, width: 52, height: 612)),
            30: Node(role: "AXButton", parent: 3, displayText: "Space", bounds: SurfaceBounds(x: 12, y: 128, width: 36, height: 36)),
            31: Node(role: "AXButton", parent: 3, displayText: "Messages", bounds: SurfaceBounds(x: 12, y: 180, width: 36, height: 36)),
            32: Node(role: "AXButton", parent: 3, displayText: "Mail", bounds: SurfaceBounds(x: 8, y: 664, width: 44, height: 34)),
            33: Node(role: "AXButton", parent: 3, displayText: "More", bounds: SurfaceBounds(x: 13, y: 738, width: 34, height: 34)),
            // Left conversation list (x: 56..278, h: 744)
            4: Node(role: "AXGroup", children: [40, 41], parent: 1, bounds: SurfaceBounds(x: 56, y: 40, width: 222, height: 744)),
            40: Node(role: "AXStaticText", parent: 4, text: "SidebarSessionA", bounds: SurfaceBounds(x: 70, y: 96, width: 180, height: 18)),
            41: Node(role: "AXStaticText", parent: 4, text: "SidebarSessionB", bounds: SurfaceBounds(x: 70, y: 152, width: 180, height: 18)),
            // Center + right split (x: 278..970)
            5: Node(role: "AXGroup", children: [6, 7, 8, 9, 10], parent: 1, bounds: SurfaceBounds(x: 278, y: 40, width: 692, height: 744)),
            // Chat header spanning across right sidebar
            6: Node(role: "AXGroup", children: [60, 61], parent: 5, bounds: SurfaceBounds(x: 278, y: 40, width: 688, height: 52)),
            60: Node(role: "AXStaticText", parent: 6, text: "GroupTitle", bounds: SurfaceBounds(x: 296, y: 58, width: 112, height: 19)),
            61: Node(role: "AXStaticText", parent: 6, text: "(106)", bounds: SurfaceBounds(x: 413, y: 58, width: 40, height: 19)),
            // Center chat message list + collapsed virtual stubs (h=1 at y=92 and h=0 at y=780)
            7: Node(role: "AXGroup", children: [70, 71, 72, 73, 74, 75], parent: 5, bounds: SurfaceBounds(x: 278, y: 92, width: 508, height: 531)),
            70: Node(role: "AXGroup", children: [700], parent: 7, bounds: SurfaceBounds(x: 338, y: 92, width: 359, height: 1)),
            700: Node(role: "AXStaticText", parent: 70, text: "TopVirtualStub1", bounds: SurfaceBounds(x: 402, y: 92, width: 255, height: 1)),
            71: Node(role: "AXGroup", children: [710], parent: 7, bounds: SurfaceBounds(x: 338, y: 92, width: 359, height: 2)),
            710: Node(role: "AXStaticText", parent: 71, text: "TopVirtualStub2", bounds: SurfaceBounds(x: 402, y: 92, width: 255, height: 2)),
            72: Node(role: "AXStaticText", parent: 7, text: "ChatMessage1", bounds: SurfaceBounds(x: 348, y: 180, width: 200, height: 18)),
            73: Node(role: "AXStaticText", parent: 7, text: "ChatMessage2", bounds: SurfaceBounds(x: 348, y: 320, width: 200, height: 18)),
            74: Node(role: "AXStaticText", parent: 7, text: "ChatMessage3", bounds: SurfaceBounds(x: 348, y: 520, width: 200, height: 18)),
            75: Node(role: "AXGroup", children: [750], parent: 7, bounds: SurfaceBounds(x: 788, y: 780, width: 176, height: 0)),
            750: Node(role: "AXStaticText", parent: 75, text: "BottomClippedStub", bounds: SurfaceBounds(x: 826, y: 780, width: 48, height: 0)),
            // Composer AXTextArea (x: 278, w: 508 -> locks [280, 784])
            8: Node(role: "AXTextArea", parent: 5, text: "Hello group", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            // Right "Group Notice" box (x: 786, h: 180 < 0.45*784) with a nil-bounds child to test Stage 3 descendant pruning
            9: Node(role: "AXButton", children: [90, 91], parent: 5, displayText: "GroupNotice", bounds: SurfaceBounds(x: 786, y: 92, width: 180, height: 180)),
            90: Node(role: "AXStaticText", parent: 9, text: "NoticeText", bounds: SurfaceBounds(x: 794, y: 112, width: 150, height: 16)),
            91: Node(role: "AXStaticText", parent: 9, text: "NoticeNilBoundsChild", bounds: nil),
            // Right 106-member list container at DOM tail (x: 786, w: 184, h: 490 >= 0.45*784)
            10: Node(role: "AXGroup", children: Array(1000..<1106), parent: 5, bounds: SurfaceBounds(x: 786, y: 290, width: 184, height: 490)),
        ]
        for i in 0..<106 {
            let memberId = 1000 + i
            nodes[memberId] = Node(
                role: "AXStaticText",
                parent: 10,
                text: "Member-\(i)",
                bounds: SurfaceBounds(x: 788, y: Double(300 + (i % 14) * 32), width: 176, height: 32)
            )
        }
        nodes[focusedNode]?.isFocused = true
        return nodes
    }

    func testQQGroupChatPrunesSidebarsAndStubsAcrossAllFocusTargets() {
        for focusedNode in [8, 1, 30, 1005] {
            let harness = Harness(makeQQGroupGraph(focusedNode: focusedNode))
            let anchors = harness.makeAnchors(focus: focusedNode)
            let result = harness.run(focusAnchors: anchors)

            let texts = Set(result.nodes.compactMap { $0.textRead?.text ?? $0.metadata.displayText })
            XCTAssertTrue(texts.contains("SelfNickname"), "Top chrome nickname must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("SelfAvatar"), "Top chrome avatar must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("GroupTitle"), "Chat header title must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("(106)"), "Chat header count must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("ChatMessage1"), "Center message 1 must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("ChatMessage2"), "Center message 2 must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("ChatMessage3"), "Center message 3 must survive (focus=\(focusedNode))")
            XCTAssertTrue(texts.contains("Hello group"), "Composer text must survive (focus=\(focusedNode))")

            XCTAssertFalse(texts.contains("SidebarSessionA"), "Left session list must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("TopVirtualStub1"), "1pt top virtual stub must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("TopVirtualStub2"), "2pt top virtual stub must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("BottomClippedStub"), "0pt bottom clipped stub must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("GroupNotice"), "Right notice panel must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("NoticeText"), "Right notice text must be pruned (focus=\(focusedNode))")
            XCTAssertFalse(texts.contains("NoticeNilBoundsChild"), "Nil-bounds descendant of pruned notice must not resurrect it (focus=\(focusedNode))")
            XCTAssertFalse(harness.childPages.contains(4), "Left session list must never expand children (focus=\(focusedNode))")
            XCTAssertTrue(result.reasons.contains(.viewportClipped))
            XCTAssertGreaterThan(result.counters.viewportClipped, 0)

            if focusedNode == 1005 {
                // Focused member + seeded member container survive, while unfocused member siblings drop in Stage 3.
                XCTAssertTrue(texts.contains("Member-5"), "Focused right-sidebar member must remain protected")
                XCTAssertFalse(texts.contains(where: { $0.hasPrefix("Member-") && $0 != "Member-5" }),
                               "Unfocused right-sidebar member siblings must be pruned post-lock in Stage 3")
                XCTAssertFalse(texts.contains("Space"), "Unfocused nav rail must be pruned (focus=\(focusedNode))")
            } else {
                XCTAssertFalse(texts.contains(where: { $0.hasPrefix("Member-") }), "106 right-sidebar members must be pruned (focus=\(focusedNode))")
                XCTAssertFalse(harness.childPages.contains(10), "Member list container must never expand children (focus=\(focusedNode))")
                if focusedNode == 30 {
                    // Focused nav button + seeded nav rail survive; non-focused sibling nav buttons drop post-lock.
                    XCTAssertTrue(texts.contains("Space"), "Focused nav rail item must remain protected")
                    XCTAssertFalse(texts.contains("Messages"), "Unfocused left-rail sibling must drop post-lock")
                    XCTAssertFalse(texts.contains("Mail"), "Unfocused left-rail sibling must drop post-lock")
                    XCTAssertFalse(texts.contains("More"), "Unfocused left-rail sibling must drop post-lock")
                } else {
                    XCTAssertFalse(texts.contains("Space"), "Unfocused nav rail must be pruned (focus=\(focusedNode))")
                }
            }

            assertValidForest(result)
        }
    }

    func testQQOneOnOneDMRetainsRightAlignedShortSelfBubble() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            1: Node(role: "AXWebArea", children: [2, 3, 4], parent: 0, bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            // Left conversation list
            2: Node(role: "AXGroup", children: [20], parent: 1, bounds: SurfaceBounds(x: 56, y: 40, width: 222, height: 744)),
            20: Node(role: "AXStaticText", parent: 2, text: "OtherDM", bounds: SurfaceBounds(x: 70, y: 90, width: 160, height: 18)),
            // Wide DM message pane (x: 278..970) with a 1-char right-aligned self bubble at x=874
            3: Node(role: "AXGroup", children: [30, 31], parent: 1, bounds: SurfaceBounds(x: 278, y: 92, width: 692, height: 531)),
            30: Node(role: "AXStaticText", parent: 3, text: "PeerMessage", bounds: SurfaceBounds(x: 348, y: 420, width: 120, height: 18)),
            31: Node(role: "AXStaticText", parent: 3, text: "OK", bounds: SurfaceBounds(x: 874, y: 500, width: 36, height: 38)),
            // Wide DM composer (w=692 -> locks [280, 968])
            4: Node(role: "AXTextArea", parent: 1, isFocused: true, text: "", bounds: SurfaceBounds(x: 278, y: 623, width: 692, height: 157)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: harness.makeAnchors(focus: 4))
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(texts.contains("PeerMessage"))
        XCTAssertTrue(texts.contains("OK"), "Right-aligned short self bubble in 1-on-1 DM must survive")
        XCTAssertFalse(texts.contains("OtherDM"), "Left conversation list must still be pruned")
        assertValidForest(result)
    }

    func testModalWithoutBottomComposerDoesNotPruneCenterContent() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1], bounds: SurfaceBounds(x: 0, y: 0, width: 600, height: 500)),
            1: Node(role: "AXGroup", children: [2, 3, 4], parent: 0, bounds: SurfaceBounds(x: 0, y: 0, width: 600, height: 500)),
            // Upper-half AXTextArea must NOT lock a chat column (y=80 < 500*0.50)
            2: Node(role: "AXTextArea", parent: 1, text: "ProfileBio", bounds: SurfaceBounds(x: 120, y: 80, width: 360, height: 90)),
            3: Node(role: "AXStaticText", parent: 1, text: "ModalLeftLabel", bounds: SurfaceBounds(x: 30, y: 200, width: 80, height: 20)),
            4: Node(role: "AXStaticText", parent: 1, text: "ModalRightButton", bounds: SurfaceBounds(x: 490, y: 200, width: 80, height: 20)),
        ]
        let harness = Harness(graph)
        let result = harness.run(windowViewport: SurfaceBounds(x: 0, y: 0, width: 600, height: 500))
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(texts.contains("ProfileBio"))
        XCTAssertTrue(texts.contains("ModalLeftLabel"))
        XCTAssertTrue(texts.contains("ModalRightButton"))
        XCTAssertEqual(result.counters.viewportClipped, 0)
        XCTAssertTrue(result.complete)
        assertValidForest(result)
    }

    func testSecurityPrunedSidebarNodeRecordsSecurityPrunedNotViewportClipped() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1, 2, 3], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            1: Node(role: "AXTextArea", parent: 0, isFocused: true, text: "Draft", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            // Protected field positioned inside the right sidebar (x=790 >= 784)
            2: Node(role: "AXSecureTextField", parent: 0, bounds: SurfaceBounds(x: 790, y: 300, width: 150, height: 24), denied: .securityPruned),
            3: Node(role: "AXStaticText", parent: 0, text: "CenterLine", bounds: SurfaceBounds(x: 348, y: 300, width: 120, height: 18)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: harness.makeAnchors(focus: 1))
        XCTAssertTrue(result.reasons.contains(.securityPruned), "Security gate must run before chat-pane viewport pruning")
        XCTAssertFalse(result.reasons.contains(.viewportClipped), "Security-pruned sidebar node must not be masked as viewportClipped")
        XCTAssertEqual(result.counters.viewportClipped, 0)
        XCTAssertTrue(result.nodes.contains { $0.textRead?.text == "CenterLine" })
        assertValidForest(result)
    }

    func testZeroWidthContainersFailOpenWhileClippedRowsAndZeroAreaLeavesPrune() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1, 2, 3, 4, 5], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            1: Node(role: "AXTextArea", parent: 0, isFocused: true, text: "Composer", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            // 0x0 CSS wrapper owning a valid chat message -> must fail open and expand children
            2: Node(role: "AXGroup", children: [20], parent: 0, bounds: SurfaceBounds(x: 0, y: 0, width: 0, height: 0)),
            20: Node(role: "AXStaticText", parent: 2, text: "InsideZeroWrapper", bounds: SurfaceBounds(x: 348, y: 240, width: 150, height: 18)),
            // 0x0 semantic AXList owning a valid chat message -> must fail open and expand children
            3: Node(role: "AXList", children: [30], parent: 0, bounds: SurfaceBounds(x: 0, y: 100, width: 0, height: 0)),
            30: Node(role: "AXStaticText", parent: 3, text: "InsideZeroSemanticList", bounds: SurfaceBounds(x: 348, y: 280, width: 150, height: 18)),
            // Positive-width, zero-height bottom-clipped row -> MUST be pruned
            4: Node(role: "AXGroup", children: [40], parent: 0, bounds: SurfaceBounds(x: 338, y: 780, width: 176, height: 0)),
            40: Node(role: "AXStaticText", parent: 4, text: "ClippedRowChild", bounds: SurfaceBounds(x: 348, y: 780, width: 80, height: 0)),
            // 0x0 leaf AXStaticText -> MUST be pruned
            5: Node(role: "AXStaticText", parent: 0, text: "ZeroAreaLeaf", bounds: SurfaceBounds(x: 348, y: 300, width: 0, height: 0)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: harness.makeAnchors(focus: 1))
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(texts.contains("InsideZeroWrapper"))
        XCTAssertTrue(texts.contains("InsideZeroSemanticList"))
        XCTAssertFalse(texts.contains("ClippedRowChild"))
        XCTAssertFalse(texts.contains("ZeroAreaLeaf"))
        XCTAssertFalse(harness.childPages.contains(4), "Positive-width zero-height clipped row must not expand children")
        XCTAssertEqual(result.counters.viewportClipped, 2)
        assertValidForest(result)
    }

    func testChatPaneViewportPolicySanitizesNonFiniteAndOutOfRangeValues() {
        let nonFinite = ChatPaneViewportPolicy(
            topChromeBandHeight: .nan,
            leftSidebarMaxRightRatio: .infinity,
            rightSidebarMinLeftRatio: -.infinity,
            rightSidebarMaxWidthRatio: .nan,
            auxiliaryColumnMinHeightRatio: .nan,
            composerMinWidthRatio: .infinity,
            composerMinTopRatio: -.infinity,
            columnBoundaryInset: .nan,
            minSubstantiveHeight: .infinity
        )
        XCTAssertEqual(nonFinite, .multiColumnChat)

        let clamped = ChatPaneViewportPolicy(
            topChromeBandHeight: 999,
            leftSidebarMaxRightRatio: 2.5,
            rightSidebarMinLeftRatio: -0.5,
            rightSidebarMaxWidthRatio: 1.5,
            auxiliaryColumnMinHeightRatio: -1.0,
            composerMinWidthRatio: 3.0,
            composerMinTopRatio: -2.0,
            columnBoundaryInset: -10,
            minSubstantiveHeight: 200
        )
        XCTAssertEqual(clamped.topChromeBandHeight, 240)
        XCTAssertEqual(clamped.leftSidebarMaxRightRatio, 1)
        XCTAssertEqual(clamped.rightSidebarMinLeftRatio, 0)
        XCTAssertEqual(clamped.rightSidebarMaxWidthRatio, 1)
        XCTAssertEqual(clamped.auxiliaryColumnMinHeightRatio, 0)
        XCTAssertEqual(clamped.composerMinWidthRatio, 1)
        XCTAssertEqual(clamped.composerMinTopRatio, 0)
        XCTAssertEqual(clamped.columnBoundaryInset, 0)
        XCTAssertEqual(clamped.minSubstantiveHeight, 64)
    }

    func testScrolledAboveWindowSidebarItemsDoNotBypassTopChromeExemption() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1, 2, 3, 4, 5], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            1: Node(role: "AXTextArea", parent: 0, isFocused: true, text: "Draft", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            // Valid top chrome intersecting [0, 36)
            2: Node(role: "AXStaticText", parent: 0, text: "TopProfile", bounds: SurfaceBounds(x: 98, y: 12, width: 84, height: 16)),
            // Scrolled-above-window left & right sidebar items (y + h <= 0) must NOT match top chrome
            3: Node(role: "AXStaticText", parent: 0, text: "ScrolledLeftSession", bounds: SurfaceBounds(x: 70, y: -64, width: 180, height: 48)),
            4: Node(role: "AXStaticText", parent: 0, text: "ScrolledRightMember", bounds: SurfaceBounds(x: 788, y: -40, width: 176, height: 32)),
            5: Node(role: "AXStaticText", parent: 0, text: "CenterChatLine", bounds: SurfaceBounds(x: 348, y: 240, width: 160, height: 18)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: harness.makeAnchors(focus: 1))
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(texts.contains("TopProfile"))
        XCTAssertTrue(texts.contains("CenterChatLine"))
        XCTAssertFalse(texts.contains("ScrolledLeftSession"), "Scrolled-above-window left item must not bypass top chrome")
        XCTAssertFalse(texts.contains("ScrolledRightMember"), "Scrolled-above-window right item must not bypass top chrome")
        XCTAssertEqual(result.counters.viewportClipped, 2)
        assertValidForest(result)

        // Setting topChromeBandHeight == 0 disables top-chrome exemption completely.
        let disabledChrome = ChatPaneViewportPolicy(topChromeBandHeight: 0)
        let disabledHarness = Harness(graph)
        let disabledResult = disabledHarness.run(
            chatPaneViewport: disabledChrome,
            focusAnchors: disabledHarness.makeAnchors(focus: 1)
        )
        let disabledTexts = Set(disabledResult.nodes.compactMap { $0.textRead?.text })
        XCTAssertFalse(disabledTexts.contains("TopProfile"), "topChromeBandHeight == 0 must disable top-chrome exemption")
        XCTAssertFalse(disabledTexts.contains("ScrolledLeftSession"))
        XCTAssertFalse(disabledTexts.contains("ScrolledRightMember"))
        XCTAssertTrue(disabledTexts.contains("CenterChatLine"))
        assertValidForest(disabledResult)
    }

    func testPartiallyOffscreenAndThinShimTextAreasCannotHijackLockedColumn() {
        let graph: [Int: Node] = [
            // Put HiddenDrawer (2) at the tail of children so tail-first contentFirst traversal
            // inspects it BEFORE RealComposer (3) while lockedChatColumn is still nil.
            0: Node(role: "AXWindow", children: [1, 3, 4, 5, 2], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            // Focused 1pt-tall full-width accessibility shim must NOT lock [2, 968]
            1: Node(role: "AXTextArea", parent: 0, isFocused: true, text: "", bounds: SurfaceBounds(x: 0, y: 780, width: 970, height: 1)),
            // Offscreen drawer AXTextArea overlapping only 8pt of window must NOT lock [-498, 6]
            2: Node(role: "AXTextArea", parent: 0, text: "HiddenDrawer", bounds: SurfaceBounds(x: -500, y: 623, width: 508, height: 157)),
            // Real center composer locks [280, 784]
            3: Node(role: "AXTextArea", parent: 0, text: "RealComposer", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            4: Node(role: "AXStaticText", parent: 0, text: "CenterChatBody", bounds: SurfaceBounds(x: 348, y: 300, width: 160, height: 18)),
            5: Node(role: "AXButton", parent: 0, displayText: "RightNotice", bounds: SurfaceBounds(x: 786, y: 92, width: 180, height: 180)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: harness.makeAnchors(focus: 1))
        XCTAssertLessThan(
            harness.inspected.firstIndex(of: 2) ?? .max,
            harness.inspected.firstIndex(of: 3) ?? -1,
            "Offscreen AXTextArea must be inspected before RealComposer to prove non-hijacking"
        )
        let texts = Set(result.nodes.compactMap { $0.textRead?.text ?? $0.metadata.displayText })
        XCTAssertTrue(texts.contains("RealComposer"))
        XCTAssertTrue(texts.contains("CenterChatBody"), "Center chat must survive when offscreen/1pt AXTextAreas appear earlier")
        XCTAssertFalse(texts.contains("HiddenDrawer"), "Offscreen drawer AXTextArea must be pruned in Stage 3 after RealComposer locks")
        XCTAssertFalse(texts.contains("RightNotice"), "Real composer must lock column and prune right sidebar")
        assertValidForest(result)
    }

    func testStage3DynamicFocusWithoutAnchorsPreservesAncestorsAndPrunesSiblings() {
        // Test both focused leaf with text AND focused empty container without text, with focusAnchors == nil.
        for focusedHasText in [true, false] {
            let graph: [Int: Node] = [
                0: Node(role: "AXWindow", children: [1, 2, 3], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
                // Pre-lock right panel (h=180 < 0.45*784) visited BEFORE composer; focusAnchors is nil!
                1: Node(role: "AXGroup", children: [10, 11], parent: 0, bounds: SurfaceBounds(x: 786, y: 92, width: 180, height: 180)),
                10: Node(
                    role: focusedHasText ? "AXStaticText" : "AXGroup",
                    parent: 1,
                    isFocused: true,
                    text: focusedHasText ? "DynamicFocusedSidebarLeaf" : nil,
                    bounds: SurfaceBounds(x: 794, y: 120, width: 150, height: 20)
                ),
                11: Node(role: "AXStaticText", parent: 1, text: "UnfocusedSidebarSibling", bounds: SurfaceBounds(x: 794, y: 150, width: 150, height: 20)),
                2: Node(role: "AXStaticText", parent: 0, text: "CenterChat", bounds: SurfaceBounds(x: 348, y: 300, width: 150, height: 18)),
                3: Node(role: "AXTextArea", parent: 0, text: "Composer", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
            ]
            let harness = Harness(graph)
            let result = harness.run(focusAnchors: nil)
            let handles = Set(result.nodes.map(\.handle))
            XCTAssertTrue(handles.contains(10), "Dynamically focused sidebar node must survive (hasText=\(focusedHasText))")
            XCTAssertTrue(handles.contains(1), "Ancestor of dynamically focused sidebar node must survive (hasText=\(focusedHasText))")
            XCTAssertFalse(handles.contains(11), "Unfocused sidebar sibling must be pruned in Stage 3 (hasText=\(focusedHasText))")
            XCTAssertTrue(handles.contains(2))
            XCTAssertFalse(result.reasons.contains(.outputBudget), "Must not trigger spurious outputBudget (hasText=\(focusedHasText))")
            assertValidForest(result)
        }
    }

    func testStage3SecurityPrunedControlInSidebarIsNotCountedAsViewportClipped() {
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1, 2, 3], bounds: SurfaceBounds(x: 0, y: 0, width: 970, height: 784)),
            // Pre-lock sidebar control (h=24 < 0.45*784) enters observations, then controlValue prunes it via securityPruned.
            1: Node(role: "AXCheckBox", parent: 0, bounds: SurfaceBounds(x: 800, y: 120, width: 140, height: 24)),
            2: Node(role: "AXStaticText", parent: 0, text: "CenterMessage", bounds: SurfaceBounds(x: 348, y: 300, width: 150, height: 18)),
            3: Node(role: "AXTextArea", parent: 0, text: "Composer", bounds: SurfaceBounds(x: 278, y: 623, width: 508, height: 157)),
        ]
        let harness = Harness(graph)
        let result = harness.run(focusAnchors: nil) { id in
            id == 1 ? .pruned(.securityPruned) : .unavailable
        }
        XCTAssertTrue(result.reasons.contains(.securityPruned))
        XCTAssertFalse(result.reasons.contains(.viewportClipped), "Stage 3 must not count security-pruned sidebar node as viewportClipped")
        XCTAssertEqual(result.counters.viewportClipped, 0)
        XCTAssertFalse(result.nodes.contains { $0.handle == 1 })
        XCTAssertTrue(result.nodes.contains { $0.textRead?.text == "CenterMessage" })
        assertValidForest(result)
    }

    func testNonZeroWindowOriginAndNarrow760pxWindowStage3LeftSidebarRecovery() {
        // Window at non-zero origin (120, 80), narrow 760x600 where left sidebar (w=250 -> 32.9% > 31%)
        // passes pre-lock heuristic, then composer (w=326 -> 42.9% >= 35%) locks and Stage 3 prunes left sidebar.
        let ox = 120.0
        let oy = 80.0
        let graph: [Int: Node] = [
            0: Node(role: "AXWindow", children: [1, 2, 3, 4, 5], bounds: SurfaceBounds(x: ox, y: oy, width: 760, height: 600)),
            1: Node(role: "AXStaticText", parent: 0, text: "TopProfile", bounds: SurfaceBounds(x: ox + 68, y: oy + 10, width: 80, height: 16)),
            2: Node(role: "AXGroup", children: [20], parent: 0, bounds: SurfaceBounds(x: ox, y: oy + 40, width: 250, height: 560)),
            20: Node(role: "AXStaticText", parent: 2, text: "NarrowWindowLeftSession", bounds: SurfaceBounds(x: ox + 20, y: oy + 100, width: 180, height: 18)),
            3: Node(role: "AXStaticText", parent: 0, text: "NarrowWindowCenterChat", bounds: SurfaceBounds(x: ox + 280, y: oy + 200, width: 200, height: 18)),
            4: Node(role: "AXTextArea", parent: 0, text: "NarrowComposer", bounds: SurfaceBounds(x: ox + 250, y: oy + 450, width: 326, height: 140)),
            5: Node(role: "AXGroup", children: [50], parent: 0, bounds: SurfaceBounds(x: ox + 576, y: oy + 92, width: 184, height: 500)),
            50: Node(role: "AXStaticText", parent: 5, text: "NarrowWindowRightMember", bounds: SurfaceBounds(x: ox + 580, y: oy + 120, width: 170, height: 24)),
        ]
        let harness = Harness(graph)
        // Pass windowViewport: nil so depth-0 AXWindow populates non-zero windowViewport (120, 80, 760, 600).
        let result = harness.run(windowViewport: nil, focusAnchors: nil)
        let texts = Set(result.nodes.compactMap { $0.textRead?.text })
        XCTAssertTrue(texts.contains("TopProfile"), "Non-zero window origin top chrome must survive")
        XCTAssertTrue(texts.contains("NarrowWindowCenterChat"))
        XCTAssertTrue(texts.contains("NarrowComposer"))
        XCTAssertFalse(texts.contains("NarrowWindowLeftSession"), "Narrow window left sidebar must be pruned in Stage 3 after composer lock")
        XCTAssertFalse(texts.contains("NarrowWindowRightMember"), "Narrow window right sidebar must be pruned")
        XCTAssertTrue(result.reasons.contains(.viewportClipped))
        assertValidForest(result)
    }
}
