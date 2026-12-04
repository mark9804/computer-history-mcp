import Foundation
import Darwin
import HistoryContract
import CollectorCore

/// Event-driven daemon host for the collector control loop.
/// Replaces the 10ms repeating poll timer with `DispatchSourceRead` (stdin &
/// worker stdout), `DispatchSourceWrite` (on-demand stdout & worker stdin),
/// `DispatchSourceProcess(.exit)` (parent & worker exit), and an on-demand
/// single-shot `DispatchSourceTimer` scheduled strictly to `nextWakeDeadlineMs`.
///
/// Every callback between `engine`, `environment`, `worker`, and dispatch
/// sources holds weak references so tearing down `CollectorDaemon` deterministically
/// drops all references without retain cycles.
final class CollectorDaemon {
    let output: BoundedOutput
    let worker: WorkerManager
    let surfaceWorker: SurfaceWorkerManager?
    let environment: NativeEnvironment
    let engine: CollectorEngine
    private let input: InputFrames
    private let clock: CollectorClock
    private let parentPid: pid_t
    private let inputFD: Int32
    private let outputFD: Int32
    private let installSignalSources: Bool

    private var signalSources: [DispatchSourceSignal] = []
    private var parentExitSource: DispatchSourceProcess?
    private var stdinSource: DispatchSourceRead?
    private var stdoutSource: DispatchSourceWrite?
    private var stdoutSourceResumed = false
    private var wakeTimer: DispatchSourceTimer?
    private var exitAt: Int64?
    private var stoppedRunLoop = false
    private var isStepping = false
    private var pendingRestep = false
    private(set) var wakeCount = 0

    init(
        options: CLIOptions,
        executable: String,
        osSessionId: String,
        validator: ContractValidator,
        clock: CollectorClock = SystemCollectorClock(),
        parentPid: pid_t = getppid(),
        inputFD: Int32 = STDIN_FILENO,
        outputFD: Int32 = STDOUT_FILENO,
        eventQueue: DispatchQueue? = .main,
        installSignalSources: Bool = true
    ) {
        self.clock = clock
        self.parentPid = parentPid
        self.inputFD = inputFD
        self.outputFD = outputFD
        self.installSignalSources = installSignalSources

        let output = BoundedOutput(validator: validator, outputFD: outputFD, clock: clock)
        let anchorKeyHex = options.fixture ? "" : AnchorTitleHMAC.generateRandomHexKey()
        let worker = WorkerManager(executable: executable, fixture: options.fixture, scenario: options.scenario, anchorKeyHex: anchorKeyHex, eventQueue: eventQueue, clock: clock)
        let surfaceWorker = options.fixture ? nil : SurfaceWorkerManager(executable: executable, anchorKeyHex: anchorKeyHex, eventQueue: eventQueue, clock: clock)
        let environment = NativeEnvironment(fixture: options.fixture, scenario: options.scenario, worker: worker, surfaceWorker: surfaceWorker, clock: clock)
        let engine = CollectorEngine(
            ownerId: options.owner,
            instanceId: options.instance,
            deviceId: options.device,
            osSessionId: osSessionId,
            desktopId: options.fixture ? "fixture-desktop" : "console-\(osSessionId)",
            fixture: options.fixture,
            environment: environment,
            clock: clock,
            validator: validator
        )
        self.output = output
        self.worker = worker
        self.surfaceWorker = surfaceWorker
        self.environment = environment
        self.engine = engine
        self.input = InputFrames(validator, inputFD: inputFD)

        wireCallbacks()
    }

    deinit {
        teardownSources()
        environment.cancelSurfaceRead()
        environment.cancelRead()
        environment.endMonitoring()
    }

