import Darwin
import Foundation
import HostCore

/// Owns a single duplicated non-blocking pipe read FD on a dedicated serial `DispatchQueue`.
/// `Darwin.close(fd)` runs exclusively in `DispatchSourceRead`'s cancel handler, guaranteeing
/// zero cross-thread FD close races, zero `NSFileHandleOperationException` crashes, and
/// complete line-buffered EOF draining on child exit.
private final class PipeLogReader: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let writer: BoundedLogWriter
    private let source: DispatchSourceRead
    private var accumulator = LineBufferedLogAccumulator()
    private var cancelled = false

    init?(takingReadHandle handle: FileHandle, writer: BoundedLogWriter, label: String, onFinished: @escaping @Sendable () -> Void) {
        let dupFd = dup(handle.fileDescriptor)
        try? handle.close()
        guard dupFd >= 0 else { return nil }

        _ = fcntl(dupFd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(dupFd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(dupFd, F_SETFL, flags | O_NONBLOCK)
        }

        let serialQueue = DispatchQueue(label: "com.computer-history.mcp.host.pipe.\(label)")
        let readSource = DispatchSource.makeReadSource(fileDescriptor: dupFd, queue: serialQueue)
        self.fd = dupFd
        self.queue = serialQueue
        self.writer = writer
        self.source = readSource

        readSource.setEventHandler { [weak self] in
            self?.drainAvailable()
        }
        readSource.setCancelHandler {
            _ = Darwin.close(dupFd)
            onFinished()
        }
        readSource.resume()
    }

    deinit {
        source.cancel()
    }

    func cancel() {
        queue.async {
            self.cancelOnQueue()
        }
    }

    func cancelAndDrain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.cancelOnQueue()
                continuation.resume()
            }
        }
    }

    private func drainAvailable() {
        guard !cancelled else { return }
        if drainNonBlocking(maxBytes: nil) {
            // EOF or read error: flush partial trailing line and cancel immediately to prevent EV_EOF spin.
            cancelOnQueue(drainFirst: false)
        }
    }

    /// Reads currently available bytes from the non-blocking pipe FD.
    /// Returns `true` if EOF or a fatal read error was reached, `false` on `EAGAIN` or cap reached.
    private func drainNonBlocking(maxBytes: Int?) -> Bool {
        var buf = [UInt8](repeating: 0, count: 4096)
        var totalRead = 0

        while true {
            if let maxBytes, totalRead >= maxBytes {
                return false
            }
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if n > 0 {
                totalRead += n
                let lines = accumulator.append(Data(buf.prefix(n)))
                for line in lines {
                    writer.append(rawText: line)
                }
                continue
            }
            if n == 0 {
                return true
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                return false
            }
            return true
        }
    }

    private func cancelOnQueue(drainFirst: Bool = true) {
        guard !cancelled else { return }
        cancelled = true
        if drainFirst {
            // Drain any remaining kernel-buffered exit logs without blocking (bounded for safety).
            _ = drainNonBlocking(maxBytes: 262_144)
        }
        if let trailing = accumulator.flushRemaining() {
            writer.append(rawText: trailing)
        }
        source.cancel()
    }
}

@MainActor
final class NodeWorkerSupervisor {
    private let paths: HostBundlePaths
    private let options: HostLaunchOptions
    private let logWriter: BoundedLogWriter
    private let onStateChange: @MainActor (WorkerRuntimeState) -> Void

    private var restartPolicy = SupervisorRestartPolicy()
    private var currentProcess: Process?
    private var currentLifelineWriteHandle: FileHandle?
    private var activeReaders: [UUID: PipeLogReader] = [:]
    private var runGeneration: UInt64 = 0
    private var respawnTask: Task<Void, Never>?
    private var shuttingDown = false
    private var shutdownContinuations: [CheckedContinuation<Void, Never>] = []

    private(set) var workerState: WorkerRuntimeState = .starting {
        didSet {
            if oldValue != workerState {
                onStateChange(workerState)
            }
        }
    }

    init(
        paths: HostBundlePaths,
        options: HostLaunchOptions,
        logWriter: BoundedLogWriter,
        onStateChange: @escaping @MainActor (WorkerRuntimeState) -> Void
    ) {
        self.paths = paths
        self.options = options
        self.logWriter = logWriter
        self.onStateChange = onStateChange
    }

    func start() {
        guard !shuttingDown, currentProcess == nil else { return }
        respawnTask?.cancel()
        respawnTask = nil
        spawnWorker()
    }

    func manualRestart() {
        guard !shuttingDown else { return }
        respawnTask?.cancel()
        respawnTask = nil
        restartPolicy.resetManualRestart()
        if currentProcess == nil {
            spawnWorker()
        }
    }

    private func closeLifeline() {
        try? currentLifelineWriteHandle?.close()
        currentLifelineWriteHandle = nil
    }

    func shutdown(graceTimeoutSeconds: TimeInterval = 4.0) async {
        shuttingDown = true
        respawnTask?.cancel()
        respawnTask = nil
        closeLifeline()

        if let child = currentProcess {
            let pid = child.processIdentifier
            let expectedGen = runGeneration
            if child.isRunning {
                child.terminate()
                let killTask = Task { @MainActor [weak self] in
                    let nanos = UInt64(max(0.1, graceTimeoutSeconds) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                    guard !Task.isCancelled, let self, self.runGeneration == expectedGen,
                          let active = self.currentProcess, active.isRunning else {
                        return
                    }
                    self.logWriter.append(rawText: "[host] node worker pid \(pid) did not exit within grace window; sending SIGKILL\n")
                    _ = kill(pid, SIGKILL)
                }

                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if self.currentProcess == nil {
                        continuation.resume()
                    } else {
                        self.shutdownContinuations.append(continuation)
                    }
                }
                killTask.cancel()
            } else {
                currentProcess = nil
            }
        }

        // Drain and cancel any remaining pipe readers so final exit output is flushed before termination.
        let readers = Array(activeReaders.values)
        for reader in readers {
            await reader.cancelAndDrain()
        }
    }

