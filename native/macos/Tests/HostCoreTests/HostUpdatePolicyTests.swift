import Foundation
import XCTest
@testable import HostCore

final class HostUpdatePolicyTests: XCTestCase {
    private let validFeedURL = "https://github.com/mark9804/computer-history-mcp/releases/latest/download/appcast.xml"
    // Synthetic 32-byte all-0x11 Base64 string (not a real key).
    private let validSyntheticEdKey = Data(repeating: 0x11, count: 32).base64EncodedString()

    func testEvaluateEnforcesEnvironmentFeedKeyAndTeamIdGates() throws {
        let validInfo: [String: Any] = [
            "SUFeedURL": validFeedURL,
            "SUPublicEDKey": validSyntheticEdKey,
        ]

        // 1. Explicit env disable overrides everything.
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(
                infoDictionary: validInfo,
                teamIdentifier: "TEAM000001",
                environment: ["COMPUTER_HISTORY_DISABLE_UPDATER": "1"]
            ),
            .disabled(reason: .disabledByEnvironment)
        )

        // 2. Missing or insecure (http://) feed URL disables updater.
        for badFeed in ["", "http://example.com/appcast.xml", "ftp://example.com/appcast.xml", "https:///appcast.xml"] {
            var info = validInfo
            info["SUFeedURL"] = badFeed
            XCTAssertEqual(
                HostUpdatePolicy.evaluate(infoDictionary: info, teamIdentifier: "TEAM000001", environment: [:]),
                .disabled(reason: .missingFeedURL),
                "Expected missingFeedURL for \(badFeed)"
            )
        }
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(
                infoDictionary: ["SUPublicEDKey": validSyntheticEdKey],
                teamIdentifier: "TEAM000001",
                environment: [:]
            ),
            .disabled(reason: .missingFeedURL)
        )

        // 3. Missing, non-Base64, or non-32-byte SUPublicEDKey disables updater.
        for badKey in ["", "not-base64!!!", Data(repeating: 0x22, count: 16).base64EncodedString(), Data(repeating: 0x22, count: 33).base64EncodedString()] {
            var info = validInfo
            info["SUPublicEDKey"] = badKey
            XCTAssertEqual(
                HostUpdatePolicy.evaluate(infoDictionary: info, teamIdentifier: "TEAM000001", environment: [:]),
                .disabled(reason: .missingPublicEDKey),
                "Expected missingPublicEDKey for \(badKey)"
            )
        }

        // 4. Unsigned / ad-hoc builds (nil or empty team identifier) disable updater.
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: validInfo, teamIdentifier: nil, environment: [:]),
            .disabled(reason: .unsignedOrAdHocBuild)
        )
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: validInfo, teamIdentifier: "   ", environment: [:]),
            .disabled(reason: .unsignedOrAdHocBuild)
        )

        // 5. Valid signed configuration enables updater with parsed HTTPS URL.
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: validInfo, teamIdentifier: "TEAM000001", environment: [:]),
            .enabled(feedURL: try XCTUnwrap(URL(string: validFeedURL)))
        )
    }

    func testDetectTeamIdentifierReturnsNilForUnsignedAndAdHocSignedBinaries() throws {
        XCTAssertNil(HostUpdatePolicy.detectTeamIdentifier(executablePath: "relative/path"))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-unsigned-probe-\(UUID().uuidString)")
        try Data("#!/bin/sh\n".utf8).write(to: tmp)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }
        XCTAssertNil(HostUpdatePolicy.detectTeamIdentifier(executablePath: tmp.path))

        // Copy a real Mach-O binary and apply an ad-hoc signature (`codesign --force --sign -`)
        // via direct posix_spawn (no /bin/sh) to verify ad-hoc Mach-O returns nil teamIdentifier.
        let adHocCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-adhoc-macho-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: adHocCopy)
        addTeardownBlock { try? FileManager.default.removeItem(at: adHocCopy) }

        let argvStrings = ["/usr/bin/codesign", "--force", "--sign", "-", adHocCopy.path]
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        var pid: pid_t = 0
        XCTAssertEqual(posix_spawn(&pid, "/usr/bin/codesign", nil, nil, &cArgs, nil), 0)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        XCTAssertEqual(status & 0x7f, 0)
        XCTAssertEqual((status >> 8) & 0xff, 0)
        XCTAssertNil(HostUpdatePolicy.detectTeamIdentifier(executablePath: adHocCopy.path))
    }

    func testGentleUpdateReminderStateTracksAndOverwritesScheduledUpdatesOnly() {
        var state = GentleUpdateReminderState()
        XCTAssertNil(state.pendingVersion)

        // User-initiated checks present Sparkle's own window directly without adding an unread dot.
        state.recordScheduledUpdateFound(version: "0.3.0", userInitiated: true)
        XCTAssertNil(state.pendingVersion)

        // Blank versions are ignored.
        state.recordScheduledUpdateFound(version: "   ", userInitiated: false)
        XCTAssertNil(state.pendingVersion)

        // Scheduled background update sets pending version cleanly.
        state.recordScheduledUpdateFound(version: " 0.3.0 ", userInitiated: false)
        XCTAssertEqual(state.pendingVersion, "0.3.0")

        // A newer scheduled update supersedes the earlier unread version cleanly.
        state.recordScheduledUpdateFound(version: "0.3.1", userInitiated: false)
        XCTAssertEqual(state.pendingVersion, "0.3.1")

        // User attention / session finish / no-update clears pending reminder.
        state.clearPendingReminder()
        XCTAssertNil(state.pendingVersion)
    }
}
