import Darwin
import Foundation
import XCTest
@testable import HostCore

final class HostBundleLayoutTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-host-layout-test-\(UUID().uuidString)")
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

    private func buildSyntheticBundle(in root: URL) throws -> URL {
        let app = root.appendingPathComponent("ComputerHistoryHost.app")
        let dirs = [
            app.appendingPathComponent("Contents/MacOS"),
            app.appendingPathComponent("Contents/Frameworks/Sparkle.framework"),
            app.appendingPathComponent("Contents/Helpers"),
            app.appendingPathComponent("Contents/PlugIns"),
            app.appendingPathComponent("Contents/Resources/manifests"),
            app.appendingPathComponent("Contents/Resources/runtime/dist/server"),
        ]
        for dir in dirs {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        }
        // Normalize parent bundle dirs to 0755 so no group/world write bits exist.
        for parent in [
            app,
            app.appendingPathComponent("Contents"),
            app.appendingPathComponent("Contents/Frameworks"),
            app.appendingPathComponent("Contents/Frameworks/Sparkle.framework"),
            app.appendingPathComponent("Contents/Resources"),
            app.appendingPathComponent("Contents/Resources/runtime"),
            app.appendingPathComponent("Contents/Resources/runtime/dist"),
            app.appendingPathComponent("Contents/Resources/runtime/dist/server"),
        ] {
            _ = chmod(parent.path, mode_t(0o755))
        }

        let executables = [
            app.appendingPathComponent("Contents/MacOS/ComputerHistoryHost"),
            app.appendingPathComponent("Contents/Helpers/node"),
            app.appendingPathComponent("Contents/Helpers/computer-history-collector"),
            app.appendingPathComponent("Contents/Helpers/computer-history-key-store"),
        ]
        for exe in executables {
            try Data("#!/bin/sh\n".utf8).write(to: exe)
            XCTAssertEqual(chmod(exe.path, mode_t(0o755)), 0)
        }

        let files = [
            app.appendingPathComponent("Contents/PlugIns/computer-history-storage-lock.node"),
            app.appendingPathComponent("Contents/Resources/manifests/manifest.json"),
            app.appendingPathComponent("Contents/Resources/manifests/storage-lock.manifest.json"),
            app.appendingPathComponent("Contents/Resources/runtime/dist/server/cli.js"),
        ]
        for file in files {
            try Data("synthetic".utf8).write(to: file)
            XCTAssertEqual(chmod(file.path, mode_t(0o644)), 0)
        }

        return app
    }

    func testLaunchOptionsParsingIgnoresPsnAndRejectsInvalidPorts() throws {
        let opts = try HostLaunchOptions.parse(
            arguments: [
                "/Applications/ComputerHistoryHost.app/Contents/MacOS/ComputerHistoryHost",
                "-psn_0_123456",
                "--launched-by-agent",
                "--port", "43199",
                "--data-dir", "/tmp/ch-custom-data",
                "--debug-trace",
            ],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        XCTAssertEqual(opts.port, 43199)
        XCTAssertEqual(opts.dataDir, "/tmp/ch-custom-data")
        XCTAssertTrue(opts.debugTrace)
        XCTAssertTrue(opts.launchedByAgent)
        XCTAssertEqual(opts.mode, .runApp)

        let printLayout = try HostLaunchOptions.parse(
            arguments: ["host", "--print-layout"],
            environment: ["COMPUTER_HISTORY_DATA_DIR": "/tmp/ch-env-data"],
            homeDirectory: "/Users/synthetic"
        )
        XCTAssertEqual(printLayout.port, HostLaunchOptions.defaultPort)
        XCTAssertEqual(printLayout.dataDir, "/tmp/ch-env-data")
        XCTAssertFalse(printLayout.launchedByAgent)
        XCTAssertEqual(printLayout.mode, .printLayout)

        let render = try HostLaunchOptions.parse(
            arguments: ["host", "--render-iconset", "/tmp/icon.svg", "/tmp/AppIcon.iconset"],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        XCTAssertEqual(render.mode, .renderIconset(svgPath: "/tmp/icon.svg", outputDir: "/tmp/AppIcon.iconset"))

        for badPort in ["0", "65536", "70000", "abc", "-1"] {
            XCTAssertThrowsError(
                try HostLaunchOptions.parse(arguments: ["host", "--port", badPort], environment: [:], homeDirectory: "/Users/synthetic"),
                "Must reject port \(badPort)"
            )
        }

        XCTAssertThrowsError(
            try HostLaunchOptions.parse(arguments: ["host", "--unknown-flag"], environment: [:], homeDirectory: "/Users/synthetic")
        )
    }

    func testResolveAndVerifyAcceptsValidBundleAndRejectsUnsafeMutations() throws {
        let root = try makeTempDir()
        let app = try buildSyntheticBundle(in: root)
        let hostExe = app.appendingPathComponent("Contents/MacOS/ComputerHistoryHost").path

        let paths = try HostBundlePaths.resolveAndVerify(executablePath: hostExe)
        XCTAssertEqual(paths.bundleRoot, app.path)
        XCTAssertEqual(paths.frameworksDir, app.appendingPathComponent("Contents/Frameworks").path)
        XCTAssertEqual(paths.sparkleFrameworkPath, app.appendingPathComponent("Contents/Frameworks/Sparkle.framework").path)
        XCTAssertEqual(paths.nodeExecutablePath, app.appendingPathComponent("Contents/Helpers/node").path)
        XCTAssertEqual(paths.nativeBinDir, app.appendingPathComponent("Contents/Helpers").path)
        XCTAssertEqual(paths.nativeManifestDir, app.appendingPathComponent("Contents/Resources/manifests").path)
        XCTAssertEqual(paths.storageLockPath, app.appendingPathComponent("Contents/PlugIns/computer-history-storage-lock.node").path)
        XCTAssertEqual(paths.cliScriptPath, app.appendingPathComponent("Contents/Resources/runtime/dist/server/cli.js").path)

        // Child environment sets all COMPUTER_HISTORY_* vars (including bundle version & default channel) and strips ambient secrets.
        let childEnv = HostBundlePaths.childEnvironment(
            parentEnv: [
                "HOME": "/Users/synthetic",
                "TMPDIR": "/tmp",
                "AWS_SECRET_ACCESS_KEY": "must-not-leak",
                "OPENAI_API_KEY": "must-not-leak",
            ],
            paths: paths,
            dataDir: "/tmp/ch-data",
            infoDictionary: [
                "CHDefaultUpdateChannel": "canary",
                "CFBundleShortVersionString": "0.9.1-canary.2",
                "CFBundleVersion": "0.9.1.2",
            ]
        )
        XCTAssertEqual(childEnv["HOME"], "/Users/synthetic")
        XCTAssertEqual(childEnv["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_DATA_DIR"], "/tmp/ch-data")
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_NATIVE_BIN_DIR"], paths.nativeBinDir)
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_NATIVE_MANIFEST_DIR"], paths.nativeManifestDir)
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_STORAGE_LOCK_PATH"], paths.storageLockPath)
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_STORAGE_LOCK_MANIFEST_PATH"], paths.storageLockManifestPath)
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_PARENT_LIFELINE"], "1")
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL"], "canary")
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_APP_SHORT_VERSION"], "0.9.1-canary.2")
        XCTAssertEqual(childEnv["COMPUTER_HISTORY_APP_BUILD_VERSION"], "0.9.1.2")
        XCTAssertNil(childEnv["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(childEnv["OPENAI_API_KEY"])

        // Invalid or absent CHDefaultUpdateChannel falls back to "stable"; blank versions are omitted.
        let fallbackEnv = HostBundlePaths.childEnvironment(
            parentEnv: [:],
            paths: paths,
            dataDir: "/tmp/ch-data",
            infoDictionary: [
                "CHDefaultUpdateChannel": "beta",
                "CFBundleShortVersionString": "   ",
                "CFBundleVersion": "",
            ]
        )
        XCTAssertEqual(fallbackEnv["COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL"], "stable")
        XCTAssertNil(fallbackEnv["COMPUTER_HISTORY_APP_SHORT_VERSION"])
        XCTAssertNil(fallbackEnv["COMPUTER_HISTORY_APP_BUILD_VERSION"])

        // World-writable storage-lock.node is rejected.
        let lockAddon = app.appendingPathComponent("Contents/PlugIns/computer-history-storage-lock.node")
        XCTAssertEqual(chmod(lockAddon.path, mode_t(0o666)), 0)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        XCTAssertEqual(chmod(lockAddon.path, mode_t(0o644)), 0)

        // Symlinked node binary is rejected.
        let nodePath = app.appendingPathComponent("Contents/Helpers/node")
        let externalNode = root.appendingPathComponent("external-node")
        try Data("#!/bin/sh\n".utf8).write(to: externalNode)
        XCTAssertEqual(chmod(externalNode.path, mode_t(0o755)), 0)
        try FileManager.default.removeItem(at: nodePath)
        try FileManager.default.createSymbolicLink(at: nodePath, withDestinationURL: externalNode)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        try FileManager.default.removeItem(at: nodePath)
        try Data("#!/bin/sh\n".utf8).write(to: nodePath)
        XCTAssertEqual(chmod(nodePath.path, mode_t(0o755)), 0)

        // Symlinked intermediate dist/server directory is rejected.
        let serverDir = app.appendingPathComponent("Contents/Resources/runtime/dist/server")
        let movedServerDir = root.appendingPathComponent("moved-server-dir")
        try FileManager.default.moveItem(at: serverDir, to: movedServerDir)
        try FileManager.default.createSymbolicLink(at: serverDir, withDestinationURL: movedServerDir)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        try FileManager.default.removeItem(at: serverDir)
        try FileManager.default.moveItem(at: movedServerDir, to: serverDir)

        // Symlinked Frameworks directory is rejected.
        let frameworksDir = app.appendingPathComponent("Contents/Frameworks")
        let movedFrameworks = root.appendingPathComponent("moved-frameworks")
        try FileManager.default.moveItem(at: frameworksDir, to: movedFrameworks)
        try FileManager.default.createSymbolicLink(at: frameworksDir, withDestinationURL: movedFrameworks)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        try FileManager.default.removeItem(at: frameworksDir)
        try FileManager.default.moveItem(at: movedFrameworks, to: frameworksDir)

        // Symlinked or missing Sparkle.framework is rejected.
        let sparkleDir = frameworksDir.appendingPathComponent("Sparkle.framework")
        let movedSparkle = root.appendingPathComponent("moved-sparkle-framework")
        try FileManager.default.moveItem(at: sparkleDir, to: movedSparkle)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        try FileManager.default.createSymbolicLink(at: sparkleDir, withDestinationURL: movedSparkle)
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
        try FileManager.default.removeItem(at: sparkleDir)
        try FileManager.default.moveItem(at: movedSparkle, to: sparkleDir)

        // Missing manifest.json is rejected.
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Resources/manifests/manifest.json"))
        XCTAssertThrowsError(try HostBundlePaths.resolveAndVerify(executablePath: hostExe))
    }

    func testHydratingInstalledAgentDefaultsRespectsExplicitCliAndEnvOverrides() throws {
        let installed = InstalledLaunchAgentOptions(
            port: 43195,
            dataDir: "/Users/synthetic/custom-agent-data",
            debugTrace: true
        )

        // Finder / Sparkle LaunchServices relaunch with no CLI flags inherits all agent plist settings.
        let bare = try HostLaunchOptions.parse(
            arguments: ["host", "-psn_0_999"],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        let hydrated = bare.hydratingInstalledAgentDefaults(installed)
        XCTAssertEqual(hydrated.port, 43195)
        XCTAssertEqual(hydrated.dataDir, "/Users/synthetic/custom-agent-data")
        XCTAssertTrue(hydrated.debugTrace)

        // Isolated explicit --data-dir / env targeting a different directory must NOT inherit
        // the production LaunchAgent port or debugTrace flag (prevents EADDRINUSE collisions).
        let isolated = try HostLaunchOptions.parse(
            arguments: ["host", "--data-dir", "/tmp/isolated-data"],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        let hydratedIsolated = isolated.hydratingInstalledAgentDefaults(installed)
        XCTAssertEqual(hydratedIsolated.port, HostLaunchOptions.defaultPort)
        XCTAssertEqual(hydratedIsolated.dataDir, "/tmp/isolated-data")
        XCTAssertFalse(hydratedIsolated.debugTrace)

        // Explicit --port matching the installed dataDir still overrides port while keeping debugTrace.
        let sameDirExplicitPort = try HostLaunchOptions.parse(
            arguments: ["host", "--port", "43201", "--data-dir", "/Users/synthetic/custom-agent-data"],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        let hydratedSameDir = sameDirExplicitPort.hydratingInstalledAgentDefaults(installed)
        XCTAssertEqual(hydratedSameDir.port, 43201)
        XCTAssertEqual(hydratedSameDir.dataDir, "/Users/synthetic/custom-agent-data")
        XCTAssertTrue(hydratedSameDir.debugTrace)

        // --launched-by-agent uses its exact passed arguments without re-hydrating.
        let agentLaunched = try HostLaunchOptions.parse(
            arguments: ["host", "--launched-by-agent"],
            environment: [:],
            homeDirectory: "/Users/synthetic"
        )
        XCTAssertEqual(agentLaunched.hydratingInstalledAgentDefaults(installed).port, HostLaunchOptions.defaultPort)
    }
}
