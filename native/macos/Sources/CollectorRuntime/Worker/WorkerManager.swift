import Foundation
import Darwin
import CollectorCore
import HistoryContract
import CCollectorSupport

/// Typed Darwin `waitpid` status decoder replacing manual bit shifts.
/// Mirrors `<sys/wait.h>`: `_WSTATUS(x) = x & 0x7f`, `WEXITSTATUS(x) = (x >> 8) & 0xff`.
struct POSIXWaitStatus: Equatable, Sendable {
    let raw: Int32

    var exited: Bool { (raw & 0x7f) == 0 }
    var exitCode: Int32? { exited ? ((raw >> 8) & 0xff) : nil }
    var signaled: Bool {
        let sig = raw & 0x7f
        return sig != 0 && sig != 0x7f
    }
    var termSignal: Int32? { signaled ? (raw & 0x7f) : nil }
}

/// Single-pass decoded representation of one NDJSON line emitted by a worker child.
enum WorkerPipeFrame {
    case secureInput
    case dirty
    case submitDirty
    case menuTracking(Bool)
    case menuAction(MenuActionRecord)
    case inputDisabled(String)
    case retired(retireToken: String, sessionToken: String, inputHealthy: Bool)
    case readResult(ReadResult)
    case malformed

    private static let secureInputBytes = Data("{\"secureInput\":true}".utf8)
    private static let dirtyBytes = Data("{\"dirty\":true}".utf8)
    private static let submitDirtyBytes = Data("{\"submitDirty\":true}".utf8)
    private static let menuTrackingTrueBytes = Data("{\"menuTracking\":true}".utf8)
    private static let menuTrackingFalseBytes = Data("{\"menuTracking\":false}".utf8)

    static func parse(_ data: Data, session: Bool) -> WorkerPipeFrame {
        if session {
            if data == secureInputBytes { return .secureInput }
            if data == dirtyBytes { return .dirty }
            if data == submitDirtyBytes { return .submitDirty }
            if data == menuTrackingTrueBytes { return .menuTracking(true) }
            if data == menuTrackingFalseBytes { return .menuTracking(false) }
        }
        guard let message = try? JSONValue.parse(data),
              let object = message.objectValue else {
            return .malformed
        }
        if session {
            if let reason = object["inputDisabled"]?.stringValue {
                return .inputDisabled(reason)
            }
            if object["retired"] != nil {
                guard object.count == 3,
                      let retireToken = object["retired"]?.stringValue,
                      let sessionToken = object["sessionToken"]?.stringValue,
                      case .bool(let healthy)? = object["inputHealthy"] else {
                    return .malformed
                }
                return .retired(retireToken: retireToken, sessionToken: sessionToken, inputHealthy: healthy)
            }
            if object.count == 1, object["menuAction"] != nil {
                guard let decoded = try? JSONDecoder().decode(MenuActionPipeFrame.self, from: data) else {
                    return .malformed
                }
                return .menuAction(decoded.menuAction)
            }
        }
        guard let result = try? JSONDecoder().decode(ReadResult.self, from: data) else {
            return .malformed
        }
        return .readResult(result)
    }
}

final class WorkerManager {
    private var pid: pid_t = 0
    private var input: Int32 = -1
    private var output: Int32 = -1
    private var pending = Data()
    private var bytes = Data()
    private var readBuffer = [UInt8](repeating: 0, count: 4096)
    private var ticket: ReadTicket?
    private var completingTicket: ReadTicket?
    private var readTrace: WorkerReadTrace?
    private var progressPage: WorkerProgressPage?
    private var session = false
    private var sessionPolicy: CapturePolicy?
    private var sessionEpoch: Int64?
    private var idleUntil: Int64 = 0
    private var launchToken: String?
    private var retirement: WorkerRetirement?
    private var retiringReadTicket: ReadTicket?
    private var timedOutWorker: TimedOutWorker?
    private var timeoutCleanup: ReadTimeoutCleanup = .ineligible

    // Optional kqueue DispatchSources attached when `eventQueue` is supplied by
    // the event-driven daemon. Synchronous unit tests omit `eventQueue` so
    // manual `poll()` loops remain 100% deterministic.
    private let eventQueue: DispatchQueue?
    private var outputReadSource: DispatchSourceRead?
    private var inputWriteSource: DispatchSourceWrite?
    private var inputWriteSourceResumed = false
    private var childExitSource: DispatchSourceProcess?
    private var timedOutExitSource: DispatchSourceProcess?
    var onEvent: (() -> Void)?

