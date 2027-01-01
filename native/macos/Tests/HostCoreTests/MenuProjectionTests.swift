import Foundation
import XCTest
@testable import HostCore

final class MenuProjectionTests: XCTestCase {
    func testProjectionsCoverAllLifecycleKeychainPermissionAndFaultStates() {
        let starting = MenuProjection.project(workerState: .starting, status: nil, port: 43180)
        XCTAssertEqual(starting.badgeState, .idle)
        XCTAssertEqual(starting.headlineText, "Server Starting...")
        XCTAssertEqual(starting.mcpEndpointURL, "http://127.0.0.1:43180/mcp")
        XCTAssertNil(starting.primaryCaptureAction)

        let faulted = MenuProjection.project(workerState: .faulted, status: nil, port: 43180)
        XCTAssertEqual(faulted.badgeState, .attention)
        XCTAssertTrue(faulted.showRestartServer)
        XCTAssertFalse(faulted.canReloadCollector)

        let notInit = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "not-initialized", reason: ""),
            port: 43180
        )
        XCTAssertEqual(notInit.badgeState, .idle)
        XCTAssertTrue(notInit.showInitializeStorage)
        XCTAssertFalse(notInit.showAuthorizeKeychain)

        let indexing = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(
                state: "not-initialized",
                reason: "",
                storageInitProgress: ObservedStorageInitProgress(
                    phase: "segments",
                    segmentsLoaded: 12,
                    segmentsTotal: 28,
                    bytesLoaded: 12_000,
                    bytesTotal: 28_000
                )
            ),
            port: 43180
        )
        XCTAssertEqual(indexing.badgeState, .idle)
        XCTAssertEqual(indexing.headlineText, "Opening Store (43% - 12/28 segments)...")
        XCTAssertFalse(indexing.showInitializeStorage)

        let keychainRequired = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "not-initialized", reason: "keychain-ui-required"),
            port: 43180
        )
        XCTAssertEqual(keychainRequired.badgeState, .attention)
        XCTAssertEqual(keychainRequired.headlineText, "Keychain Access Required")
        XCTAssertTrue(keychainRequired.showAuthorizeKeychain)
        XCTAssertFalse(keychainRequired.showInitializeStorage)

        let axNotGranted = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(
                state: "stopped",
                reason: "",
                permissions: ObservedPermissions(accessibility: "not-granted", inputMonitoring: "granted", screenRecording: "granted")
            ),
            port: 43180
        )
        XCTAssertEqual(axNotGranted.badgeState, .attention)
        XCTAssertEqual(axNotGranted.headlineText, "Accessibility Permission Required")

        let running = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(
                state: "running",
                reason: "",
                permissions: ObservedPermissions(accessibility: "granted", inputMonitoring: "granted", screenRecording: "granted")
            ),
            port: 43180
        )
        XCTAssertEqual(running.badgeState, .running)
        XCTAssertEqual(running.primaryCaptureAction, .pause)
        XCTAssertTrue(running.canStopCapture)
        XCTAssertTrue(running.canReloadCollector)

        let userPaused = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "paused", reason: "user-paused"),
            port: 43180
        )
        XCTAssertEqual(userPaused.badgeState, .paused)
        XCTAssertEqual(userPaused.headlineText, "Capture Paused")
        XCTAssertEqual(userPaused.primaryCaptureAction, .resume)
        XCTAssertTrue(userPaused.canStopCapture)

        let faultPaused = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "paused", reason: "input-monitoring-disabled"),
            port: 43180
        )
        XCTAssertEqual(faultPaused.badgeState, .attention)
        XCTAssertEqual(faultPaused.headlineText, "Capture Paused (input-monitoring-disabled)")

        for transientReason in ["screen-locked", "desktop-lock-transition", "secure-input-suppressed", "read-timeout-recovering"] {
            let transientPaused = MenuProjection.project(
                workerState: .running,
                status: ObservedStatus(state: "paused", reason: transientReason, pauseAutoResumable: true),
                port: 43180
            )
            XCTAssertEqual(transientPaused.badgeState, .paused, transientReason)
            XCTAssertEqual(transientPaused.headlineText, "Capture Paused (\(transientReason))", transientReason)
            XCTAssertEqual(transientPaused.primaryCaptureAction, .resume, transientReason)

            // When the collector reports a latched (non-auto-resumable) pause carrying a desktop or
            // recovery reason (e.g. read-timeout recovery interrupted by screen-locked), surface attention.
            let latchedPaused = MenuProjection.project(
                workerState: .running,
                status: ObservedStatus(state: "paused", reason: transientReason, pauseAutoResumable: false),
                port: 43180
            )
            XCTAssertEqual(latchedPaused.badgeState, .attention, "latched \(transientReason)")
            XCTAssertEqual(latchedPaused.headlineText, "Capture Paused (\(transientReason))", "latched \(transientReason)")
            XCTAssertEqual(latchedPaused.primaryCaptureAction, .resume, "latched \(transientReason)")
        }

        let stopped = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "stopped", reason: ""),
            port: 43180
        )
        XCTAssertEqual(stopped.badgeState, .idle)
        XCTAssertEqual(stopped.primaryCaptureAction, .start)
        XCTAssertFalse(stopped.canStopCapture)
        XCTAssertFalse(stopped.canCheckForUpdates)
        XCTAssertFalse(stopped.hasPendingUpdate)
        XCTAssertEqual(stopped.updateMenuTitle, "Check for Updates...")
        XCTAssertNotNil(stopped.updateDisabledReason)
    }

    func testProjectionsPreserveUpdateStateAcrossNormalPendingAndFaultedStates() {
        let enabledIdle = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "running", reason: ""),
            port: 43180,
            updateState: HostUpdateMenuState(canCheckForUpdates: true)
        )
        XCTAssertTrue(enabledIdle.canCheckForUpdates)
        XCTAssertFalse(enabledIdle.hasPendingUpdate)
        XCTAssertEqual(enabledIdle.updateMenuTitle, "Check for Updates...")
        XCTAssertNil(enabledIdle.updateDisabledReason)

        let pendingPlain = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "running", reason: ""),
            port: 43180,
            updateState: HostUpdateMenuState(canCheckForUpdates: true, pendingVersion: "0.3.0")
        )
        XCTAssertTrue(pendingPlain.canCheckForUpdates)
        XCTAssertTrue(pendingPlain.hasPendingUpdate)
        XCTAssertEqual(pendingPlain.updateMenuTitle, "Update Available (v0.3.0)...")

        let pendingPrefixed = MenuProjection.project(
            workerState: .starting,
            status: nil,
            port: 43180,
            updateState: HostUpdateMenuState(canCheckForUpdates: true, pendingVersion: "v0.3.1")
        )
        XCTAssertTrue(pendingPrefixed.canCheckForUpdates)
        XCTAssertTrue(pendingPrefixed.hasPendingUpdate)
        XCTAssertEqual(pendingPrefixed.updateMenuTitle, "Update Available (v0.3.1)...")

        // Even if the Node worker crash-loops, the user must still be able to update out of the bug.
        let faultedWithUpdate = MenuProjection.project(
            workerState: .faulted,
            status: nil,
            port: 43180,
            updateState: HostUpdateMenuState(
                canCheckForUpdates: true,
                pendingVersion: "0.9.1-canary.2",
                updateChannel: .canary
            )
        )
        XCTAssertEqual(faultedWithUpdate.badgeState, .attention)
        XCTAssertTrue(faultedWithUpdate.showRestartServer)
        XCTAssertTrue(faultedWithUpdate.canCheckForUpdates)
        XCTAssertTrue(faultedWithUpdate.hasPendingUpdate)
        XCTAssertEqual(faultedWithUpdate.updateMenuTitle, "Update Available (v0.9.1-canary.2)...")
        XCTAssertEqual(faultedWithUpdate.updateChannel, .canary)

        // Update channel propagates through starting (nil status) and running projections, even in ad-hoc dev builds.
        let startingCanary = MenuProjection.project(
            workerState: .starting,
            status: nil,
            port: 43180,
            updateState: HostUpdateMenuState(canCheckForUpdates: false, updateChannel: .canary)
        )
        XCTAssertEqual(startingCanary.updateChannel, .canary)
        XCTAssertFalse(startingCanary.canCheckForUpdates)

        let runningCanary = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "running", reason: ""),
            port: 43180,
            updateState: HostUpdateMenuState(canCheckForUpdates: true, updateChannel: .canary)
        )
        XCTAssertEqual(runningCanary.updateChannel, .canary)
        XCTAssertEqual(enabledIdle.updateChannel, .stable)

        // Version title and repository URL propagate cleanly across starting, running, and faulted projections.
        let customRepo = URL(string: "https://github.com/acme-org/custom-fork")!
        let faultedVersion = MenuProjection.project(
            workerState: .faulted,
            status: nil,
            port: 43180,
            versionMenuTitle: "Computer History 0.9.1-canary.2",
            repositoryURL: customRepo
        )
        XCTAssertEqual(faultedVersion.versionMenuTitle, "Computer History 0.9.1-canary.2")
        XCTAssertEqual(faultedVersion.repositoryURL, customRepo)

        let startingVersion = MenuProjection.project(
            workerState: .starting,
            status: nil,
            port: 43180,
            versionMenuTitle: "Computer History 0.9.0",
            repositoryURL: HostUpdatePolicy.defaultRepositoryURL
        )
        XCTAssertEqual(startingVersion.versionMenuTitle, "Computer History 0.9.0")
        XCTAssertEqual(startingVersion.repositoryURL, HostUpdatePolicy.defaultRepositoryURL)

        let runningVersion = MenuProjection.project(
            workerState: .running,
            status: ObservedStatus(state: "running", reason: ""),
            port: 43180,
            versionMenuTitle: "Computer History 0.9.0",
            repositoryURL: customRepo
        )
        XCTAssertEqual(runningVersion.versionMenuTitle, "Computer History 0.9.0")
        XCTAssertEqual(runningVersion.repositoryURL, customRepo)
    }

    func testStatusResponseParserPreservesOpaqueActiveScopeJSON() throws {
        let json = """
        {
          "status": {
            "state": "running",
            "reason": "",
            "activeScope": {
              "applicationScope": "denylist",
              "visualOcrLanguages": ["en", "zh-Hans"]
            }
          },
          "permissions": {
            "accessibility": "granted",
            "inputMonitoring": "granted",
            "screenRecording": "not-granted"
          }
        }
        """
        let parsed = try StatusResponseParser.parse(Data(json.utf8))
        XCTAssertEqual(parsed.status.state, "running")
        XCTAssertEqual(parsed.status.permissions?.accessibility, "granted")
        XCTAssertEqual(parsed.status.permissions?.screenRecording, "not-granted")
        let scopeData = try XCTUnwrap(parsed.activeScopeJSON)
        let scopeObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: scopeData) as? [String: Any])
        XCTAssertEqual(scopeObj["applicationScope"] as? String, "denylist")
        XCTAssertEqual(scopeObj["visualOcrLanguages"] as? [String], ["en", "zh-Hans"])
        XCTAssertNil(parsed.status.pauseAutoResumable)

        for expected in [true, false] {
            let pausedJson = """
            {
              "status": {
                "state": "paused",
                "reason": "screen-locked",
                "collector": {
                  "state": "paused",
                  "reason": "screen-locked",
                  "pauseAutoResumable": \(expected ? "true" : "false")
                }
              }
            }
            """
            let parsedPaused = try StatusResponseParser.parse(Data(pausedJson.utf8))
            XCTAssertEqual(parsedPaused.status.pauseAutoResumable, expected)
            let merged = parsedPaused.status.mergingPermissions(
                fallback: ObservedPermissions(
                    accessibility: "granted",
                    inputMonitoring: "granted",
                    screenRecording: "granted"
                )
            )
            XCTAssertEqual(merged.pauseAutoResumable, expected)
            XCTAssertEqual(merged.permissions?.accessibility, "granted")
        }
    }
}
