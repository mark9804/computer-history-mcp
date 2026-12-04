import Foundation
import Darwin
import CollectorCore
import HistoryContract

/// Isolated `SurfaceReadWorker` subprocess entrypoint (`--ax-worker --surface-worker yes`).
/// Runs with zero `CFRunLoop`, zero `CGEventTap`, zero `AXObserver`, and zero
/// `WorkerRetirement` handshake: parent kills it asynchronously on hard boundaries
/// or timeouts without ever interrupting `InputSessionWorker`.
func runSurfaceWorker(_ options: CLIOptions) -> Int32 {
    guard !options.fixture else { return 64 }
    guard let parent = options.parentPid, parent > 1, getppid() == parent else {
        CollectorDebugTrace.record("surface-parent-lost", stack: true)
        _exit(70)
    }
    guard let launchToken = ProcessInfo.processInfo.environment["COMPUTER_HISTORY_WORKER_TOKEN"],
          launchToken.count == 36,
          let anchorKeyHex = ProcessInfo.processInfo.environment["COMPUTER_HISTORY_ANCHOR_KEY"],
          AnchorTitleHMAC.isValidHexKey(anchorKeyHex) else {
        return 64
    }

    let clock = SystemCollectorClock()
    let watchdogQueue = DispatchQueue(label: "computer-history.surface-watchdog", qos: .userInitiated)
    let watchdogDeadline = WorkerDeadline(clock.monotonicMs + 5_500)

    let parentExitSource = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: watchdogQueue)
    parentExitSource.setEventHandler {
        CollectorDebugTrace.record("surface-parent-lost", stack: true)
        _exit(70)
    }
    parentExitSource.resume()
    if getppid() != parent { _exit(70) }

    let watchdogTimer = DispatchSource.makeTimerSource(queue: watchdogQueue)
    watchdogTimer.setEventHandler {
        if getppid() != parent { _exit(70) }
        if let expired = watchdogDeadline.onTimerFired(now: clock.monotonicMs) {
            CollectorDebugTrace.record("surface-watchdog", numbers: ["phase": expired.phase, "readRemainingMs": expired.remaining], stack: true)
            _exit(70)
        }
    }
    watchdogDeadline.attachRescheduler { [weak watchdogTimer] targetMs in
        guard let watchdogTimer else { return }
        let delayMs = max(1, targetMs - clock.monotonicMs)
        watchdogTimer.schedule(
            deadline: .now() + .milliseconds(Int(min(delayMs, Int64(Int32.max)))),
            repeating: .never,
            leeway: .milliseconds(5)
        )
    }
    watchdogTimer.resume()
    defer {
        parentExitSource.cancel()
        watchdogTimer.cancel()
    }

    let stdinFlags = fcntl(STDIN_FILENO, F_GETFL)
    if stdinFlags >= 0 { _ = fcntl(STDIN_FILENO, F_SETFL, stdinFlags | O_NONBLOCK) }
    let stdoutFlags = fcntl(STDOUT_FILENO, F_GETFL)
    if stdoutFlags >= 0 { _ = fcntl(STDOUT_FILENO, F_SETFL, stdoutFlags | O_NONBLOCK) }

    var readChunk = [UInt8](repeating: 0, count: 4096)
    var bytes = Data()
    var initial = true
    var policy: CapturePolicy?
    var epoch: Int64?
    var revision: Int64?
    var idleUntil = clock.monotonicMs + 5_000
    let session = SurfaceWorkerSession(anchorKeyHex: anchorKeyHex)

    func writeAll(_ payload: Data) -> Bool {
        var offset = 0
        var writable = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
        while offset < payload.count, getppid() == parent {
            let (written, err): (Int, Int32) = payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return (-1, EINVAL) }
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), payload.count - offset)
                return (n, errno)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && err == EINTR {
                continue
            } else if written < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                _ = Darwin.poll(&writable, 1, 10)
            } else {
                return false
            }
        }
        return offset == payload.count
    }

    while getppid() == parent, clock.monotonicMs < idleUntil {
        watchdogDeadline.beginIdle(clock.monotonicMs + 5_500)
        var readEOF = false
        for _ in 0..<8 {
            let count = Darwin.read(STDIN_FILENO, &readChunk, readChunk.count)
            let readError = errno
            if count == 0 { readEOF = true; break }
            if count < 0 {
                if readError == EINTR { continue }
                if readError == EAGAIN || readError == EWOULDBLOCK { break }
                withExtendedLifetime(session) { _exit(74) }
            }
            guard bytes.count + count <= 65_536 else { withExtendedLifetime(session) { _exit(64) } }
            bytes.append(contentsOf: readChunk.prefix(count))
        }

        while let newline = bytes.firstIndex(of: 10) {
            let frame = Data(bytes[..<newline])
            bytes.removeSubrange(...newline)
            if frame == Data("{\"reset\":true}".utf8) {
                session.reset()
                idleUntil = clock.monotonicMs + 65_000
                continue
            }
            guard let json = try? JSONValue.parse(frame),
                  let ticket = try? JSONDecoder().decode(SurfaceReadTicket.self, from: json.canonicalData()),
                  !initial || ticket.token == launchToken,
                  ticket.policy.enabled, ticket.policy.hasValidTextSettings, ticket.policy.usesDualSurfaceWorker,
                  (1...8192).contains(ticket.policy.maxTextCodeUnits),
                  ticket.deadlineMonotonicMs > clock.monotonicMs,
                  ticket.deadlineMonotonicMs - clock.monotonicMs <= 5_000,
                  policy == nil || policy == ticket.policy,
                  epoch == nil || epoch == ticket.captureEpoch,
                  revision == nil || revision == ticket.policyRevision else {
                CollectorDebugTrace.record("surface-request-invalid", stack: true)
                withExtendedLifetime(session) { _exit(64) }
            }
            initial = false
            policy = ticket.policy
            epoch = ticket.captureEpoch
            revision = ticket.policyRevision
            watchdogDeadline.beginRequest(ticket.deadlineMonotonicMs)
            let response = session.read(ticket)
            let isSecurityBoundary = response.secureInputDetected == true
                || response.privateWindowBlocked == true
                || response.reason == "application-excluded"
                || response.reason?.hasPrefix("secure-input-") == true
                || response.diagnostic?.code == .applicationNotAllowed
                || response.diagnostic?.code == .browserExcluded
                || response.diagnostic?.code == .secureField
                || response.diagnostic?.code == .surfaceSecurityExcluded
                || response.surfaceFailure == .securityExcluded
            if isSecurityBoundary {
                // Disarm the request watchdog before encoding/flushing a security boundary reply
                // so a concurrent timer fire near deadline cannot truncate delivery with _exit(70).
                watchdogDeadline.beginIdle(clock.monotonicMs + 5_500)
            }
            guard isSecurityBoundary || clock.monotonicMs < ticket.deadlineMonotonicMs else {
                CollectorDebugTrace.record("surface-read-deadline")
                withExtendedLifetime(session) { _exit(70) }
            }
            guard getppid() == parent else { withExtendedLifetime(session) { _exit(70) } }
            guard var encoded = try? JSONEncoder().encode(response), encoded.count < 65_535 else {
                CollectorDebugTrace.record("surface-response-encode", stack: true)
                withExtendedLifetime(session) { _exit(70) }
            }
            encoded.append(10)
            guard writeAll(encoded) else {
                withExtendedLifetime(session) { _exit(74) }
            }
            watchdogDeadline.beginIdle(clock.monotonicMs + 5_500)
            // Keep child idle ceiling longer than parent's 55s shutdown cutoff so parent
            // always closes idle workers first without hitting a reuse-write EPIPE race.
            idleUntil = clock.monotonicMs + 65_000
        }

        if readEOF {
            // Skip synchronous teardown of retained AXUIElement handles on clean exit.
            withExtendedLifetime(session) { _exit(0) }
        }

        let remainingMs = max(1, min(1_000, idleUntil - clock.monotonicMs))
        var readable = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        _ = Darwin.poll(&readable, 1, Int32(remainingMs))
    }

    withExtendedLifetime(session) { _exit(0) }
}
