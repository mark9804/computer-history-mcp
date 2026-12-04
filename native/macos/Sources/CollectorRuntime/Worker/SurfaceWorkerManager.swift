import Foundation
import Darwin
import CollectorCore
import HistoryContract

/// Lightweight lifecycle manager for the isolated `SurfaceReadWorker` child.
/// Because `SurfaceReadWorker` holds no `CGEventTap` or input state, cancellation
/// and timeouts use asynchronous `SIGKILL` + `waitpid(WNOHANG)` with zero
/// retirement ACK, keeping `readyForRead` completely independent of `WorkerManager`.
final class SurfaceWorkerManager {
    /// Parent shuts down idle surface workers at 55s (before child's 65s ceiling)
    /// so reusing an idle worker cannot race child self-exit into an EPIPE.
    private static let idleTimeoutMs: Int64 = 55_000

    private var pid: pid_t = 0
    private var reapingPid: pid_t = 0
    private var input: Int32 = -1
    private var output: Int32 = -1
    private var pending = Data()
    private var bytes = Data()
    private var readBuffer = [UInt8](repeating: 0, count: 4096)
    private var ticket: SurfaceReadTicket?
    private var sessionPolicy: CapturePolicy?
    private var sessionPolicyRevision: Int64?
    private var sessionEpoch: Int64?
    private var boundApplication: ApplicationIdentity?
    private var idleUntil: Int64 = 0

    private let executable: String
    private let anchorKeyHex: String
    private let eventQueue: DispatchQueue?
    private let clock: CollectorClock

    private var outputReadSource: DispatchSourceRead?
    private var inputWriteSource: DispatchSourceWrite?
    private var inputWriteSourceResumed = false
    private var childExitSource: DispatchSourceProcess?
    private var reapExitSource: DispatchSourceProcess?

    var onEvent: (() -> Void)?
    var completed: (SurfaceReadResponse) -> Void = { _ in }

    /// Independent of `WorkerManager.readyForRead`: briefly false only while an
    /// asynchronously `SIGKILL`ed `SurfaceReadWorker` awaits `waitpid(WNOHANG)` reap.
    var readyForRead: Bool { reapingPid == 0 }
    var currentPid: pid_t { pid }

    /// Next monotonic wake deadline for idle shutdown or reaping fallback.
    var nextWakeDeadlineMs: Int64? {
        var next: Int64?
        func consider(_ deadline: Int64) {
            if let existing = next { next = min(existing, deadline) } else { next = deadline }
        }
        if reapingPid > 0 {
            consider(clock.monotonicMs + 25)
        }
        if pid > 0, ticket == nil, idleUntil > 0 {
            consider(idleUntil)
        }
        return next
    }

    init(
        executable: String,
        anchorKeyHex: String,
        eventQueue: DispatchQueue? = nil,
        clock: CollectorClock = SystemCollectorClock()
    ) {
        self.executable = executable
        self.anchorKeyHex = anchorKeyHex
        self.eventQueue = eventQueue
        self.clock = clock
    }

    /// Non-blocking readiness check of child stdout for deterministic runtime tests.
    var hasReadableOutputForTesting: Bool {
        guard output >= 0 else { return false }
        var pfd = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
        return Darwin.poll(&pfd, 1, 0) > 0 && (pfd.revents & Int16(POLLIN | POLLHUP)) != 0
    }

    /// Closes child stdin to let a real `SurfaceReadWorker` finish its reply and exit with EOF.
    func closeInputForTesting() {
        closeInputDescriptor()
    }

    private func reapChildSynchronously(_ child: pid_t) {
        guard child > 0 else { return }
        var status: Int32 = 0
        var waited: pid_t
        repeat {
            waited = waitpid(child, &status, WNOHANG)
        } while waited < 0 && errno == EINTR
        if waited == 0 {
            _ = kill(child, SIGKILL)
            repeat {
                waited = waitpid(child, &status, 0)
            } while waited < 0 && errno == EINTR
        }
    }

    deinit {
        detachChildEventSources()
        detachReapExitSource()
        if pid > 0 {
            reapChildSynchronously(pid)
            pid = 0
        }
        if reapingPid > 0 {
            reapChildSynchronously(reapingPid)
            reapingPid = 0
        }
    }

