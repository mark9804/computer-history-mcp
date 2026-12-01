import XCTest
import Foundation
import ApplicationServices
@testable import CollectorCore
@testable import CollectorRuntime

final class AXSurfaceCaptureTests: XCTestCase {
    private let genericId = DeclarativeAdapter.generic.spec.id
    private let vscodeId = DeclarativeAdapter.vscodeFamily.spec.id

    private func capture(_ adapterId: String, child: Int = 2, text: String = "synthetic") -> AXSurfaceCaptureValue<Int> {
        .init(
            nodes: [
                .init(id: "root", role: "container", observedAtMs: 1),
                .init(id: "leaf", parentId: "root", role: "text", text: text, observedAtMs: 1),
            ],
            truncated: false,
            reasons: [],
            complete: true,
            geometry: nil,
            adapterId: adapterId,
            references: [("root", 1), ("leaf", child)]
        )
    }

    func testAdapterBoundaryResetsOnlySurfaceMapAndPinsFocusedIdentityNode() throws {
        var next = 0
        var map = AXSurfaceNodeMap<Int>(equal: ==, makeID: { next += 1; return "id-\(next)" })
        let focus = try XCTUnwrap(map.identifier(for: 7))
        let initial = capture(genericId)
        XCTAssertTrue(map.prepareCommit(adapterId: genericId, selecting: initial.selectedHandles, pin: (7, focus)))
        let before = try XCTUnwrap(initial.materializeNodes(nodeID: { map.identifier(for: $0) }))
        XCTAssertEqual(before[1].parentId, before[0].id)

        let changed = capture(vscodeId)
        XCTAssertTrue(map.prepareCommit(adapterId: vscodeId, selecting: changed.selectedHandles, pin: (7, focus)))
        let after = try XCTUnwrap(changed.materializeNodes(nodeID: { map.identifier(for: $0) }))
        XCTAssertNotEqual(after[0].id, before[0].id)
        XCTAssertEqual(map.identifier(for: 7), focus)
        XCTAssertEqual(after[1].parentId, after[0].id)
        XCTAssertFalse(map.prepareCommit(adapterId: vscodeId, selecting: changed.selectedHandles, pin: (7, focus)))
        XCTAssertEqual(map.adapterId, vscodeId)
    }

    func testFailedPreparedCandidateDoesNotAdvanceMapAdapterOrSuccessfulBaseline() throws {
        var next = 0
        var live = AXSurfaceNodeMap<Int>(equal: ==, makeID: { next += 1; return "id-\(next)" })
        let baseline = SurfaceBaseline()
        let first = capture(genericId)
        XCTAssertTrue(live.prepareCommit(adapterId: genericId, selecting: first.selectedHandles, pin: nil))
        let firstNodes = try XCTUnwrap(first.materializeNodes(nodeID: { live.identifier(for: $0) }))
        let initial = baseline.snapshot(surfaceId: "surface", scope: "window", nodes: firstNodes, complete: true,
            matchingKnown: true, truncated: false, missingReasons: [])
        XCTAssertEqual(initial.mode, "full")
        XCTAssertEqual(initial.revision, 1)

        var rejected = live
        let failed = capture(vscodeId, child: 3, text: "never committed")
        XCTAssertTrue(rejected.prepareCommit(adapterId: vscodeId, selecting: failed.selectedHandles, pin: nil))
        XCTAssertNotNil(failed.materializeNodes(nodeID: { rejected.identifier(for: $0) }))
        XCTAssertEqual(live.adapterId, genericId)

        let again = capture(genericId)
        XCTAssertFalse(live.prepareCommit(adapterId: genericId, selecting: again.selectedHandles, pin: nil))
        let againNodes = try XCTUnwrap(again.materializeNodes(nodeID: { live.identifier(for: $0) }))
        let accepted = baseline.snapshot(surfaceId: "surface", scope: "window", nodes: againNodes, complete: true,
            matchingKnown: true, truncated: false, missingReasons: [])
        XCTAssertEqual(accepted.mode, "diff")
        XCTAssertEqual(accepted.baseRevision, 1)
        XCTAssertTrue(accepted.added.isEmpty)
        XCTAssertTrue(accepted.updated.isEmpty)
        XCTAssertTrue(accepted.removed.isEmpty)
    }

