import Darwin
import Foundation
import XCTest
@testable import HostCore

final class AdminTokenReaderTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-admin-token-test-\(UUID().uuidString)")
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

    func testReadsValidPrivateTokenAndBuildsControlPanelURL() throws {
        let dir = try makeTempDir()
        let token = String(repeating: "a1b2c3d4", count: 8) // 64 hex chars matching AuthStore
        let tokenURL = dir.appendingPathComponent(AdminTokenReader.tokenFilename)
        try Data("\(token)\n".utf8).write(to: tokenURL)
        XCTAssertEqual(chmod(tokenURL.path, mode_t(0o600)), 0)

        let read = AdminTokenReader.readToken(dataDir: dir.path)
        XCTAssertEqual(read, token)
        XCTAssertEqual(
            AdminTokenReader.controlPanelURL(port: 43180, adminToken: read).absoluteString,
            "http://127.0.0.1:43180/#token=\(token)"
        )
        XCTAssertEqual(
            AdminTokenReader.controlPanelURL(port: 43180, adminToken: nil).absoluteString,
            "http://127.0.0.1:43180/"
        )
    }

    func testRejectsWorldReadableSymlinkAndMalformedTokens() throws {
        let dir = try makeTempDir()
        let token = String(repeating: "f0e1d2c3", count: 8)
        let tokenURL = dir.appendingPathComponent(AdminTokenReader.tokenFilename)
        try Data(token.utf8).write(to: tokenURL)

        // 0644 must be rejected.
        XCTAssertEqual(chmod(tokenURL.path, mode_t(0o644)), 0)
        XCTAssertNil(AdminTokenReader.readToken(dataDir: dir.path))

        // Malformed URL-injection characters must be rejected even at 0600.
        try Data("abcd1234567890ef&evil=1".utf8).write(to: tokenURL)
        XCTAssertEqual(chmod(tokenURL.path, mode_t(0o600)), 0)
        XCTAssertNil(AdminTokenReader.readToken(dataDir: dir.path))

        // Symlinked admin.token must be rejected.
        let target = dir.appendingPathComponent("real-token")
        try Data(token.utf8).write(to: target)
        XCTAssertEqual(chmod(target.path, mode_t(0o600)), 0)
        try FileManager.default.removeItem(at: tokenURL)
        try FileManager.default.createSymbolicLink(at: tokenURL, withDestinationURL: target)
        XCTAssertNil(AdminTokenReader.readToken(dataDir: dir.path))
    }
}