    var readyForRead: Bool { retirement == nil && timedOutWorker == nil && timeoutCleanup != .unconfirmed }
    var readDeadlineReached: (ReadTicket) -> Void = { _ in }
    var retiringReadDeadlineReached: (ReadTicket) -> Void = { _ in }
    var dirty: () -> Void = {}
    var submitDirty: () -> Void = {}
    var menuAction: (MenuActionRecord) -> Void = { _ in }
    var menuTracking: (Bool) -> Void = { _ in }
    var inputDisabled: (String) -> Void = { _ in }
    var secureInput: () -> Void = {}
    private let executable: String
    private let fixture: Bool
    private let scenario: String
    private let anchorKeyHex: String
    private let clock: CollectorClock
    private let retirementNow: () -> Int64
    var completed: (ReadResult) -> Void = { _ in }

    init(
        executable: String,
        fixture: Bool,
        scenario: String,
        anchorKeyHex: String = "",
        eventQueue: DispatchQueue? = nil,
        clock: CollectorClock = SystemCollectorClock(),
        retirementNow: (() -> Int64)? = nil
    ) {
        self.executable = executable
        self.fixture = fixture
        self.scenario = scenario
        self.anchorKeyHex = anchorKeyHex
        self.eventQueue = eventQueue
        self.clock = clock
        self.retirementNow = retirementNow ?? { clock.monotonicMs }
    }

    /// Next monotonic timestamp at which the daemon timer must wake to enforce
    /// worker retirement, idle shutdown, or timeout-reap deadlines.
    var nextWakeDeadlineMs: Int64? {
        var next: Int64?
        func consider(_ deadline: Int64) {
            if let existing = next { next = min(existing, deadline) } else { next = deadline }
        }
        if let timedOutWorker {
            consider(timedOutWorker.startedMs + 1_000)
        }
        if let retirement {
            consider(retirement.reapDeadlineMs ?? retirement.deadlineMs)
        }
        if pid > 0, ticket == nil, idleUntil > 0 {
            consider(idleUntil)
        }
        return next
    }

    private func attachChildEventSources(child: pid_t, inputFD: Int32, outputFD: Int32) {
        guard let queue = eventQueue else { return }
        precondition(outputReadSource == nil && inputWriteSource == nil && childExitSource == nil)

        // Follow libdispatch's mandatory FD lifetime contract: close descriptors
        // monitored by DispatchSources only in their cancel handlers so a newly
        // spawned pipe cannot reuse an FD number before kqueue unregisters it.
        let readSource = DispatchSource.makeReadSource(fileDescriptor: outputFD, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.onEvent?()
        }
        readSource.setCancelHandler {
            Darwin.close(outputFD)
        }
        readSource.resume()
        outputReadSource = readSource

        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: inputFD, queue: queue)
        writeSource.setEventHandler { [weak self] in
            self?.onEvent?()
        }
        writeSource.setCancelHandler {
            Darwin.close(inputFD)
        }
        inputWriteSource = writeSource
        inputWriteSourceResumed = false
        syncInputWriteInterest()