    func testBatchRolloverIsBoundedAndKeepsParentAndFocusReferencesStable() throws {
        var next = 0
        var map = AXSurfaceNodeMap<Int>(equal: ==, makeID: { next += 1; return "id-\(next)" })
        let focus = try XCTUnwrap(map.identifier(for: 999))
        _ = map.prepareCommit(adapterId: genericId, selecting: [], pin: (999, focus))
        for index in 0..<191 { XCTAssertNotNil(map.identifier(for: index)) }
        XCTAssertNil(map.identifier(for: 1000))
        let batch = capture(genericId, child: 1001)
        XCTAssertTrue(map.prepareCommit(adapterId: genericId, selecting: batch.selectedHandles, pin: (999, focus)))
        let nodes = try XCTUnwrap(batch.materializeNodes(nodeID: { map.identifier(for: $0) }))
        XCTAssertEqual(map.identifier(for: 999), focus)
        XCTAssertEqual(nodes[1].parentId, nodes[0].id)
    }

    func testMalformedNativeCaptureRejectsBeforeAllocatingAnyStableIDs() {
        let invalid = AXSurfaceCaptureValue<Int>(
            nodes: [.init(id: "leaf", parentId: "unseen", role: "text", text: "synthetic", observedAtMs: 1)],
            truncated: false,
            reasons: [],
            complete: true,
            geometry: nil,
            adapterId: genericId,
            references: [("leaf", 2)]
        )
        var allocations = 0
        XCTAssertNil(invalid.materializeNodes(nodeID: { _ in allocations += 1; return "id" }))
        XCTAssertEqual(allocations, 0)
    }

