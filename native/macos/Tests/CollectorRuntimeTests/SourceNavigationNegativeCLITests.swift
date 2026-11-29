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
        XCTAssertEqual(parsed?.count, 5, file: file, line: line)
        XCTAssertEqual(parsed?["version"] as? Int, 1, file: file, line: line)
        XCTAssertEqual(parsed?["outcome"] as? String, "refused", file: file, line: line)
        XCTAssertEqual(parsed?["reason"] as? String, reason, file: file, line: line)
        XCTAssertEqual(parsed?["captured"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(parsed?["launched"] as? Bool, false, file: file, line: line)
    }

    private func setNonBlocking(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private func writeAllNoSigpipe(fd: Int32, bytes: [UInt8]) -> Bool {
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return false }
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    /// Concurrently drains non-blocking stdout/stderr pipes with `poll(2)` while
    /// waiting for `pid` under a single monotonic deadline; kills and reaps on timeout.
    private func drainAndWait(
        pid: pid_t,
        stdoutFd: Int32?,
        stderrFd: Int32?,
        timeoutMs: Int64 = 6_000
    ) -> (status: Int32, stdout: Data, stderr: Data)? {
        guard pid > 0 else { return nil }
        if let outFd = stdoutFd, !setNonBlocking(outFd) { return nil }
        if let errFd = stderrFd, !setNonBlocking(errFd) { return nil }

        let clock = SystemCollectorClock()
        let deadlineMs = clock.monotonicMs + timeoutMs
        var stdout = Data()
        var stderr = Data()
        var outOpen = stdoutFd != nil
        var errOpen = stderrFd != nil
        var exited = false
        var status: Int32 = 0
        var buffer = [UInt8](repeating: 0, count: 4096)

        func drain(_ fd: Int32, into data: inout Data) -> Bool {
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    data.append(contentsOf: buffer.prefix(count))
                } else if count == 0 {
                    return false // EOF
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return true // still open
                } else {
                    return false
                }
            }
        }

        while clock.monotonicMs < deadlineMs {
            if !exited {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    exited = true
                } else if waited < 0 && errno != EINTR {
                    break
                }
            }

            if exited && !outOpen && !errOpen {
                return (status, stdout, stderr)
            }

            var pollfds: [pollfd] = []
            if outOpen, let outFd = stdoutFd {
                pollfds.append(pollfd(fd: outFd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0))
            }
            if errOpen, let errFd = stderrFd {
                pollfds.append(pollfd(fd: errFd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0))
            }

            if !pollfds.isEmpty {
                let remaining = max(1, min(25, deadlineMs - clock.monotonicMs))
                let ready = pollfds.withUnsafeMutableBufferPointer { buf in
                    Darwin.poll(buf.baseAddress, nfds_t(buf.count), Int32(remaining))
                }
                if ready > 0 {
                    for entry in pollfds where entry.revents != 0 {
                        if let outFd = stdoutFd, entry.fd == outFd {
                            outOpen = drain(outFd, into: &stdout)
                        } else if let errFd = stderrFd, entry.fd == errFd {
                            errOpen = drain(errFd, into: &stderr)
                        }
                    }
                }
            } else if !exited {
                usleep(5_000)
            }
        }

        // Timed out: terminate the child and reap with EINTR safety.
        if !exited {
            _ = kill(pid, SIGKILL)
            while true {
                let waited = waitpid(pid, &status, 0)
                if waited == pid || (waited < 0 && errno != EINTR) { break }
            }
        }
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
        defer {
            for fd in outPipe + errPipe where fd >= 0 { close(fd) }
        }
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return XCTFail("pipe() failed with errno \(errno)")
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            return XCTFail("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Omitting STDIN_FILENO under POSIX_SPAWN_CLOEXEC_DEFAULT guarantees fd 0 is closed in the child.
        guard posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO) == 0 else {
            return XCTFail("posix_spawn_file_actions_adddup2 failed")
        }

        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else {
            return XCTFail("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            return XCTFail("posix_spawnattr_setflags failed")
        }

        var cargs = [strdup(executable), strdup("--navigate-source"), nil]
        var cenv = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            for ptr in cargs + cenv { if let ptr { free(ptr) } }
        }

        var childPid: pid_t = 0
        let spawnStatus = posix_spawn(&childPid, executable, &actions, &attrs, &cargs, &cenv)
        guard spawnStatus == 0, childPid > 0 else {
            return XCTFail("posix_spawn failed: \(spawnStatus)")
        }
        close(outPipe[1]); outPipe[1] = -1
        close(errPipe[1]); errPipe[1] = -1

        let outcome = try XCTUnwrap(
            drainAndWait(pid: childPid, stdoutFd: outPipe[0], stderrFd: errPipe[0]),
            "collector timed out on closed stdin"
        )
        XCTAssertEqual(decodedExitCode(outcome.status), 74)
        XCTAssertTrue(outcome.stderr.isEmpty, "unexpected stderr: \(String(decoding: outcome.stderr, as: UTF8.self))")
        try assertRefusalReceipt(outcome.stdout, reason: "input-unavailable")
    }

    func testNavigateSourceFullNonBlockingStdoutPipeExits74Promptly() throws {
        let executable = try collectorExecutableURL().path
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        defer {
            for fd in inPipe + outPipe + errPipe where fd >= 0 { close(fd) }
        }
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return XCTFail("pipe() failed with errno \(errno)")
        }
        guard setNonBlocking(outPipe[1]), fcntl(outPipe[1], F_SETNOSIGPIPE, 1) == 0 else {
            return XCTFail("fcntl on outPipe[1] failed with errno \(errno)")
        }

        // Fill the kernel pipe buffer to the exact last byte while holding outPipe[0] unread.
        let bigChunk = [UInt8](repeating: 0x78, count: 4096)
        let oneByte: [UInt8] = [0x78]
        for chunk in [bigChunk, oneByte] {
            while true {
                let written = chunk.withUnsafeBytes { Darwin.write(outPipe[1], $0.baseAddress, $0.count) }
                if written > 0 { continue }
                if written < 0 && errno == EINTR { continue }
                guard errno == EAGAIN || errno == EWOULDBLOCK else {
                    return XCTFail("unexpected errno filling pipe: \(errno)")
                }
                break
            }
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            return XCTFail("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO) == 0 else {
            return XCTFail("posix_spawn_file_actions_adddup2 failed")
        }

        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else {
            return XCTFail("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            return XCTFail("posix_spawnattr_setflags failed")
        }

        var cargs = [strdup(executable), strdup("--navigate-source"), nil]
        var cenv = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            for ptr in cargs + cenv { if let ptr { free(ptr) } }
        }

        let started = SystemCollectorClock().monotonicMs
        var childPid: pid_t = 0
        let spawnStatus = posix_spawn(&childPid, executable, &actions, &attrs, &cargs, &cenv)
        guard spawnStatus == 0, childPid > 0 else {
            return XCTFail("posix_spawn failed: \(spawnStatus)")
        }
        close(inPipe[0]); inPipe[0] = -1
        close(outPipe[1]); outPipe[1] = -1
        close(errPipe[1]); errPipe[1] = -1

        guard writeAllNoSigpipe(fd: inPipe[1], bytes: Array("{}".utf8)) else {
            _ = kill(childPid, SIGKILL)
            _ = drainAndWait(pid: childPid, stdoutFd: nil, stderrFd: errPipe[0], timeoutMs: 2_000)
            return XCTFail("failed to write request payload to child stdin")
        }
        close(inPipe[1]); inPipe[1] = -1

        // Deliberately leave outPipe[0] unread so stdout remains completely full.
        let outcome = try XCTUnwrap(
            drainAndWait(pid: childPid, stdoutFd: nil, stderrFd: errPipe[0]),
            "collector hung on full stdout pipe"
        )
        let elapsedMs = SystemCollectorClock().monotonicMs - started
        XCTAssertEqual(decodedExitCode(outcome.status), 74)
        XCTAssertTrue(outcome.stderr.isEmpty, "unexpected stderr: \(String(decoding: outcome.stderr, as: UTF8.self))")
        XCTAssertLessThan(elapsedMs, 3_000, "blocked stdout did not stop promptly (\(elapsedMs)ms)")
    }
}