        let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [weak self] in
            self?.onEvent?()
        }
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
                // Suspended DispatchSources must be resumed before cancel/release.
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

    private func attachTimedOutExitSource(child: pid_t) {
        detachTimedOutExitSource()
        guard let queue = eventQueue else { return }
        let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        exitSource.setEventHandler { [weak self] in
            self?.onEvent?()
        }
        exitSource.resume()
        timedOutExitSource = exitSource
    }

    private func detachTimedOutExitSource() {
        if let exitSource = timedOutExitSource {
            exitSource.cancel()
            timedOutExitSource = nil
        }
    }

    private func failure(_ ticket: ReadTicket, _ reason: String = "read-error", diagnostic: ReadDiagnostic.Code? = nil) {
        let now = clock.unixMs
        completed(ReadResult(token: ticket.token, reason: reason, diagnostic: diagnostic.map { ReadDiagnostic(code: $0) }, captureStartMs: now, captureEndMs: now))
    }

    private func beginReadTrace(_ ticket: ReadTicket) {
        guard CollectorDebugTrace.enabled, let requestId = handoffRequestId(ticket) else { readTrace = nil; return }
        let now = clock.monotonicMs
        readTrace = WorkerReadTrace(requestId: requestId, deadlineMs: ticket.deadlineMonotonicMs, startedMs: now, lastPollMs: now)
    }

    func launch(_ ticket: ReadTicket) {
        guard readyForRead else { failure(ticket, "stale", diagnostic: .workerRetirementPending); return }
        if session, pid > 0, self.ticket == nil, sessionPolicy == ticket.policy, sessionEpoch == ticket.captureEpoch,
           var encoded = try? JSONEncoder().encode(ticket), encoded.count < 65_535 {
            encoded.append(10); self.ticket = ticket; pending = encoded; idleUntil = 0; beginReadTrace(ticket)
            syncInputWriteInterest()
            poll()
            return
        }
        cancel()
        guard readyForRead else { failure(ticket, "stale", diagnostic: .workerRetirementPending); return }
        timeoutCleanup = .ineligible
        session = ticket.policy.usesSessionWorker && !fixture
        sessionPolicy = ticket.policy; sessionEpoch = ticket.captureEpoch
        var childInput: [Int32] = [-1, -1]
        var childOutput: [Int32] = [-1, -1]
        guard pipe(&childInput) == 0 else { failure(ticket); return }
        guard pipe(&childOutput) == 0 else { close(childInput[0]); close(childInput[1]); failure(ticket); return }
        guard var encoded = try? JSONEncoder().encode(ticket), encoded.count < 65_535 else {
            for fd in childInput + childOutput { close(fd) }; failure(ticket); return
        }
        encoded.append(10)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, childInput[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, childOutput[1], STDOUT_FILENO)
        if CollectorDebugTrace.enabled { posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDERR_FILENO) }
        else { posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) }
        for fd in childInput + childOutput { posix_spawn_file_actions_addclose(&actions, fd) }
        // A fixed child-only diagnostic FD is opt-in, never an inherited secret.
        // If either pipe uses the destination, disable diagnostics rather than
        // change the old pipe actions or accidentally close a duplicated end.
        var childProgress: WorkerProgressPage?
        if session, CollectorDebugTrace.enabled || ticket.policy.inputText == true,
           !(childInput + childOutput).contains(WorkerProgressPage.inheritedFD) {
            childProgress = WorkerProgressPage()
            if let page = childProgress,
               posix_spawn_file_actions_adddup2(&actions, page.descriptor, WorkerProgressPage.inheritedFD) != 0 {
                childProgress = nil
            }
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var argv = [executable, "--ax-worker", "--parent-pid", String(getpid()), "--worker-token", ticket.token]
        if fixture { argv += ["--synthetic", "yes", "--fixture-scenario", scenario] }
        if session { argv += ["--session-worker", "yes"] }
        // No inherited environment secrets. Launch identity is a one-shot token;
        // OS process parent and anonymous pipes establish this local relationship.
        let env = ["COMPUTER_HISTORY_WORKER_TOKEN=\(ticket.token)", "PATH=/usr/bin:/bin"] +
            (session && !anchorKeyHex.isEmpty ? ["COMPUTER_HISTORY_ANCHOR_KEY=\(anchorKeyHex)"] : []) +
            (CollectorDebugTrace.enabled ? ["COMPUTER_HISTORY_DEBUG=1"] : []) +
            (childProgress == nil ? [] : ["COMPUTER_HISTORY_PROGRESS_FD=\(WorkerProgressPage.inheritedFD)"])
        var cargs = argv.map { strdup($0) } + [nil]
        var cenv = env.map { strdup($0) } + [nil]
        defer { for value in cargs + cenv { if let value { free(value) } } }
        var child: pid_t = 0
        let result = posix_spawn(&child, executable, &actions, &attributes, &cargs, &cenv)
        close(childInput[0]); close(childOutput[1]); childProgress?.closeDescriptor()
        guard result == 0 else { close(childInput[1]); close(childOutput[0]); failure(ticket); return }
        CollectorDebugTrace.record("worker-launch", numbers: ["childPid": Int64(child), "readRemainingMs": ticket.deadlineMonotonicMs - clock.monotonicMs], flags: ["session": session])
        pid = child; input = childInput[1]; output = childOutput[0]; launchToken = ticket.token
        progressPage = childProgress
        self.ticket = ticket; pending = encoded; bytes = Data(); beginReadTrace(ticket)
        let inputFlags = fcntl(input, F_GETFL)
        if inputFlags >= 0 { _ = fcntl(input, F_SETFL, inputFlags | O_NONBLOCK) }
        let outputFlags = fcntl(output, F_GETFL)
        if outputFlags >= 0 { _ = fcntl(output, F_SETFL, outputFlags | O_NONBLOCK) }
        attachChildEventSources(child: child, inputFD: input, outputFD: output)
        poll()
    }

    func retire() {
        guard retirement == nil else { return } // Repeated A→B→C never replaces the handshake.
        guard pid > 0, session, sessionPolicy?.inputText == true, let launchToken else { cancel(); return }
        let now = retirementNow()
        let inFlightTicket = ticket
        let state = WorkerRetirement(pid: pid, sessionToken: launchToken, retireToken: UUID().uuidString,
            nowMs: now, readDeadlineMs: inFlightTicket?.deadlineMonotonicMs)
        let readRemainingMs = (inFlightTicket?.deadlineMonotonicMs ?? now) - now, inFlight = inFlightTicket != nil
        retirement = state; retiringReadTicket = inFlightTicket; ticket = nil; readTrace = nil; idleUntil = 0
        let command = JSONValue.object(["retire": .string(state.retireToken), "sessionToken": .string(launchToken)])
        guard var encoded = try? command.canonicalData() else { faultInput(stage: "worker-retire-encode"); return }
        encoded.append(10); pending.append(encoded)
        syncInputWriteInterest()
        CollectorDebugTrace.record("worker-retire-begin", numbers: ["childPid": Int64(pid),
            "remainingMs": state.deadlineMs - now, "readRemainingMs": readRemainingMs], flags: ["inFlight": inFlight])
    }

    private func faultInput(_ reason: String? = nil, stage: String = "worker-fault",
                            osError: Int32? = nil, file: StaticString = #fileID, line: UInt = #line) {
        let reason = reason ?? retirement?.failureReason.rawValue ?? "input-monitoring-unavailable"
        var numbers: [String: Int64] = ["childPid": Int64(pid), "pendingBytes": Int64(pending.count), "bufferBytes": Int64(bytes.count)]
        if let osError { numbers["errno"] = Int64(osError) }
        if let retirement { numbers["remainingMs"] = (retirement.reapDeadlineMs ?? retirement.deadlineMs) - retirementNow() }
        if let ticket { numbers["readRemainingMs"] = ticket.deadlineMonotonicMs - clock.monotonicMs }
        CollectorDebugTrace.record(stage, numbers: numbers,
            flags: ["session": session, "inFlight": ticket != nil, "retiring": retirement != nil,
                    "acknowledged": retirement?.acknowledged == true], stack: true, file: file, line: line)
        cancel(); inputDisabled(reason)
    }

    private func pollRetiredExit(_ retirement: WorkerRetirement, ackAcceptedAt: Int64? = nil) {
        let child = pid
        guard child > 0, child == retirement.pid, let deadline = retirement.reapDeadlineMs else {
            faultInput(stage: "worker-retire-wait"); return
        }
        func reportAck() {
            if let ackAcceptedAt {
                CollectorDebugTrace.record("worker-retire-ack", numbers: ["childPid": Int64(child),
                    "remainingMs": retirement.deadlineMs - ackAcceptedAt], flags: ["healthy": true])
            }
        }
        guard retirementNow() < deadline else {
            reportAck(); faultInput(stage: "worker-retire-timeout"); return
        }
        var status: Int32 = 0
        var reaped: pid_t = 0
        var waitError: Int32 = 0
        // Bounded EINTR retry prevents a single signal interruption on a one-shot
        // kqueue NOTE_EXIT notification from stranding retirement until timeout.
        for _ in 0..<4 {
            reaped = waitpid(child, &status, WNOHANG)
            waitError = errno
            if !(reaped < 0 && waitError == EINTR) { break }
        }
        let now = retirementNow() // Observe the actual wait before diagnostics can delay this sample.
        reportAck()
        if reaped == child {
            let cleanInTime = retirement.mayReplace(reapedPID: reaped, waitStatus: status, nowMs: now)
            pid = 0 // Already reaped. Never let cancellation signal this PID.
            CollectorDebugTrace.record("worker-reaped", numbers: ["childPid": Int64(child), "waitStatus": Int64(status),
                "remainingMs": deadline - now], flags: ["acknowledged": true, "forced": false])
            guard cleanInTime else { faultInput(stage: "worker-retire-exit"); return }
            sealWorker()
        } else if reaped != 0 && !(reaped < 0 && waitError == EINTR) {
            faultInput(stage: "worker-retire-wait", osError: reaped < 0 ? waitError : nil)
        } else if now >= deadline {
            faultInput(stage: "worker-retire-timeout")
        }
        // An interrupted wait proves nothing; defer to the next poll only
        // within the same reap cutoff. Do not signal a child based on EINTR.
    }

    func poll() {
        if timedOutWorker != nil { _ = timedOutReadCleanup(); return }
        guard pid > 0 else { return }
        if let retirement {
            // After ACK this is a terminal wait, not another pipe/read opportunity.
            if retirement.acknowledged { pollRetiredExit(retirement); return }
            if retirementNow() >= retirement.deadlineMs { faultInput(stage: "worker-retire-timeout"); return }
        }
        let now = clock.monotonicMs
        if ticket == nil, idleUntil > 0, now >= idleUntil {
            if sessionPolicy?.inputText == true { faultInput(stage: "worker-idle-timeout") } else { cancel() }; return
        }
        let activeTicket = ticket
        if readTrace != nil { readTrace?.polled(at: now) }
        var requestWritten: ReadHandoffRecord?
        // Delay new stderr work until the original read/decode/completion path is
        // finished. The numeric write snapshot retains its actual observation.
        defer { requestWritten?.emit() }
        func fail(_ stage: String, osError: Int32? = nil, line: UInt = #line) {
            if sessionPolicy?.inputText == true || retirement != nil { faultInput(stage: stage, osError: osError, line: line) }
            else { CollectorDebugTrace.record(stage, numbers: ["childPid": Int64(pid)], stack: true, line: line)
                cancel(); if let activeTicket { failure(activeTicket) } }
        }
        var deferredWritePipeError: Int32?
        if input >= 0, !pending.isEmpty {
            let (count, writeError): (Int, Int32) = pending.withUnsafeBytes {
                let n = Darwin.write(input, $0.baseAddress, $0.count)
                return (n, errno)
            }
            if count > 0 {
                pending.removeFirst(count)
                if pending.isEmpty, ticket != nil {
                    requestWritten = readTrace?.requestWritten(childPid: pid, at: clock.monotonicMs)
                }
                if pending.isEmpty, let retirement {
                    CollectorDebugTrace.record("worker-retire-sent", numbers: ["childPid": Int64(pid), "remainingMs": retirement.deadlineMs - retirementNow()])
                }
            } else if count < 0 && writeError != EAGAIN && writeError != EWOULDBLOCK && writeError != EINTR {
                let deadlineTicket = ticket ?? (retirement?.acknowledged == false ? retiringReadTicket : nil)
                if writeError == EPIPE, session,
                   let deadlineTicket, deadlineTicket.policy.inputText == true,
                   clock.monotonicMs >= deadlineTicket.deadlineMonotonicMs {
                    // Child stdin closed at or past the read deadline (e.g. watchdog _exit(76)
                    // before queued retire bytes drained). Still drain stdout first so any
                    // inputDisabled/secureInput frame or EOF deadline recovery runs cleanly.
                    closeInputDescriptor()
                    deferredWritePipeError = writeError
                } else {
                    fail("worker-pipe-write", osError: writeError); return
                }
            }
            if pending.isEmpty && !session { closeInputDescriptor() }
            else if input >= 0 { syncInputWriteInterest() }
        }
        var eof = false
        for _ in 0..<16 {
            let count = Darwin.read(output, &readBuffer, readBuffer.count)
            let readError = errno
            if count > 0 {
                guard bytes.count + count <= 65_536 else { fail("worker-frame-budget"); return }
                bytes.append(contentsOf: readBuffer.prefix(count))
            } else if count == 0 { eof = true; break }
            else if readError == EINTR { continue }
            else if readError == EAGAIN || readError == EWOULDBLOCK { break }
            else { fail("worker-pipe-read", osError: readError); return }
        }

        struct ObservedFrame {
            let frame: WorkerPipeFrame
            let frameBytes: Int
            let readyMs: Int64?
            let decodeMs: Int64?
        }
        var parsedFrames: [ObservedFrame] = []
        while let newline = bytes.firstIndex(of: 10) {
            // First splitter observation, before any boundary scan or decode.
            let readyMs = readTrace == nil ? nil : clock.monotonicMs
            let raw = Data(bytes[..<newline])
            bytes.removeSubrange(...newline)
            let decodeStarted = readTrace == nil ? nil : clock.monotonicMs
            let frame = WorkerPipeFrame.parse(raw, session: session)
            let decodeMs = decodeStarted.map { clock.monotonicMs - $0 }
            parsedFrames.append(ObservedFrame(frame: frame, frameBytes: raw.count + 1, readyMs: readyMs, decodeMs: decodeMs))
        }

        // An already-observed boundary outranks every content reply read in the
        // same pipe batch, even when the reply appeared first in the byte stream.
        if session {
            for observed in parsedFrames {
                if case .inputDisabled(let reason) = observed.frame {
                    faultInput(reason, stage: "worker-input-disabled")
                    return
                }
            }
        }
        let sawSecureInput = session && parsedFrames.contains {
            if case .secureInput = $0.frame { return true }
            return false
        }
        if sawSecureInput {
            secureInput()
            if !session { return } // A non-input or owner boundary cancelled it.
        }

        for (index, observed) in parsedFrames.enumerated() {
            switch observed.frame {
            case .secureInput:
                continue
            case .dirty:
                if retirement == nil && !sawSecureInput { dirty() }
            case .submitDirty:
                if retirement == nil && !sawSecureInput { submitDirty() }
            case .menuTracking(let active):
                if retirement == nil && !sawSecureInput { menuTracking(active) }
            case .menuAction(let record):
                if retirement == nil && !sawSecureInput { menuAction(record) }
            case .inputDisabled(let reason):
                faultInput(reason, stage: "worker-input-disabled")
                return
            case let .retired(retireToken, sessionToken, healthy):
                guard session, var state = retirement else {
                    fail("worker-response-invalid")
                    return
                }
                let observedAt = retirementNow()
                guard observedAt < state.deadlineMs else { faultInput(stage: "worker-retire-timeout"); return }
                // A terminal ACK must have the exact control shape and be last
                // in this batch, with neither queued command bytes nor trailing
                // old frames. Never open a grace for contamination.
                guard pending.isEmpty, index == parsedFrames.count - 1, bytes.isEmpty else {
                    faultInput(stage: "worker-retire-frame"); return
                }
                let acceptedAt = retirementNow() // Parsing or scheduling cannot make a late ACK timely.
                guard state.acknowledge(pid: pid, sessionToken: sessionToken, retireToken: retireToken,
                    healthy: healthy, nowMs: acceptedAt) else {
                    faultInput(stage: "worker-retire-ack"); return
                }
                retirement = state
                // Post-ACK retirement is a terminal waitpid-only wait; close both
                // pipe DispatchSources immediately so child stdout EV_EOF cannot
                // spin the main run loop while the child finishes vmspace_exit().
                closeOutputDescriptor()
                closeInputDescriptor()
                pollRetiredExit(state, ackAcceptedAt: acceptedAt)
                return
            case .readResult(let response):
                if session, let state = retirement {
                    guard retirementNow() < state.deadlineMs else { faultInput(stage: "worker-retire-timeout"); return }
                    continue // Validated old reply shape; never retain or deliver it.
                }
                guard let ticket, response.token == ticket.token else {
                    fail("worker-response-invalid"); return
                }
                let responseTrace = readTrace
                let responseChild = pid // The callback/retirement below can clear both.
                if session {
                    self.ticket = nil; readTrace = nil; idleUntil = clock.monotonicMs + 60_000
                    if response.reason == "session-app-changed" || response.reason == "application-excluded" {
                        if sessionPolicy?.inputText == true { retire() } else { cancel() }
                    }
                } else { readTrace = nil; cancel() }
                let dispatchStarted = responseTrace == nil ? nil : clock.monotonicMs
                completingTicket = ticket
                defer { completingTicket = nil }
                completed(response)
                if let responseTrace, let frameReadyMs = observed.readyMs, let decodeMs = observed.decodeMs, let dispatchStarted {
                    let dispatchedAt = clock.monotonicMs
                    // New JSON/stderr work happens only AFTER the original callback.
                    responseTrace.received(childPid: responseChild, frameBytes: observed.frameBytes, frameReadyMs: frameReadyMs,
                        decodeMs: decodeMs, dispatchStartedMs: dispatchStarted).emit()
                    responseTrace.dispatched(childPid: responseChild, dispatchStartedMs: dispatchStarted, at: dispatchedAt).emit()
                }
                if pid == 0 { return }
            case .malformed:
                if session, retirement != nil {
                    faultInput(stage: "worker-retire-frame")
                    return
                }
                fail("worker-response-invalid")
                return
            }
        }
        if eof {
            if session, let ticket, ticket.policy.inputText == true,
               clock.monotonicMs >= ticket.deadlineMonotonicMs {
                readDeadlineReached(ticket)
                if pid == 0 { return } // Exact expired ticket was sealed in the callback.
            }
            if session, let retirement, !retirement.acknowledged,
               let retiringTicket = retiringReadTicket,
               retiringTicket.policy.inputText == true,
               clock.monotonicMs >= retiringTicket.deadlineMonotonicMs {
                retiringReadDeadlineReached(retiringTicket)
                if pid == 0 { return } // Exact retiring read timeout was sealed in the callback.
            }
            fail("worker-eof")
            return
        }
        if let deferredWritePipeError {
            if session, let active = ticket, active.policy.inputText == true,
               clock.monotonicMs >= active.deadlineMonotonicMs {
                readDeadlineReached(active)
                if pid == 0 { return }
            }
            if session, let retirement, !retirement.acknowledged,
               let retiringTicket = retiringReadTicket,
               retiringTicket.policy.inputText == true,
               clock.monotonicMs >= retiringTicket.deadlineMonotonicMs {
                // XNU closes fd 0 before fd 1 during _exit(76): input EPIPE can arrive
                // microseconds before stdout EOF. Keep waiting for stdout EOF / exit
                // notification (bounded by retirement.deadlineMs) instead of faulting.
                return
            }
            fail("worker-pipe-write", osError: deferredWritePipeError)
        }
    }

    private struct TimedOutWorker {
        let pid: pid_t
        let startedMs: Int64
        let deadlineMs: Int64
        let requestId: Int64?
        let diagnostic: WorkerReadTrace?
        let progress: WorkerProgressPage?
        let requireExplicitDeadlineExit: Bool
        var signalAttempted = false
        var forced = false
    }
    private enum TimeoutExit { case pending, interrupted, exited(Int32), unknown(Int32) }
    private func probeExit(_ child: pid_t) -> TimeoutExit {
        var status: Int32 = 0
        for _ in 0..<4 {
            let waited = waitpid(child, &status, WNOHANG)
            if waited == child { return .exited(status) }
            if waited == 0 { return .pending }
            let error = errno
            if error != EINTR { return .unknown(error) }
        }
        return .interrupted
    }

    private func traceCleanup(_ outcome: String, _ child: TimedOutWorker, status: Int32? = nil, error: Int32? = nil) {
        guard CollectorDebugTrace.enabled else { return }
        var numbers = ["childPid": Int64(child.pid), "elapsedMs": min(Int64(Int32.max), max(0, clock.monotonicMs - child.startedMs))]
        if let requestId = child.requestId { numbers["requestId"] = requestId }
        if let status { numbers["waitStatus"] = Int64(status) }
        if let error { numbers["errno"] = Int64(error) }
        CollectorDebugTrace.record("worker-read-timeout-cleanup", numbers: numbers, strings: ["outcome": outcome])
    }

    private static let terminalInputFailureReasons: Set<String> = [
        "input-monitoring-required",
        "input-monitoring-disabled",
        "input-monitoring-unavailable",
        "input-session-boundary-requires-resume",
    ]

    /// Drains any already-queued non-blocking bytes from the worker pipe before
    /// timeout sealing so a concurrent `inputDisabled` or `secureInput` frame
    /// is never masked by a read deadline when `engine.tick()` precedes `poll()`.
    private func scanPendingBoundaryFramesBeforeAbort() -> Bool {
        if output >= 0 {
            for _ in 0..<16 {
                let count = Darwin.read(output, &readBuffer, readBuffer.count)
                let readError = errno
                if count > 0 {
                    guard bytes.count + count <= 65_536 else {
                        faultInput(stage: "worker-frame-budget")
                        return true
                    }
                    bytes.append(contentsOf: readBuffer.prefix(count))
                } else if count == 0 || readError == EAGAIN || readError == EWOULDBLOCK {
                    break
                } else if readError == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        var parsed: [WorkerPipeFrame] = []
        var searchStart = bytes.startIndex
        while let newline = bytes[searchStart...].firstIndex(of: 10) {
            let raw = Data(bytes[searchStart..<newline])
            parsed.append(WorkerPipeFrame.parse(raw, session: true))
            searchStart = bytes.index(after: newline)
        }
        for frame in parsed {
            switch frame {
            case .inputDisabled(let reason):
                faultInput(reason, stage: "worker-input-disabled")
                return true
            case .readResult(let decoded):
                if let reason = decoded.reason, Self.terminalInputFailureReasons.contains(reason) {
                    faultInput(reason, stage: "worker-input-disabled")
                    return true
                }
            default:
                break
            }
        }
        if parsed.contains(where: { if case .secureInput = $0 { return true }; return false }) {
            cancel()
            secureInput()
            return true
        }
        return false
    }

    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup {
        let now = clock.monotonicMs
        let isActiveTicket = self.ticket == ticket
        let isLateCompletion = self.completingTicket == ticket
        let isRetiringTicket = retirement != nil && retirement?.acknowledged == false && self.retiringReadTicket == ticket
        guard now >= ticket.deadlineMonotonicMs, (isActiveTicket || isLateCompletion || isRetiringTicket),
              (isRetiringTicket || retirement == nil),
              pid > 0, timedOutWorker == nil, session, ticket.policy.inputText == true else { return .ineligible }
        if scanPendingBoundaryFramesBeforeAbort() {
            return .ineligible
        }
        let child = pid, progress = progressPage, diagnostic = readTrace
        let cancelled = diagnostic?.cancelled(childPid: child, at: now, pendingBytes: pending.count, bufferBytes: bytes.count)
        // Probe and SIGKILL live child BEFORE sealing/closing pipes so a still-running
        // session worker cannot observe stdin EOF (exit 0) or stdout EPIPE (exit 74)
        // and race ahead of SIGKILL into an unrecoverable non-deadline exit status.
        // For retiring workers triggered by stdout EOF, do NOT SIGKILL ahead of reap:
        // require the authentic `sessionReadDeadlineExit` (76) from the child watchdog.
        let observed = probeExit(child)
        var owned = TimedOutWorker(pid: child, startedMs: now, deadlineMs: ticket.deadlineMonotonicMs,
            requestId: ticket.debugRequestId, diagnostic: diagnostic, progress: progress,
            requireExplicitDeadlineExit: isRetiringTicket)
        if !isRetiringTicket, case .pending = observed {
            owned.signalAttempted = true
            if kill(child, SIGKILL) == 0 { owned.forced = true }
            else { let error = errno; if error != ESRCH { traceCleanup("unconfirmed", owned, error: error) } }
        }
        sealWorker()
        timedOutWorker = owned
        defer { cancelled?.emit() }
        let result = finishTimedOutWorker(owned, observed)
        if result == .awaitingExit {
            attachTimedOutExitSource(child: child)
            traceCleanup("awaiting", owned)
        }
        return result
    }

    private func finishTimedOutWorker(_ child: TimedOutWorker, _ result: TimeoutExit) -> ReadTimeoutCleanup {
        switch result {
        case .pending:
            // Only waitpid returning 0 proves the PID is still our child. An
            // interrupted wait does not. The control loop never blocks here.
            if !child.requireExplicitDeadlineExit, !child.signalAttempted {
                var signalled = child
                signalled.signalAttempted = true
                if kill(child.pid, SIGKILL) == 0 { signalled.forced = true }
                else { let error = errno; if error != ESRCH { traceCleanup("unconfirmed", child, error: error) } }
                timedOutWorker = signalled
            }
            timeoutCleanup = .awaitingExit; return .awaitingExit
        case .interrupted:
            timeoutCleanup = .awaitingExit; return .awaitingExit
        case .unknown(let error):
            timedOutWorker = nil; detachTimedOutExitSource(); timeoutCleanup = .unconfirmed
            traceCleanup("unconfirmed", child, error: error); return .unconfirmed
        case .exited(let status):
            timedOutWorker = nil; detachTimedOutExitSource()
            // waitpid's exact PID is authoritative; a vanilla exit/other
            // signal is never rewritten as a known deadline/watchdog exit.
            let inInitialFocus = child.progress?.endedInsideInitialFocus(deadlineMs: child.deadlineMs) == true
            CollectorDebugTrace.record("worker-reaped", numbers: ["childPid": Int64(child.pid), "waitStatus": Int64(status)], flags: ["forced": child.forced, "inInitialFocus": inInitialFocus])
            if let diagnostic = child.diagnostic {
                child.progress?.snapshot(requestId: diagnostic.requestId, deadlineMs: diagnostic.deadlineMs,
                    childPid: child.pid, nowMs: clock.monotonicMs)?.emit()
            }
            let wait = POSIXWaitStatus(raw: status)
            // 70 was also used for unrelated errors. SessionTransport's
            // private deadline-only code is distinct from those exits.
            let knownDeadlineExit = child.requireExplicitDeadlineExit
                ? (wait.exitCode == sessionReadDeadlineExit)
                : ((wait.termSignal == SIGKILL && child.forced) || wait.exitCode == sessionReadDeadlineExit)
            if clock.monotonicMs - child.startedMs >= 1_000 {
                // Owner must explicitly resume; we did eventually see the exact exit.
                traceCleanup("unconfirmed", child, status: status); timeoutCleanup = .ineligible
            } else if !knownDeadlineExit {
                traceCleanup("unexpected-exit", child, status: status); timeoutCleanup = .ineligible
            } else {
                traceCleanup("reaped", child, status: status); timeoutCleanup = .reaped
            }
            return timeoutCleanup
        }
    }

    func timedOutReadCleanup() -> ReadTimeoutCleanup {
        guard let child = timedOutWorker else { return timeoutCleanup }
        return finishTimedOutWorker(child, probeExit(child.pid))
    }

    private func sealWorker() {
        detachChildEventSources()
        progressPage = nil
        pid = 0; ticket = nil; retiringReadTicket = nil; readTrace = nil
        session = false; sessionPolicy = nil; sessionEpoch = nil; idleUntil = 0; launchToken = nil; retirement = nil
        pending.removeAll(keepingCapacity: false); bytes.removeAll(keepingCapacity: false)
    }

    private func reapChildSynchronously(_ child: pid_t, progress: WorkerProgressPage?, snapshotTrace: WorkerReadTrace?) {
        // Kill first even if the provider is blocked inside synchronous AX IPC.
        // waitpid then reaps this exact child; do not merely discard its reply.
        var status: Int32 = 0
        var alreadyExited: pid_t
        repeat { alreadyExited = waitpid(child, &status, WNOHANG) } while alreadyExited < 0 && errno == EINTR
        let forced = alreadyExited == 0
        var reaped = alreadyExited
        if forced {
            kill(child, SIGKILL)
            repeat { reaped = waitpid(child, &status, 0) } while reaped < 0 && errno == EINTR
        }
        if reaped == child {
            CollectorDebugTrace.record("worker-reaped", numbers: ["childPid": Int64(child), "waitStatus": Int64(status)], flags: ["forced": forced])
            // Never read or encode the progress page before the original
            // kill/exact-reap. Stale/invalid pages are diagnostic absence.
            if let snapshotTrace {
                progress?.snapshot(requestId: snapshotTrace.requestId, deadlineMs: snapshotTrace.deadlineMs,
                    childPid: child, nowMs: clock.monotonicMs)?.emit()
            }
        } else {
            timeoutCleanup = .unconfirmed // Do not replace a worker whose exit could not be proved.
            CollectorDebugTrace.record("worker-retire-wait", numbers: ["childPid": Int64(child), "errno": Int64(errno)], stack: true)
        }
    }

    func cancel() {
        let cancelled: ReadHandoffRecord?
        if ticket != nil, let readTrace {
            cancelled = readTrace.cancelled(childPid: pid, at: clock.monotonicMs,
                pendingBytes: pending.count, bufferBytes: bytes.count)
        } else { cancelled = nil }
        defer { cancelled?.emit() } // Seal/close/kill/exact-reap precede new trace IO.
        let child = pid, progress = progressPage, snapshotTrace = readTrace
        let pendingTimedOut = timedOutWorker
        timedOutWorker = nil
        detachTimedOutExitSource()
        sealWorker()
        if let pendingTimedOut {
            reapChildSynchronously(pendingTimedOut.pid, progress: pendingTimedOut.progress, snapshotTrace: pendingTimedOut.diagnostic)
        }
        if child > 0 {
            reapChildSynchronously(child, progress: progress, snapshotTrace: snapshotTrace)
        }
    }

    deinit { cancel() }
}