    private func spawnWorker() {
        guard !shuttingDown else { return }
        do {
            try SingleInstanceLock.ensureSafeDataDirectory(options.dataDir)
        } catch {
            logWriter.append(rawText: "[host] failed to prepare data directory: \(error)\n")
            workerState = .faulted
            return
        }

        let process = Process()
        // Spawn Node directly via Foundation.Process (no setsid/open) so macOS TCC responsible_pid stays pinned to ComputerHistoryHost.app.
        process.executableURL = URL(fileURLWithPath: paths.nodeExecutablePath)
        var args = [
            paths.cliScriptPath,
            "serve",
            "--worker",
            "--port", String(options.port),
            "--data-dir", options.dataDir,
        ]
        if options.debugTrace {
            args.append("--debug-trace")
        }
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: options.dataDir)
        process.environment = HostBundlePaths.childEnvironment(
            parentEnv: ProcessInfo.processInfo.environment,
            paths: paths,
            dataDir: options.dataDir
        )

        closeLifeline()
        let lifelinePipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        // Keep a parent-owned stdin pipe open for the worker's lifetime: if the host is
        // SIGKILLed, the kernel immediately closes the write end and delivers EOF so Node exits.
        process.standardInput = lifelinePipe.fileHandleForReading
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutReaderId = UUID()
        let stderrReaderId = UUID()
        let stdoutReader = PipeLogReader(takingReadHandle: stdoutPipe.fileHandleForReading, writer: logWriter, label: "stdout") { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeReaders.removeValue(forKey: stdoutReaderId)
            }
        }
        let stderrReader = PipeLogReader(takingReadHandle: stderrPipe.fileHandleForReading, writer: logWriter, label: "stderr") { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeReaders.removeValue(forKey: stderrReaderId)
            }
        }
        if let stdoutReader {
            activeReaders[stdoutReaderId] = stdoutReader
        }
        if let stderrReader {
            activeReaders[stderrReaderId] = stderrReader
        }

        runGeneration &+= 1
        let gen = runGeneration
        process.terminationHandler = { [weak self] terminated in
            let exitCode = terminated.terminationStatus
            let bySignal = terminated.terminationReason == .uncaughtSignal
            Task { @MainActor [weak self] in
                self?.handleChildExit(generation: gen, exitCode: exitCode, terminatedBySignal: bySignal)
            }
        }

        currentProcess = process
        workerState = .starting

        do {
            try process.run()
            // Close parent-side read end of stdin lifeline and write ends of stdout/stderr immediately.
            try? lifelinePipe.fileHandleForReading.close()
            currentLifelineWriteHandle = lifelinePipe.fileHandleForWriting
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            restartPolicy.recordStart(atMs: Self.monotonicNowMs())
            workerState = .running
            logWriter.append(rawText: "[host] started node worker pid \(process.processIdentifier) on 127.0.0.1:\(options.port)\n")
        } catch {
            try? lifelinePipe.fileHandleForReading.close()
            try? lifelinePipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            stdoutReader?.cancel()
            stderrReader?.cancel()
            currentProcess = nil
            logWriter.append(rawText: "[host] failed to launch node worker: \(error.localizedDescription)\n")
            handleChildExit(generation: gen, exitCode: 127, terminatedBySignal: false)
        }
    }

    private func handleChildExit(generation: UInt64, exitCode: Int32, terminatedBySignal: Bool) {
        guard generation == runGeneration else { return }

        // Readers drain remaining buffered output naturally to EOF and self-cancel safely on their serial queues.
        closeLifeline()
        currentProcess = nil

        if !shutdownContinuations.isEmpty {
            let pending = shutdownContinuations
            shutdownContinuations.removeAll()
            for cont in pending {
                cont.resume()
            }
        }

        let decision = restartPolicy.decideOnExit(
            exitCode: exitCode,
            terminatedBySignal: terminatedBySignal,
            atMs: Self.monotonicNowMs(),
            shuttingDown: shuttingDown
        )

        switch decision {
        case .stop:
            logWriter.append(rawText: "[host] node worker stopped cleanly (code=\(exitCode), signal=\(terminatedBySignal))\n")
            return

        case .respawnAfter(let delayMs):
            workerState = .starting
            if delayMs == 0 {
                logWriter.append(rawText: "[host] node worker requested restart (exit 75); respawning immediately\n")
                spawnWorker()
            } else {
                logWriter.append(rawText: "[host] node worker exited unexpectedly (code=\(exitCode), signal=\(terminatedBySignal)); respawning in \(delayMs)ms\n")
                respawnTask?.cancel()
                respawnTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    guard !Task.isCancelled, let self, !self.shuttingDown else { return }
                    self.spawnWorker()
                }
            }

        case .faulted(let code, let bySignal):
            workerState = .faulted
            logWriter.append(rawText: "[host] node worker entered crash-loop fault state (code=\(code), signal=\(bySignal))\n")
        }
    }

    private static func monotonicNowMs() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000)
    }
}