    private func wireCallbacks() {
        engine.emit = { [weak output] frame in output?.enqueue(frame) }
        engine.discardQueuedObservations = { [weak output] in output?.discardObservations() }
        output.onPendingStateChanged = { [weak self] in self?.syncStdoutWriteInterest() }

        environment.desktopEvent = { [weak engine] status, accessible in engine?.desktopChanged(status, accessibility: accessible) }
        environment.secureInputEvent = { [weak engine] in engine?.secureInputDetected() }
        environment.applicationEvent = { [weak engine] hint in engine?.applicationEvent(hint) }
        environment.excludedApplicationEvent = { [weak engine] in engine?.excludedApplicationEvent() }
        environment.inputActivityEvent = { [weak engine] sample in engine?.inputActivity(sample) }
        environment.inputActivityInvalidated = { [weak engine] in engine?.clearInputActivity() }
        environment.inputActivityDisabled = { [weak engine] reason in engine?.inputActivityUnavailable(reason) }
        environment.isEngineRunning = { [weak engine] in engine?.state == "running" }
        environment.onWakeup = { [weak self] in self?.step() }

        worker.completed = { [weak engine] result in engine?.complete(result) }
        worker.dirty = { [weak engine] in engine?.workerDirty() }
        worker.submitDirty = { [weak engine] in engine?.workerSubmitDirty() }
        worker.menuAction = { [weak engine] record in engine?.menuAction(record) }
        worker.menuTracking = { [weak engine] active in engine?.workerMenuTracking(active) }
        worker.readDeadlineReached = { [weak engine] ticket in engine?.workerReadDeadlineReached(ticket) }
        worker.retiringReadDeadlineReached = { [weak engine] ticket in engine?.workerRetiringReadDeadlineReached(ticket) }
        worker.inputDisabled = { [weak engine] reason in engine?.inputSessionUnavailable(reason) }
        worker.secureInput = { [weak engine, weak environment] in
            environment?.noteExternalDesktopBoundary()
            engine?.secureInputDetected()
        }
        worker.onEvent = { [weak self] in self?.step() }

        surfaceWorker?.completed = { [weak engine] response in engine?.completeSurface(response) }
        surfaceWorker?.onEvent = { [weak self] in self?.step() }
    }

    /// Runs the event-driven main loop until `engine.shouldExit` and buffered
    /// stdout frames drain (or the 250ms exit flush ceiling expires).
    func run() -> Int32 {
        guard parentPid > 1 else {
            engine.stop("parent-death")
            output.flush()
            return 70
        }

        installEventSources()
        defer {
            teardownSources()
            environment.cancelSurfaceRead()
            environment.cancelRead()
            environment.endMonitoring()
        }

        // Initial pass: checks parent liveness, drains any already-queued stdin,
        // runs first tick/poll, flushes hello, and arms the next exact timer.
        step()
        if !stoppedRunLoop {
            CFRunLoopRun()
        }
        return output.failed ? 74 : 0
    }

    /// Exposed for deterministic unit tests to drive parent-death and stdin
    /// short-circuit invariants without blocking on `CFRunLoopRun()`.
    func handleParentExitAndDrain(parentAlive: Bool) {
        handleParentExitAndDrain(isParentAlive: { parentAlive })
    }

    func handleParentExitAndDrain(isParentAlive: () -> Bool) {
        if !engine.shouldExit {
            guard isParentAlive() else {
                engine.stop("parent-death")
                cancelStdinSource()
                finishStepAfterEngineMutation()
                return
            }
            let alive = input.drain { [weak self] result in
                guard let self, !self.engine.shouldExit else { return }
                switch result {
                case .valid(let message):
                    let previousRevision = self.engine.policyRevision
                    self.engine.receive(message)
                    // Only apply `maxPending` after `engine.receive` accepts the configure revision.
                    if message["type"] == .string("configure"),
                       self.engine.policyRevision != previousRevision,
                       let max = message["policy"]?["maxPending"]?.numberValue {
                        self.output.maxPending = Int(max)
                    }
                case .invalid(let error):
                    // If parent died mid-frame before EOF, suppress malformed-frame
                    // errors and stop cleanly with `parent-death`.
                    guard isParentAlive() else {
                        self.engine.stop("parent-death")
                        self.cancelStdinSource()
                        return
                    }
                    self.engine.failure(error.code)
                }
            }
            if !alive && !engine.shouldExit {
                engine.stop(isParentAlive() ? "owner-eof" : "parent-death")
            }
            if !engine.shouldExit {
                let liveNow = isParentAlive()
                if !liveNow {
                    engine.stop("parent-death")
                    cancelStdinSource()
                } else {
                    engine.tick(parentAlive: true)
                    if !engine.shouldExit {
                        environment.poll()
                    }
                }
            }
        }
        finishStepAfterEngineMutation()
    }

