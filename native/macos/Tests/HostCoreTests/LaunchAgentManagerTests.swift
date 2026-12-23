import Darwin
import Foundation
import XCTest
@testable import HostCore

private final class RecordedLaunchctlCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []

    func record(_ args: [String]) {
        lock.lock()
        calls.append(args)
        lock.unlock()
    }

    func snapshot() -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

final class LaunchAgentManagerTests: XCTestCase {
    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-launch-agent-test-\(UUID().uuidString)")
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

    func testEnableWritesCanonicalPlistPreservesDirPermissionsAndDisableUnlinksWithoutBootout() throws {
        let home = try makeTempHome()
        let library = home.appendingPathComponent("Library")
        let launchAgents = library.appendingPathComponent("LaunchAgents")
        try FileManager.default.createDirectory(
            at: launchAgents,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        XCTAssertEqual(chmod(library.path, mode_t(0o700)), 0)
        XCTAssertEqual(chmod(launchAgents.path, mode_t(0o700)), 0)

        let recorded = RecordedLaunchctlCalls()
        let uid = geteuid()
        let manager = LaunchAgentManager(
            homeDirectory: home.path,
            uid: uid,
            launchctlRunner: { args in
                recorded.record(args)
                return 0
            }
        )

        let hostExe = "/Applications/ComputerHistoryHost.app/Contents/MacOS/ComputerHistoryHost"
        let options = HostLaunchOptions(
            port: 43188,
            dataDir: home.appendingPathComponent("data & logs").path,
            debugTrace: true,
            launchedByAgent: false,
            mode: .runApp
        )

        XCTAssertFalse(manager.isEnabled(expectedHostExecutablePath: hostExe))

        try manager.setEnabled(true, hostExecutablePath: hostExe, options: options)
        XCTAssertTrue(manager.isEnabled(expectedHostExecutablePath: hostExe))
        XCTAssertFalse(manager.isEnabled(expectedHostExecutablePath: "/Other/ComputerHistoryHost.app/Contents/MacOS/ComputerHistoryHost"))

        // Existing 0700 LaunchAgents dir mode must be preserved; plist must be 0644.
        var dirStat = stat()
        XCTAssertEqual(lstat(launchAgents.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, mode_t(0o700))

        var plistStat = stat()
        XCTAssertEqual(lstat(manager.plistPath, &plistStat), 0)
        XCTAssertEqual(plistStat.st_mode & 0o777, mode_t(0o644))

        // Verify canonical plist dictionary values via PropertyListSerialization.
        let data = try Data(contentsOf: URL(fileURLWithPath: manager.plistPath))
        let rawObj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try XCTUnwrap(rawObj as? [String: Any])
        XCTAssertEqual(dict["Label"] as? String, LaunchAgentManager.agentLabel)
        XCTAssertEqual(dict["AssociatedBundleIdentifiers"] as? [String], [LaunchAgentManager.agentLabel])
        XCTAssertEqual(
            dict["ProgramArguments"] as? [String],
            [
                hostExe,
                "--launched-by-agent",
                "--port", "43188",
                "--data-dir", options.dataDir,
                "--debug-trace",
            ]
        )
        XCTAssertEqual(dict["RunAtLoad"] as? Bool, true)
        let keepAlive = try XCTUnwrap(dict["KeepAlive"] as? [String: Any])
        XCTAssertEqual(keepAlive["SuccessfulExit"] as? Bool, false)
        XCTAssertEqual(dict["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(dict["ProcessType"] as? String, "Interactive")
        XCTAssertEqual(dict["ThrottleInterval"] as? Int, 10)

        // Enable clears disabled state via launchctl enable; disable never invokes bootout.
        XCTAssertEqual(recorded.snapshot(), [["enable", "gui/\(uid)/\(LaunchAgentManager.agentLabel)"]])

        try manager.setEnabled(false, hostExecutablePath: hostExe, options: options)
        XCTAssertFalse(manager.isEnabled(expectedHostExecutablePath: hostExe))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.plistPath))
        XCTAssertEqual(recorded.snapshot().count, 1)

        // Second disable is a clean no-op.
        try manager.setEnabled(false, hostExecutablePath: hostExe, options: options)
    }

    func testRejectsSymlinkedLaunchAgentsDirectoryAndPlist() throws {
        let home = try makeTempHome()
        let library = home.appendingPathComponent("Library")
        try FileManager.default.createDirectory(
            at: library,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let decoyDir = home.appendingPathComponent("decoy-dir")
        try FileManager.default.createDirectory(
            at: decoyDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let symlinkAgents = library.appendingPathComponent("LaunchAgents")
        try FileManager.default.createSymbolicLink(at: symlinkAgents, withDestinationURL: decoyDir)

        let manager = LaunchAgentManager(homeDirectory: home.path, uid: geteuid(), launchctlRunner: { _ in 0 })
        let options = HostLaunchOptions(port: 43180, dataDir: home.path, debugTrace: false, mode: .runApp)
        let hostExe = "/Applications/ComputerHistoryHost.app/Contents/MacOS/ComputerHistoryHost"

        XCTAssertThrowsError(try manager.setEnabled(true, hostExecutablePath: hostExe, options: options)) { error in
            guard case LaunchAgentError.unsafePath = error else {
                return XCTFail("Expected unsafePath, got \(error)")
            }
        }
        XCTAssertFalse(manager.isEnabled(expectedHostExecutablePath: hostExe))

        // Replace with real directory, then place a symlink at the plist path.
        try FileManager.default.removeItem(at: symlinkAgents)
        try FileManager.default.createDirectory(
            at: symlinkAgents,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let decoyPlist = home.appendingPathComponent("decoy.plist")
        try Data("decoy".utf8).write(to: decoyPlist)
        try FileManager.default.createSymbolicLink(
            at: URL(fileURLWithPath: manager.plistPath),
            withDestinationURL: decoyPlist
        )

        XCTAssertThrowsError(try manager.setEnabled(true, hostExecutablePath: hostExe, options: options)) { error in
            guard case LaunchAgentError.unsafePath = error else {
                return XCTFail("Expected unsafePath, got \(error)")
            }
        }
        XCTAssertThrowsError(try manager.setEnabled(false, hostExecutablePath: hostExe, options: options)) { error in
            guard case LaunchAgentError.unsafePath = error else {
                return XCTFail("Expected unsafePath, got \(error)")
            }
        }
    }
}
