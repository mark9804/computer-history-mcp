import Darwin
import Foundation
import XCTest
@testable import HostCore

final class SingleInstanceLockTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-host-lock-test-\(UUID().uuidString)")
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

    func testAcquireReportsAlreadyRunningOnContentionAndPreservesSentinelAfterRelease() throws {
        let dir = try makeTempDir()
        let first = try SingleInstanceLock.acquire(dataDir: dir.path, port: 43188)
        guard case .acquired(let lock) = first else {
            return XCTFail("Expected first lock acquisition to succeed")
        }

        // Second acquire in same or competing holder sees EWOULDBLOCK and returns existing port.
        let second = try SingleInstanceLock.acquire(dataDir: dir.path, port: 43180)
        guard case .alreadyRunning(let existingPort) = second else {
            return XCTFail("Expected second acquisition to report alreadyRunning")
        }
        XCTAssertEqual(existingPort, 43188)

        // Release does NOT unlink the sentinel file and allows immediate re-acquisition.
        lock.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.lockFilePath))

        let third = try SingleInstanceLock.acquire(dataDir: dir.path, port: 43190)
        guard case .acquired(let reacquired) = third else {
            return XCTFail("Expected re-acquisition after release to succeed")
        }
        reacquired.release()
    }

    func testSymlinkLockFileIsRejected() throws {
        let dir = try makeTempDir()
        let decoy = dir.appendingPathComponent("decoy")
        try Data("decoy".utf8).write(to: decoy)
        let lockPath = dir.appendingPathComponent(SingleInstanceLock.lockFilename)
        try FileManager.default.createSymbolicLink(at: lockPath, withDestinationURL: decoy)

        XCTAssertThrowsError(try SingleInstanceLock.acquire(dataDir: dir.path, port: 43180)) { error in
            guard case SingleInstanceLockError.unsafeLockFile = error else {
                return XCTFail("Expected unsafeLockFile, got \(error)")
            }
        }
    }
}