    func testExtraObservedNotificationsScopeDeduplicateFilterReservedAndStayDirtyOnly() {
        let specs: [ObservedAXNotification] = [
            ObservedAXNotification(scope: .application, name: "AXApplicationShown"),
            ObservedAXNotification(scope: .window, name: "AXLayoutChanged"),
            ObservedAXNotification(scope: .window, name: "AXLayoutChanged"), // duplicate
            ObservedAXNotification(scope: .focusedField, name: "AXTitleChanged"),
            ObservedAXNotification(scope: .application, name: kAXMenuOpenedNotification), // reserved
            ObservedAXNotification(scope: .window, name: kAXFocusedWindowChangedNotification), // reserved
            ObservedAXNotification(scope: .window, name: "AX Bad\nName"), // whitespace/control rejected
            ObservedAXNotification(scope: .window, name: String(repeating: "A", count: 129)), // >128 rejected
        ]

        // When window & field are present, each scope resolves to its matching handle with duplicates and reserved names filtered.
        let full = AXSessionObserver.resolveExtraNotifications(
            from: specs,
            application: 100,
            window: 200,
            field: 300,
            equal: ==
        )
        XCTAssertEqual(full.map(\.0), [100, 200, 300])
        XCTAssertEqual(full.map(\.1), ["AXApplicationShown", "AXLayoutChanged", "AXTitleChanged"])

        // Direct resolution enforces the 8-item cap even when specs bypass AppAdapterSpec.
        let overCap = (1...12).map { ObservedAXNotification(scope: .window, name: "AXExtra\($0)") }
        let capped = AXSessionObserver.resolveExtraNotifications(
            from: overCap,
            application: 100,
            window: 200,
            field: nil,
            equal: ==
        )
        XCTAssertEqual(capped.count, AppAdapterSpec.maxExtraObservedNotifications)
        XCTAssertEqual(capped.first?.1, "AXExtra1")
        XCTAssertEqual(capped.last?.1, "AXExtra8")

        // Reuse check distinguishes menuActionsEnabled, window/field presence, and extra notification changes.
        let baseExtra: [(Int, String)] = [(200, "AXLayoutChanged"), (300, "AXTitleChanged")]
        XCTAssertTrue(AXSessionObserver.canReuseTarget(
            observedApp: 100, observedWindow: 200, observedField: 300, observedMenuActions: false, observedExtra: baseExtra,
            targetApp: 100, targetWindow: 200, targetField: 300, targetMenuActions: false, targetExtra: baseExtra,
            equalElement: ==, equalName: ==
        ))
        XCTAssertFalse(AXSessionObserver.canReuseTarget(
            observedApp: 100, observedWindow: 200, observedField: 300, observedMenuActions: false, observedExtra: baseExtra,
            targetApp: 100, targetWindow: 200, targetField: 300, targetMenuActions: true, targetExtra: baseExtra,
            equalElement: ==, equalName: ==
        ))
        XCTAssertFalse(AXSessionObserver.canReuseTarget(
            observedApp: 100, observedWindow: 200, observedField: 300, observedMenuActions: false, observedExtra: baseExtra,
            targetApp: 100, targetWindow: 200, targetField: 300, targetMenuActions: false, targetExtra: Array(baseExtra.reversed()),
            equalElement: ==, equalName: ==
        ))
        XCTAssertFalse(AXSessionObserver.canReuseTarget(
            observedApp: 100, observedWindow: 200, observedField: 300, observedMenuActions: false, observedExtra: baseExtra,
            targetApp: 100, targetWindow: 200, targetField: 300, targetMenuActions: false, targetExtra: [],
            equalElement: ==, equalName: ==
        ))
        XCTAssertFalse(AXSessionObserver.canReuseTarget(
            observedApp: 100, observedWindow: 200, observedField: 300, observedMenuActions: false, observedExtra: baseExtra,
            targetApp: 100, targetWindow: 200, targetField: nil, targetMenuActions: false, targetExtra: baseExtra,
            equalElement: ==, equalName: ==
        ))

        // When window and field are absent, only application-scoped notifications resolve.
        let appOnly = AXSessionObserver.resolveExtraNotifications(
            from: specs,
            application: 100,
            window: nil,
            field: nil,
            equal: ==
        )
        XCTAssertEqual(appOnly.map(\.0), [100])
        XCTAssertEqual(appOnly.map(\.1), ["AXApplicationShown"])

        // Extra notifications strictly mark dirty (focusChanged == false), never reset focus or fire menu callbacks when disabled.
        var invalidations: [Bool] = []
        var menuCallbacks = 0
        let observer = AXSessionObserver(callbacks: .init(
            markOperation: { _, _ in },
            onInvalidate: { focusChanged in invalidations.append(focusChanged) },
            onMenuOpened: { _ in menuCallbacks += 1 },
            onMenuClosed: { _ in menuCallbacks += 1 },
            onMenuSelectionChanged: { _ in menuCallbacks += 1 },
            fetchMenuBarHandles: { _, _, _ in (nil, nil) },
            hasMenuBar: { false },
            needsMenuBarHandles: { false },
            setMenuBarHandles: { _, _ in },
            detachMenuObservers: { _, _ in },
            onObserverReleased: {}
        ))
        let element = AXUIElementCreateSystemWide()
        observer.handleCallback(element: element, notification: "AXLayoutChanged")
        observer.handleCallback(element: element, notification: "AXTitleChanged")
        observer.handleCallback(element: element, notification: kAXMenuOpenedNotification)
        observer.handleCallback(element: element, notification: kAXFocusedWindowChangedNotification)

        XCTAssertEqual(menuCallbacks, 0, "Menu callbacks must not fire when menuActionsEnabled is false")
        XCTAssertEqual(invalidations, [false, false, true])
    }
}