    private func installEventSources() {
        if installSignalSources {
            for number in [SIGTERM, SIGINT, SIGHUP] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler { [weak self] in
                    self?.engine.stop("signal")
                    self?.step()
                }
                source.resume()
                signalSources.append(source)
            }
        }

        let parentSource = DispatchSource.makeProcessSource(identifier: parentPid, eventMask: .exit, queue: .main)
        parentSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.engine.stop("parent-death")
            self.cancelStdinSource()
            self.step()
        }
        parentSource.resume()
        parentExitSource = parentSource

        let inSource = DispatchSource.makeReadSource(fileDescriptor: inputFD, queue: .main)
        inSource.setEventHandler { [weak self] in
            self?.step()
        }
        inSource.resume()
        stdinSource = inSource

        let outSource = DispatchSource.makeWriteSource(fileDescriptor: outputFD, queue: .main)
        outSource.setEventHandler { [weak self] in
            self?.step()
        }
        stdoutSource = outSource
        stdoutSourceResumed = false
        syncStdoutWriteInterest()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            self?.step()
        }
        timer.resume()
        wakeTimer = timer
    }

    private func syncStdoutWriteInterest() {
        guard let outSource = stdoutSource else { return }
        let wantWrite = !output.empty && !output.failed
        if wantWrite && !stdoutSourceResumed {
            stdoutSourceResumed = true
            outSource.resume()
        } else if !wantWrite && stdoutSourceResumed {
            stdoutSourceResumed = false
            outSource.suspend()
        }
    }

    private func cancelStdinSource() {
        if let inSource = stdinSource {
            inSource.cancel()
            stdinSource = nil
        }
    }

    private func teardownSources() {
        for source in signalSources { source.cancel() }
        signalSources.removeAll()
        if let parentSource = parentExitSource {
            parentSource.cancel()
            parentExitSource = nil
        }
        cancelStdinSource()
        if let outSource = stdoutSource {
            if !stdoutSourceResumed {
                outSource.resume()
                stdoutSourceResumed = true
            }
            outSource.cancel()
            stdoutSource = nil
            stdoutSourceResumed = false
        }
        if let timer = wakeTimer {
            timer.cancel()
            wakeTimer = nil
        }
    }

    func step() {
        if isStepping {
            pendingRestep = true
            return
        }
        isStepping = true
        defer { isStepping = false }
        repeat {
            pendingRestep = false
            wakeCount += 1
            handleParentExitAndDrain(isParentAlive: { [parentPid] in getppid() == parentPid })
        } while pendingRestep && !stoppedRunLoop
    }

    private func finishStepAfterEngineMutation() {
        if engine.shouldExit {
            cancelStdinSource()
        }
        output.flush()
        if output.failed {
            engine.stop("stdout-backpressure")
            cancelStdinSource()
        }
        if engine.shouldExit {
            if exitAt == nil { exitAt = clock.monotonicMs + 250 }
            if output.empty || output.failed || clock.monotonicMs >= exitAt! {
                stoppedRunLoop = true
                CFRunLoopStop(CFRunLoopGetMain())
                return
            }
        }
        syncStdoutWriteInterest()
        scheduleNextWakeTimer()
    }

    func nextWakeDeadlineMs() -> Int64? {
        var next: Int64?
        func consider(_ deadline: Int64?) {
            guard let deadline else { return }
            if let existing = next { next = min(existing, deadline) } else { next = deadline }
        }
        if engine.shouldExit {
            consider(exitAt)
            consider(output.backpressureDeadlineMs)
            return next
        }
        consider(engine.nextWakeDeadlineMs)
        consider(environment.nextWakeDeadlineMs)
        consider(output.backpressureDeadlineMs)
        return next
    }

    private func scheduleNextWakeTimer() {
        guard let timer = wakeTimer else { return }
        guard let deadline = nextWakeDeadlineMs() else {
            timer.schedule(deadline: .distantFuture, repeating: .never)
            return
        }
        let now = clock.monotonicMs
        let delayMs = max(1, deadline - now)
        let leewayMs = delayMs <= 50 ? 2 : 5
        timer.schedule(
            deadline: .now() + .milliseconds(Int(min(delayMs, Int64(Int32.max)))),
            repeating: .never,
            leeway: .milliseconds(leewayMs)
        )
    }
}
