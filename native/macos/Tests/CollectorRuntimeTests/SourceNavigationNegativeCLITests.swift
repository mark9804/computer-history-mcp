import Darwin
import Foundation
import XCTest
@testable import CollectorCore

/// Low-level POSIX FD negative CLI tests for `--navigate-source` that require
/// raw `pipe(2)`, `O_NONBLOCK`, and `POSIX_SPAWN_CLOEXEC_DEFAULT` without any shell.
final class SourceNavigationNegativeCLITests: XCTestCase {
    private func collectorExecutableURL() throws -> URL {
        // `swift test` builds `computer-history-collector` alongside the test bundle.
        var directory = Bundle(for: SourceNavigationNegativeCLITests.self).bundleURL
        for _ in 0..<6 {
            let candidate = directory.appendingPathComponent("computer-history-collector")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            directory.deleteLastPathComponent()
        }
        return try XCTUnwrap(nil, "computer-history-collector must be built alongside CollectorRuntimeTests")
    }

    private func assertRefusalReceipt(_ output: Data, reason: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertLessThanOrEqual(output.count, 1024, file: file, line: line)
        XCTAssertEqual(output.last, 10, file: file, line: line)
        XCTAssertEqual(output.filter { $0 == 10 }.count, 1, file: file, line: line)
        let parsed = try JSONSerialization.jsonObject(with: output) as? [String: Any]
        XCTAssertEqual(parsed?["version"] as? Int, 1, file: file, line: line)
        XCTAssertEqual(parsed?["outcome"] as? String, "refused", file: file, line: line)
        XCTAssertEqual(parsed?["reason"] as? String, reason, file: file, line: line)
        XCTAssertEqual(parsed?["captured"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(parsed?["launched"] as? Bool, false, file: file, line: line)
    }

    private func readAll(fd: Int32) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                result.append(contentsOf: buffer.prefix(count))
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return result
    }

    private func waitForExit(pid: pid_t, timeoutSeconds: Double = 6.0) -> Int32? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var status: Int32 = 0
        while Date() < deadline {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { return status }
            if waited < 0 && errno != EINTR { return nil }
            usleep(5_000)
        }
        kill(pid, SIGKILL)
        _ = waitpid(pid, &status, 0)
        return nil
    }

    private func decodedExitCode(_ status: Int32) -> Int32? {
        guard (status & 0x7f) == 0 else { return nil }
        return (status >> 8) & 0xff
    }

    func testNavigateSourceClosedStdinExits74WithInputUnavailableReceipt() throws {
        let executable = try collectorExecutableURL().path
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&outPipe), 0)
        XCTAssertEqual(pipe(&errPipe), 0)
        defer {
            for fd in outPipe + errPipe where fd >= 0 { close(fd) }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Omitting STDIN_FILENO under POSIX_SPAWN_CLOEXEC_DEFAULT guarantees fd 0 is closed in the child.
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO), 0)
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO), 0)

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        XCTAssertEqual(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)), 0)

        var cargs = [strdup(executable), strdup("--navigate-source"), nil]
        var cenv = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            for ptr in cargs + cenv { if let ptr { free(ptr) } }
        }

        var childPid: pid_t = 0
        let spawnStatus = posix_spawn(&childPid, executable, &actions, &attrs, &cargs, &cenv)
        XCTAssertEqual(spawnStatus, 0, "posix_spawn failed: \(spawnStatus)")
        close(outPipe[1]); outPipe[1] = -1
        close(errPipe[1]); errPipe[1] = -1

        let stdout = readAll(fd: outPipe[0])
        let stderr = readAll(fd: errPipe[0])
        let rawStatus = try XCTUnwrap(waitForExit(pid: childPid), "collector timed out on closed stdin")
        XCTAssertEqual(decodedExitCode(rawStatus), 74)
        XCTAssertTrue(stderr.isEmpty, "unexpected stderr: \(String(decoding: stderr, as: UTF8.self))")
        try assertRefusalReceipt(stdout, reason: "input-unavailable")
    }

    func testNavigateSourceFullNonBlockingStdoutPipeExits74Promptly() throws {
        let executable = try collectorExecutableURL().path
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        XCTAssertEqual(pipe(&errPipe), 0)
        defer {
            for fd in inPipe + outPipe + errPipe where fd >= 0 { close(fd) }
        }

        let flags = fcntl(outPipe[1], F_GETFL)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertEqual(fcntl(outPipe[1], F_SETFL, flags | O_NONBLOCK), 0)

        // Fill the kernel pipe buffer to the exact last byte while holding outPipe[0] unread.
        let bigChunk = [UInt8](repeating: 0x78, count: 4096)
        let oneByte: [UInt8] = [0x78]
        for chunk in [bigChunk, oneByte] {
            while true {
                let written = chunk.withUnsafeBytes { Darwin.write(outPipe[1], $0.baseAddress, $0.count) }
                if written > 0 { continue }
                if written < 0 && errno == EINTR { continue }
                XCTAssertTrue(errno == EAGAIN || errno == EWOULDBLOCK, "unexpected errno filling pipe: \(errno)")
                break
            }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO), 0)
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO), 0)
        XCTAssertEqual(posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO), 0)

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        XCTAssertEqual(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)), 0)

        var cargs = [strdup(executable), strdup("--navigate-source"), nil]
        var cenv = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            for ptr in cargs + cenv { if let ptr { free(ptr) } }
        }

        let started = SystemCollectorClock().monotonicMs
        var childPid: pid_t = 0
        let spawnStatus = posix_spawn(&childPid, executable, &actions, &attrs, &cargs, &cenv)
        XCTAssertEqual(spawnStatus, 0, "posix_spawn failed: \(spawnStatus)")
        close(inPipe[0]); inPipe[0] = -1
        close(outPipe[1]); outPipe[1] = -1
        close(errPipe[1]); errPipe[1] = -1

        let payload: [UInt8] = Array("{}".utf8)
        let wrotePayload = payload.withUnsafeBytes { Darwin.write(inPipe[1], $0.baseAddress, $0.count) }
        XCTAssertEqual(wrotePayload, payload.count)
        close(inPipe[1]); inPipe[1] = -1

        let stderr = readAll(fd: errPipe[0])
        let rawStatus = try XCTUnwrap(waitForExit(pid: childPid), "collector hung on full stdout pipe")
        let elapsedMs = SystemCollectorClock().monotonicMs - started
        XCTAssertEqual(decodedExitCode(rawStatus), 74)
        XCTAssertTrue(stderr.isEmpty, "unexpected stderr: \(String(decoding: stderr, as: UTF8.self))")
        XCTAssertLessThan(elapsedMs, 3_000, "blocked stdout did not stop promptly (\(elapsedMs)ms)")
    }
}
