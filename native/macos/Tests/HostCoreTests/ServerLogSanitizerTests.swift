import Darwin
import Foundation
import XCTest
@testable import HostCore

final class ServerLogSanitizerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-log-writer-test-\(UUID().uuidString)")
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

    func testSanitizerRedactsTokenFragmentsAndBearerHeaders() {
        let input = """
        computer-history-mcp v0.2.0 listening on http://127.0.0.1:43180
        Web UI: http://127.0.0.1:43180/#token=abcdef0123456789_secret-xyz
        Authorization: Bearer cah_client_secret.token+123==
        Normal line stays untouched.
        """
        let output = ServerLogSanitizer.sanitize(input)
        XCTAssertFalse(output.contains("abcdef0123456789_secret-xyz"))
        XCTAssertFalse(output.contains("cah_client_secret.token+123=="))
        XCTAssertTrue(output.contains("Web UI: http://127.0.0.1:43180/#token=[REDACTED]"))
        XCTAssertTrue(output.contains("Authorization: Bearer [REDACTED]"))
        XCTAssertTrue(output.contains("Normal line stays untouched."))
    }

    func testBoundedLogWriterRotatesWithPrivatePermissions() throws {
        let dir = try makeTempDir()
        let writer = BoundedLogWriter(dataDir: dir.path, maxBytes: 1024)
        let chunk = String(repeating: "x", count: 600) + " #token=secret1234567890\n"

        writer.append(rawText: chunk)
        writer.append(rawText: chunk)

        let active = try String(contentsOfFile: writer.logPath, encoding: .utf8)
        let rotated = try String(contentsOfFile: writer.rotatedPath, encoding: .utf8)
        XCTAssertFalse(active.contains("secret1234567890"))
        XCTAssertFalse(rotated.contains("secret1234567890"))
        XCTAssertTrue(active.contains("#token=[REDACTED]"))
        XCTAssertTrue(rotated.contains("#token=[REDACTED]"))

        var activeStat = stat()
        var rotatedStat = stat()
        XCTAssertEqual(lstat(writer.logPath, &activeStat), 0)
        XCTAssertEqual(lstat(writer.rotatedPath, &rotatedStat), 0)
        XCTAssertEqual(activeStat.st_mode & 0o777, mode_t(0o600))
        XCTAssertEqual(rotatedStat.st_mode & 0o777, mode_t(0o600))
    }

    func testLineBufferedAccumulatorPreventsSplitChunkSecretLeakAndUTF8Truncation() {
        var acc = LineBufferedLogAccumulator(maxLineBytes: 256)
        // Token split across two arbitrary pipe read chunks.
        let part1 = Data("Web UI: http://127.0.0.1:43180/#tok".utf8)
        let part2 = Data("en=top_secret_9876543210\nAuthorization: Bea".utf8)
        let part3 = Data("rer cah_split_secret_value".utf8)

        XCTAssertEqual(acc.append(part1), [])
        let flushed1 = acc.append(part2)
        XCTAssertEqual(flushed1.count, 1)
        let sanitized1 = ServerLogSanitizer.sanitize(flushed1[0])
        XCTAssertEqual(sanitized1, "Web UI: http://127.0.0.1:43180/#token=[REDACTED]\n")
        XCTAssertFalse(sanitized1.contains("top_secret_9876543210"))

        XCTAssertEqual(acc.append(part3), [])
        let trailing = acc.flushRemaining()
        XCTAssertNotNil(trailing)
        let sanitized2 = ServerLogSanitizer.sanitize(trailing!)
        XCTAssertEqual(sanitized2, "Authorization: Bearer [REDACTED]")
        XCTAssertFalse(sanitized2.contains("cah_split_secret_value"))

        // Multi-byte UTF-8 sequence split across chunk boundary stays intact.
        let utf8Bytes = Array("状态同步完成\n".utf8)
        let mid = 4 // Splits inside a 3-byte UTF-8 character.
        XCTAssertEqual(acc.append(Data(utf8Bytes[0..<mid])), [])
        let utf8Lines = acc.append(Data(utf8Bytes[mid..<utf8Bytes.count]))
        XCTAssertEqual(utf8Lines, ["状态同步完成\n"])

        // Long newline-less multi-byte UTF-8 output exceeding maxLineBytes must split cleanly without replacement chars.
        var longAcc = LineBufferedLogAccumulator(maxLineBytes: 128)
        let longText = String(repeating: "日志", count: 40) // 40 * 6 = 240 UTF-8 bytes
        let chunks = longAcc.append(Data(longText.utf8))
        var reassembled = chunks.joined()
        if let tail = longAcc.flushRemaining() {
            reassembled += tail
        }
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertEqual(reassembled, longText)
        XCTAssertFalse(reassembled.contains("\u{FFFD}"))
    }
}
