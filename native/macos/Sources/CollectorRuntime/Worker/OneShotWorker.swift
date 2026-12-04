import Foundation
import Darwin
import AppKit
import ApplicationServices
import Carbon
import CollectorCore
import HistoryContract

/// One-shot AX worker subprocess entrypoint (`--ax-worker` without `--session-worker`).
/// Uses an event-driven parent-exit source plus a single-shot 5.5s watchdog timer
/// instead of a 20ms polling loop.
func runWorker(_ options: CLIOptions) -> Int32 {
    if options.sessionWorker { return runSessionWorker(options) }
    if options.surfaceWorker { return runSurfaceWorker(options) }
    guard let parent = options.parentPid, parent > 1, getppid() == parent else { _exit(70) }
    let clock = SystemCollectorClock()
    let watchdogQueue = DispatchQueue(label: "computer-history.oneshot-watchdog", qos: .userInitiated)
    // Event-driven parent-death monitor plus one hard ceiling timer so even a
    // hard-killed parent never leaves an AX child alive.
    let parentExitSource = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: watchdogQueue)
    parentExitSource.setEventHandler { _exit(70) }
    parentExitSource.resume()
    if getppid() != parent { _exit(70) }
    let watchdogTimer = DispatchSource.makeTimerSource(queue: watchdogQueue)
    watchdogTimer.schedule(deadline: .now() + .milliseconds(5_500), repeating: .never, leeway: .milliseconds(5))
    watchdogTimer.setEventHandler { _exit(70) }
    watchdogTimer.resume()
    defer {
        parentExitSource.cancel()
        watchdogTimer.cancel()
    }

    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while !buffer.contains(10) {
        let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
        let readError = errno
        if n < 0 && readError == EINTR { continue }
        guard n > 0, buffer.count + n <= 65_536 else { return 64 }
        buffer.append(contentsOf: chunk.prefix(n))
    }
    guard buffer.last == 10, !buffer.dropLast().contains(10),
          let parsed = try? JSONValue.parse(Data(buffer.dropLast())),
          let request = try? JSONDecoder().decode(ReadTicket.self, from: parsed.canonicalData()),
          request.token == ProcessInfo.processInfo.environment["COMPUTER_HISTORY_WORKER_TOKEN"],
          request.policy.enabled, request.policy.hasValidTextSettings,
          request.policy.maxTextCodeUnits >= 1, request.policy.maxTextCodeUnits <= 8192,
          request.deadlineMonotonicMs > clock.monotonicMs, request.deadlineMonotonicMs - clock.monotonicMs <= 5_000 else { return 64 }
    if options.fixture && options.scenario == "workerhang" { while true { pause() } }
    func failure(_ reason: String, _ code: ReadDiagnostic.Code) -> ReadResult {
        ReadResult(token: request.token, reason: reason, diagnostic: ReadDiagnostic(code: code),
                   captureStartMs: clock.unixMs, captureEndMs: clock.unixMs)
    }
    let result: ReadResult
    if options.fixture {
        result = BoundedTextReader().read(ticket: request, provider: SyntheticFieldProvider(options.scenario), clock: clock)
    } else {
        let assessment = desktopAssessment()
        if assessment.isSecureInputOnly || IsSecureEventInputEnabled() {
            result = failure("secure-input-active", .secureField)
        } else if assessment.desktopStatus != .unlocked {
            result = failure("desktop-unavailable", .desktopUnavailable)
        } else if !AXIsProcessTrusted() {
            result = failure("permission-denied", .accessibilityDenied)
        } else if let running = NSWorkspace.shared.frontmostApplication, let applicationId = running.bundleIdentifier {
            if case let .denied(reason, code) = ApplicationPolicy.evaluate(applicationId, policy: request.policy) {
                result = failure(reason, code)
            } else if !AppIdentityGate.permittedApplication(running, policy: request.policy) {
                result = failure("policy-boundary", .browserExcluded)
            } else if let app = AppIdentityGate.identity(running) {
                let adapter = AppAdapterRegistry.shared.adapter(for: app.applicationId)
                let provider = AXFieldProvider(
                    expected: app,
                    timeoutMs: request.policy.readTimeoutMs,
                    policy: request.policy,
                    adapter: adapter,
                    privateState: AppIdentityGate.privateState(for: running)
                )
                var secureInputTriggered = false
                provider.secureInput = { secureInputTriggered = true }
                provider.deadlineMonotonicMs = request.deadlineMonotonicMs
                var read = BoundedTextReader().read(ticket: request, provider: provider, clock: clock, staticTextProbe: adapter.spec.staticTextProbe)
                if secureInputTriggered || IsSecureEventInputEnabled() {
                    result = failure("secure-input-active", .secureField)
                } else if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                    result = failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
                } else if provider.field == nil {
                    if !provider.shouldBlockPrivateWindows {
                        if provider.app != nil && read.diagnostic?.code != .secureField &&
                           read.diagnostic?.code != .focusChanged &&
                           read.reason != "application-excluded" && read.reason != "policy-boundary" {
                            read.nonPrivateWindowVerified = true
                        }
                        result = read
                    } else if request.policy.inputActivity == true, clock.monotonicMs < request.deadlineMonotonicMs {
                        switch provider.checkForegroundBrowserWindowPrivacy() {
                        case .verifiedNormal:
                            if clock.monotonicMs >= request.deadlineMonotonicMs {
                                result = failure("stale", .readDeadline)
                            } else {
                                read.nonPrivateWindowVerified = true
                                result = read
                            }
                        case .privateOrSensitive(let isPrivate):
                            result = failure("policy-boundary", isPrivate ? .browserExcluded : .secureField)
                        case .inconclusive:
                            result = clock.monotonicMs >= request.deadlineMonotonicMs
                                ? failure("stale", .readDeadline)
                                : read
                        }
                    } else {
                        result = read
                    }
                } else {
                    if read.application != nil { read.privateState = provider.privateState }
                    if read.diagnostic?.code != .secureField && read.diagnostic?.code != .focusChanged &&
                       read.reason != "application-excluded" {
                        read.nonPrivateWindowVerified = true
                    }
                    result = read
                }
            } else { result = failure("policy-boundary", .applicationUnavailable) }
        } else {
            result = failure("policy-boundary", .applicationUnavailable)
        }
    }
    let carriesMaterial = result.application != nil || result.text != nil || result.surface != nil || result.selection != nil || result.nonPrivateWindowVerified == true
    guard getppid() == parent, clock.monotonicMs < request.deadlineMonotonicMs,
          options.fixture || !carriesMaterial || (desktopStatus() == .unlocked && !IsSecureEventInputEnabled() && AXIsProcessTrusted()),
          var encoded = try? JSONEncoder().encode(result), encoded.count < 65_535 else { return 70 }
    encoded.append(10)
    // Worker output may block only until parent shutdown/deadline watchdog.
    var offset = 0
    while offset < encoded.count {
        let (count, writeError): (Int, Int32) = encoded.withUnsafeBytes {
            let n = Darwin.write(STDOUT_FILENO, $0.baseAddress!.advanced(by: offset), $0.count - offset)
            return (n, errno)
        }
        if count > 0 { offset += count }
        else if count < 0 && writeError == EINTR { continue }
        else { return 74 }
    }
    return 0
}
