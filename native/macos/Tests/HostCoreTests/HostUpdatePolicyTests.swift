import Darwin
import Foundation
import XCTest
@testable import HostCore

final class HostUpdatePolicyTests: XCTestCase {
    private let validFeedURL = "https://github.com/mark9804/computer-history-mcp/releases/latest/download/appcast.xml"
    private let derivedCanaryFeedURL = "https://github.com/mark9804/computer-history-mcp/releases/download/canary/appcast.xml"
    // Synthetic 32-byte all-0x11 Base64 string (not a real key).
    private let validSyntheticEdKey = Data(repeating: 0x11, count: 32).base64EncodedString()

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-update-channel-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testEvaluateEnforcesEnvironmentFeedKeyTeamIdAndCanaryFeedDerivation() throws {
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

        // 5. Valid signed GitHub feed derives CHCanaryFeedURL automatically when absent.
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: validInfo, teamIdentifier: "TEAM000001", environment: [:]),
            .enabled(
                stableFeedURL: try XCTUnwrap(URL(string: validFeedURL)),
                canaryFeedURL: try XCTUnwrap(URL(string: derivedCanaryFeedURL))
            )
        )

        // 6. Explicit valid HTTPS CHCanaryFeedURL overrides derivation.
        var explicitCanaryInfo = validInfo
        explicitCanaryInfo["CHCanaryFeedURL"] = "https://updates.example.com/canary/appcast.xml"
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: explicitCanaryInfo, teamIdentifier: "TEAM000001", environment: [:]),
            .enabled(
                stableFeedURL: try XCTUnwrap(URL(string: validFeedURL)),
                canaryFeedURL: try XCTUnwrap(URL(string: "https://updates.example.com/canary/appcast.xml"))
            )
        )

        // 7. Insecure HTTP CHCanaryFeedURL is ignored and falls back to derived HTTPS URL.
        var insecureCanaryInfo = validInfo
        insecureCanaryInfo["CHCanaryFeedURL"] = "http://insecure.example.com/canary/appcast.xml"
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(infoDictionary: insecureCanaryInfo, teamIdentifier: "TEAM000001", environment: [:]),
            .enabled(
                stableFeedURL: try XCTUnwrap(URL(string: validFeedURL)),
                canaryFeedURL: try XCTUnwrap(URL(string: derivedCanaryFeedURL))
            )
        )

        // 8. Non-GitHub HTTPS SUFeedURL without CHCanaryFeedURL falls back to stableFeedURL.
        let customStableURL = "https://updates.example.com/custom-feed.xml"
        XCTAssertEqual(
            HostUpdatePolicy.evaluate(
                infoDictionary: [
                    "SUFeedURL": customStableURL,
                    "SUPublicEDKey": validSyntheticEdKey,
                ],
                teamIdentifier: "TEAM000001",
                environment: [:]
            ),
            .enabled(
                stableFeedURL: try XCTUnwrap(URL(string: customStableURL)),
                canaryFeedURL: try XCTUnwrap(URL(string: customStableURL))
            )
        )
    }

    func testUpdateChannelStorePrecedenceAtomicSaveAndSymlinkSafety() throws {
        XCTAssertEqual(HostUpdateChannel.stable.rawValue, "stable")
        XCTAssertEqual(HostUpdateChannel.canary.rawValue, "canary")
        XCTAssertEqual(HostUpdateChannel.stable.menuTitle, "Stable")
        XCTAssertEqual(HostUpdateChannel.canary.menuTitle, "Canary")
        XCTAssertEqual(HostUpdateChannel.allCases, [.stable, .canary])

        let dataDir = try makeTempDir()
        let channelFile = dataDir.appendingPathComponent(UpdateChannelStore.filename)

        // 1. Default precedence without file: Info.plist > env > stable.
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(dataDir: dataDir.path, infoDictionary: [:], environment: [:]),
            .stable
        )
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: [:],
                environment: ["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL": "canary"]
            ),
            .canary
        )
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: ["CHDefaultUpdateChannel": "stable"],
                environment: ["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL": "canary"]
            ),
            .stable
        )
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: ["CHDefaultUpdateChannel": "canary"],
                environment: [:]
            ),
            .canary
        )
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: ["CHDefaultUpdateChannel": "beta"],
                environment: ["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL": "nightly"]
            ),
            .stable
        )

        // 2. Atomic save creates 0600 file with exact schema and overrides Info.plist / env defaults.
        try UpdateChannelStore.saveChannel(.canary, dataDir: dataDir.path, nowMs: 1_735_200_000_000)
        var st = stat()
        XCTAssertEqual(lstat(channelFile.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let savedRaw = try Data(contentsOf: channelFile)
        let savedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: savedRaw) as? [String: Any])
        XCTAssertEqual(savedObj["version"] as? Int, 1)
        XCTAssertEqual(savedObj["channel"] as? String, "canary")
        XCTAssertEqual((savedObj["updatedAtMs"] as? NSNumber)?.int64Value, 1_735_200_000_000)

        // No temporary files left behind.
        let entries = try FileManager.default.contentsOfDirectory(atPath: dataDir.path)
        XCTAssertEqual(entries, [UpdateChannelStore.filename])

        // Saved file wins over Info.plist and environment defaults.
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: ["CHDefaultUpdateChannel": "stable"],
                environment: ["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL": "stable"]
            ),
            .canary
        )

        // Overwriting back to stable succeeds atomically.
        try UpdateChannelStore.saveChannel(.stable, dataDir: dataDir.path, nowMs: 1_735_200_000_123)
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(
                dataDir: dataDir.path,
                infoDictionary: ["CHDefaultUpdateChannel": "canary"],
                environment: ["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL": "canary"]
            ),
            .stable
        )

        // 3. Corrupt, wrong-version, boolean-version, invalid-channel, and oversized files fall through safely.
        let badPayloads = [
            "{not-json",
            "{\"version\":2,\"channel\":\"canary\"}",
            "{\"version\":true,\"channel\":\"canary\"}",
            "{\"version\":\"1\",\"channel\":\"canary\"}",
            "{\"version\":1,\"channel\":\"beta\"}",
            "{\"version\":1,\"channel\":\"CANARY\"}",
            String(repeating: " ", count: UpdateChannelStore.maxFileBytes + 32),
        ]
        for payload in badPayloads {
            try Data(payload.utf8).write(to: channelFile)
            XCTAssertNil(UpdateChannelStore.readSavedChannel(dataDir: dataDir.path), "Must reject payload: \(payload.prefix(40))")
            XCTAssertEqual(
                UpdateChannelStore.resolveChannel(
                    dataDir: dataDir.path,
                    infoDictionary: ["CHDefaultUpdateChannel": "canary"],
                    environment: [:]
                ),
                .canary
            )
        }

        // 4. Symlink at update-channel.json is rejected on BOTH read and save (target untouched).
        try FileManager.default.removeItem(at: channelFile)
        let outsideTarget = try makeTempDir().appendingPathComponent("outside.json")
        let outsidePayload = "{\"version\":1,\"channel\":\"canary\",\"updatedAtMs\":1}\n"
        try Data(outsidePayload.utf8).write(to: outsideTarget)
        try FileManager.default.createSymbolicLink(at: channelFile, withDestinationURL: outsideTarget)

        XCTAssertNil(UpdateChannelStore.readSavedChannel(dataDir: dataDir.path))
        XCTAssertEqual(
            UpdateChannelStore.resolveChannel(dataDir: dataDir.path, infoDictionary: [:], environment: [:]),
            .stable
        )
        XCTAssertThrowsError(try UpdateChannelStore.saveChannel(.stable, dataDir: dataDir.path)) { err in
            XCTAssertEqual(err as? UpdateChannelStoreError, .unsafeFile(channelFile.path))
        }
        XCTAssertEqual(try String(contentsOf: outsideTarget, encoding: .utf8), outsidePayload)
    }

    func testSparkleStandardVersionComparatorMonotonicFourPartOrdering() throws {
        // Locate Sparkle.framework unpacked by SwiftPM next to Package.swift and invoke the real
        // SUStandardVersionComparator so monotonic build-version ordering is verified against Sparkle 2.
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let artifactsRoot = packageRoot.appendingPathComponent(".build/artifacts")
        var sparkleFrameworkURL: URL?
        if let enumerator = FileManager.default.enumerator(at: artifactsRoot, includingPropertiesForKeys: nil) {
            for case let candidate as URL in enumerator {
                if candidate.lastPathComponent == "Sparkle.framework" && candidate.path.contains("/macos") {
                    sparkleFrameworkURL = candidate
                    break
                }
            }
        }
        let frameworkURL = try XCTUnwrap(
            sparkleFrameworkURL,
            "Sparkle.framework should be resolved under \(artifactsRoot.path)"
        )
        let bundle = try XCTUnwrap(Bundle(url: frameworkURL))
        XCTAssertTrue(bundle.load(), "Failed to load Sparkle.framework from \(frameworkURL.path)")

        let comparatorClass: AnyClass = try XCTUnwrap(NSClassFromString("SUStandardVersionComparator"))
        let defaultSel = NSSelectorFromString("defaultComparator")
        let compareSel = NSSelectorFromString("compareVersion:toVersion:")

        typealias DefaultIMP = @convention(c) (AnyClass, Selector) -> AnyObject
        typealias CompareIMP = @convention(c) (AnyObject, Selector, NSString, NSString) -> Int

        let defaultMethod = try XCTUnwrap(class_getClassMethod(comparatorClass, defaultSel))
        let defaultFn = unsafeBitCast(method_getImplementation(defaultMethod), to: DefaultIMP.self)
        let comparator = defaultFn(comparatorClass, defaultSel)

        let compareMethod = try XCTUnwrap(class_getInstanceMethod(comparatorClass, compareSel))
        let compareFn = unsafeBitCast(method_getImplementation(compareMethod), to: CompareIMP.self)

        let orderedVersions = [
            "0.9.0",
            "0.9.0.10000",
            "0.9.1.1",
            "0.9.1.2",
            "0.9.1.9999",
            "0.9.1.10000",
            "0.9.2.1",
        ]
        for idx in 0..<(orderedVersions.count - 1) {
            let a = orderedVersions[idx]
            let b = orderedVersions[idx + 1]
            let asc = compareFn(comparator, compareSel, a as NSString, b as NSString)
            let desc = compareFn(comparator, compareSel, b as NSString, a as NSString)
            XCTAssertEqual(asc, ComparisonResult.orderedAscending.rawValue, "Expected \(a) < \(b)")
            XCTAssertEqual(desc, ComparisonResult.orderedDescending.rawValue, "Expected \(b) > \(a)")
        }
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

    func testResolveRepositoryURLAndFormatVersionMenuTitle() {
        XCTAssertEqual(
            HostUpdatePolicy.resolveRepositoryURL(infoDictionary: [:]),
            HostUpdatePolicy.defaultRepositoryURL
        )
        XCTAssertEqual(
            HostUpdatePolicy.resolveRepositoryURL(infoDictionary: [
                "SUFeedURL": "https://github.com/mark9804/computer-history-mcp/releases/latest/download/appcast.xml",
            ]).absoluteString,
            "https://github.com/mark9804/computer-history-mcp"
        )
        XCTAssertEqual(
            HostUpdatePolicy.resolveRepositoryURL(infoDictionary: [
                "SUFeedURL": "https://github.com/acme-org/custom.fork-1/releases/latest/download/appcast.xml",
            ]).absoluteString,
            "https://github.com/acme-org/custom.fork-1"
        )
        // Non-GitHub, insecure HTTP, userinfo/port/query/fragment, encoded/dot traversal, or
        // non-releases paths fall back safely to defaultRepositoryURL.
        for badFeed in [
            "http://github.com/acme/fork/releases/latest/download/appcast.xml",
            "https://github.com.evil.com/acme/fork/releases/latest/download/appcast.xml",
            "https://evil@github.com/acme/fork/releases/latest/download/appcast.xml",
            "https://github.com:8443/acme/fork/releases/latest/download/appcast.xml",
            "https://github.com/acme/fork/releases/latest/download/appcast.xml?x=1",
            "https://github.com/acme/fork/releases/latest/download/appcast.xml#frag",
            "https://updates.example.com/owner/repo/releases/latest/download/appcast.xml",
            "https://github.com/only-owner",
            "https://github.com/settings/tokens",
            "https://github.com/acme/fork",
            "https://github.com//acme/fork/releases/latest/download/appcast.xml",
            "https://github.com/acme/foo%2fbar/releases/latest/download/appcast.xml",
            "https://github.com/acme/%2e%2e/releases/latest/download/appcast.xml",
            "https://github.com/acme/../evil/releases/latest/download/appcast.xml",
            "https://github.com/acme/repo/../evil/releases/latest/download/appcast.xml",
            "https://github.com/acme/bad..repo/releases/latest/download/appcast.xml",
        ] {
            XCTAssertEqual(
                HostUpdatePolicy.resolveRepositoryURL(infoDictionary: ["SUFeedURL": badFeed]),
                HostUpdatePolicy.defaultRepositoryURL,
                "Expected defaultRepositoryURL fallback for \(badFeed)"
            )
        }

        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: ["CFBundleShortVersionString": "0.9.0"]),
            "Computer History 0.9.0"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: ["CFBundleShortVersionString": " v0.9.1-canary.2 "]),
            "Computer History 0.9.1-canary.2"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: ["CFBundleShortVersionString": "V1.0.0"]),
            "Computer History 1.0.0"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: ["CFBundleShortVersionString": "   "]),
            "Computer History"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: [:]),
            "Computer History"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: [:], fallbackVersion: "   "),
            "Computer History"
        )
        XCTAssertEqual(
            HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: [:], fallbackVersion: "v1.2.3"),
            "Computer History 1.2.3"
        )
    }
}