    private func attachChildEventSources(child: pid_t, inputFD: Int32, outputFD: Int32) {
        guard let queue = eventQueue else { return }
        precondition(outputReadSource == nil && inputWriteSource == nil && childExitSource == nil)

        let readSource = DispatchSource.makeReadSource(fileDescriptor: outputFD, queue: queue)
        readSource.setEventHandler { [weak self] in self?.onEvent?() }
        readSource.setCancelHandler { Darwin.close(outputFD) }
        readSource.resume()
        outputReadSource = readSource

        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: inputFD, queue: queue)
        writeSource.setEventHandler { [weak self] in self?.onEvent?() }
        writeSource.setCancelHandler { Darwin.close(inputFD) }
        inputWriteSource = writeSource
        inputWriteSourceResumed = false
        syncInputWriteInterest()

        let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [weak self] in self?.onEvent?() }
        exitSource.resume()
        childExitSource = exitSource
    }

    private func syncInputWriteInterest() {
        guard let writeSource = inputWriteSource else { return }
        let wantWrite = input >= 0 && !pending.isEmpty
        if wantWrite && !inputWriteSourceResumed {
            inputWriteSourceResumed = true
            writeSource.resume()
        } else if !wantWrite && inputWriteSourceResumed {
            inputWriteSourceResumed = false
            writeSource.suspend()
        }
    }

    private func closeInputDescriptor() {
        if let writeSource = inputWriteSource {
            if !inputWriteSourceResumed {
                writeSource.resume()
                inputWriteSourceResumed = true
            }
            writeSource.cancel()
            inputWriteSource = nil
            inputWriteSourceResumed = false
            input = -1
        } else if input >= 0 {
            Darwin.close(input)
            input = -1
        }
    }

    private func closeOutputDescriptor() {
        if let readSource = outputReadSource {
            readSource.cancel()
            outputReadSource = nil
            output = -1
        } else if output >= 0 {
            Darwin.close(output)
            output = -1
        }
    }

    private func detachChildEventSources() {
        closeOutputDescriptor()
        closeInputDescriptor()
        if let exitSource = childExitSource {
            exitSource.cancel()
            childExitSource = nil
        }
    }

    private func attachReapExitSource(child: pid_t) {
        detachReapExitSource()
        guard let queue = eventQueue else { return }
        let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [weak self] in self?.onEvent?() }
        exitSource.resume()
        reapExitSource = exitSource
    }

    private func detachReapExitSource() {
        if let exitSource = reapExitSource {
            exitSource.cancel()
            reapExitSource = nil
        }
    }

    private func pollReap() {
        guard reapingPid > 0 else { return }
        var status: Int32 = 0
        for _ in 0..<4 {
            let waited = waitpid(reapingPid, &status, WNOHANG)
            if waited == reapingPid {
                CollectorDebugTrace.record("surface-worker-reaped", numbers: ["childPid": Int64(reapingPid), "waitStatus": Int64(status)])
                reapingPid = 0
                detachReapExitSource()
                return
            }
            if waited == 0 { return }
            let err = errno
            if err == EINTR { continue }
            // ECHILD means already reaped elsewhere; clear reaping slot.
            reapingPid = 0
            detachReapExitSource()
            return
        }
    }

    private func emitFailure(_ ticket: SurfaceReadTicket, failure: SurfaceReadFailure = .providerUnavailable, reason: String = "read-error") {
        let now = clock.unixMs
        completed(SurfaceReadResponse(
            token: ticket.token,
            application: ticket.anchor.application,
            sessionIdentity: ticket.anchor.sessionIdentity,
            surface: nil,
            surfaceFailure: failure,
            reason: reason,
            diagnostic: ReadDiagnostic.Code(rawValue: failure.rawValue).map { ReadDiagnostic(code: $0) },
            captureStartMs: now,
            captureEndMs: now
        ))
    }

    /// Flushes queued stdin bytes non-blockingly without reading stdout or
    /// invoking `completed`. Returns `false` on a fatal write error (e.g. EPIPE).
    private func flushPendingWrites() -> Bool {
        guard input >= 0, !pending.isEmpty else { return true }
        let (written, writeError): (Int, Int32) = pending.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return (-1, EINVAL) }
            let n = Darwin.write(input, base, raw.count)
            return (n, errno)
        }
        if written > 0 {
            pending.removeFirst(written)
        } else if written < 0 && writeError != EAGAIN && writeError != EWOULDBLOCK && writeError != EINTR {
            return false
        }
        syncInputWriteInterest()
        return true
    }

    /// Launches or reuses `SurfaceReadWorker` without EVER synchronously invoking
    /// `completed` (eliminating `worker.poll() -> complete() -> launchSurface() ->
    /// completeSurface() -> worker.poll()` re-entrancy structurally).
    @discardableResult
    func launch(_ ticket: SurfaceReadTicket) -> SurfaceLaunchOutcome {
        pollReap()
        guard AnchorTitleHMAC.isValidHexKey(anchorKeyHex) else { return .failed }
        guard readyForRead else { return .deferredReaping }
        guard var encoded = try? JSONEncoder().encode(ticket), encoded.count < 65_535 else {
            return .failed
        }
        encoded.append(10)

        let now = clock.monotonicMs
        if pid > 0, self.ticket == nil,
           (idleUntil == 0 || now < idleUntil),
           sessionPolicy == ticket.policy,
           sessionPolicyRevision == ticket.policyRevision,
           sessionEpoch == ticket.captureEpoch,
           boundApplication == ticket.anchor.application {
            self.ticket = ticket
            pending.append(encoded)
            idleUntil = 0
            syncInputWriteInterest()
            if flushPendingWrites() {
                return .launched
            }
            // Reuse pipe hit EPIPE (e.g. child exited on idle/error): tear down cleanly
            // and fall through to respawn or defer until async reap finishes.
            cancel()
            pollReap()
            guard readyForRead else { return .deferredReaping }
        } else if pid > 0 {
            cancel()
            pollReap()
            guard readyForRead else { return .deferredReaping }
        }

        var childInput: [Int32] = [-1, -1]
        var childOutput: [Int32] = [-1, -1]
        guard pipe(&childInput) == 0 else { return .failed }
        guard pipe(&childOutput) == 0 else {
            close(childInput[0]); close(childInput[1])
            return .failed
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, childInput[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, childOutput[1], STDOUT_FILENO)
        if CollectorDebugTrace.enabled {
            posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDERR_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }
        for fd in childInput + childOutput { posix_spawn_file_actions_addclose(&actions, fd) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = [
            executable, "--ax-worker",
            "--parent-pid", String(getpid()),
            "--worker-token", ticket.token,
            "--surface-worker", "yes",
        ]
        let env = [
            "COMPUTER_HISTORY_WORKER_TOKEN=\(ticket.token)",
            "COMPUTER_HISTORY_ANCHOR_KEY=\(anchorKeyHex)",
            "PATH=/usr/bin:/bin",
        ] + (CollectorDebugTrace.enabled ? ["COMPUTER_HISTORY_DEBUG=1"] : [])

        var cargs = argv.map { strdup($0) } + [nil]
        var cenv = env.map { strdup($0) } + [nil]
        defer { for value in cargs + cenv { if let value { free(value) } } }

        var child: pid_t = 0
        let spawned = posix_spawn(&child, executable, &actions, &attributes, &cargs, &cenv)
        close(childInput[0])
        close(childOutput[1])
        guard spawned == 0 else {
            close(childInput[1])
            close(childOutput[0])
            return .failed
        }

        CollectorDebugTrace.record("surface-worker-launch", numbers: ["childPid": Int64(child), "readRemainingMs": ticket.deadlineMonotonicMs - clock.monotonicMs])
        pid = child
        input = childInput[1]
        output = childOutput[0]
        sessionPolicy = ticket.policy
        sessionPolicyRevision = ticket.policyRevision
        sessionEpoch = ticket.captureEpoch
        boundApplication = ticket.anchor.application
        self.ticket = ticket
        pending = encoded
        bytes = Data()
        idleUntil = 0

        let inputFlags = fcntl(input, F_GETFL)
        if inputFlags >= 0 { _ = fcntl(input, F_SETFL, inputFlags | O_NONBLOCK) }
        let outputFlags = fcntl(output, F_GETFL)
        if outputFlags >= 0 { _ = fcntl(output, F_SETFL, outputFlags | O_NONBLOCK) }
        attachChildEventSources(child: child, inputFD: input, outputFD: output)
        guard flushPendingWrites() else {
            cancel()
            pollReap()
            return .failed
        }
        return .launched
    }

    /// Sends lightweight in-place `{"reset":true}` on intra-app focus switch when
    /// the surface child is idle; falls back to async `SIGKILL` if busy or mismatched.
    func resetIfIdle(for application: ApplicationIdentity, policy: CapturePolicy, policyRevision: Int64, captureEpoch: Int64) {
        pollReap()
        let now = clock.monotonicMs
        guard pid > 0, reapingPid == 0, ticket == nil,
              (idleUntil == 0 || now < idleUntil),
              sessionPolicy == policy, sessionPolicyRevision == policyRevision, sessionEpoch == captureEpoch,
              boundApplication == application, input >= 0 else {
            cancel()
            return
        }
        pending.append(Data("{\"reset\":true}\n".utf8))
        idleUntil = now + Self.idleTimeoutMs
        syncInputWriteInterest()
        if !flushPendingWrites() {
            cancel()
        }
    }

    private func probeWaitNoHang(_ child: pid_t) -> (reaped: Bool, pending: Bool, status: Int32) {
        var status: Int32 = 0
        for _ in 0..<4 {
            let waited = waitpid(child, &status, WNOHANG)
            if waited == child { return (true, false, status) }
            if waited == 0 { return (false, true, 0) }
            if errno == EINTR { continue }
            return (false, false, 0)
        }
        return (false, true, 0)
    }

    /// Reaps any asynchronously killed surface child without reading Pipe B output.
    func pollReapOnly() {
        pollReap()
    }

    /// Asynchronously kills and reaps the live `SurfaceReadWorker` without
    /// blocking the main run loop or affecting `InputSessionWorker`.
    func cancel() {
        let child = pid
        pid = 0
        ticket = nil
        sessionPolicy = nil
        sessionPolicyRevision = nil
        sessionEpoch = nil
        boundApplication = nil
        pending.removeAll()
        bytes.removeAll()
        idleUntil = 0
        detachChildEventSources()

        if child > 0 {
            let immediate = probeWaitNoHang(child)
            if immediate.reaped {
                CollectorDebugTrace.record("surface-worker-reaped", numbers: ["childPid": Int64(child), "waitStatus": Int64(immediate.status)], flags: ["forced": false])
            } else if immediate.pending {
                _ = kill(child, SIGKILL)
                let afterKill = probeWaitNoHang(child)
                if afterKill.reaped {
                    CollectorDebugTrace.record("surface-worker-reaped", numbers: ["childPid": Int64(child), "waitStatus": Int64(afterKill.status)], flags: ["forced": true])
                } else if afterKill.pending {
                    reapingPid = child
                    attachReapExitSource(child: child)
                }
            }
        }
        pollReap()
    }

    func poll() {
        pollReap()
        guard pid > 0 else { return }
        let polledPid = pid
        let now = clock.monotonicMs
        if ticket == nil, idleUntil > 0, now >= idleUntil {
            // Asynchronously terminate and reap idle surface worker before child's 65s cutoff.
            cancel()
            return
        }

        if !flushPendingWrites() {
            let active = ticket
            cancel()
            if let active { emitFailure(active) }
            return
        }

        var eof = false
        for _ in 0..<16 {
            guard output >= 0 else { break }
            let count = Darwin.read(output, &readBuffer, readBuffer.count)
            let readError = errno
            if count > 0 {
                guard bytes.count + count <= 65_536 else {
                    let active = ticket
                    cancel()
                    if let active { emitFailure(active) }
                    return
                }
                bytes.append(contentsOf: readBuffer.prefix(count))
            } else if count == 0 {
                eof = true
                break
            } else if readError == EINTR {
                continue
            } else if readError == EAGAIN || readError == EWOULDBLOCK {
                break
            } else {
                let active = ticket
                cancel()
                if let active { emitFailure(active) }
                return
            }
        }

        while let newline = bytes.firstIndex(of: 10) {
            let raw = Data(bytes[..<newline])
            bytes.removeSubrange(...newline)
            guard let response = try? JSONDecoder().decode(SurfaceReadResponse.self, from: raw),
                  let active = ticket,
                  response.token == active.token else {
                let active = ticket
                cancel()
                if let active { emitFailure(active) }
                return
            }
            self.ticket = nil
            idleUntil = clock.monotonicMs + Self.idleTimeoutMs
            completed(response)
            if pid != polledPid { return }
            if self.ticket != nil { break }
        }

        if eof, pid == polledPid {
            let active = ticket
            cancel()
            if let active { emitFailure(active) }
        }
    }
}
