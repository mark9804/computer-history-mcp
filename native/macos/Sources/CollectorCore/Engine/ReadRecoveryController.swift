import Foundation

/// Active state for one bounded read-timeout recovery attempt.
struct ReadRecoveryState: Equatable {
    let attempt: Int
    let started: Int64
    var reapStarted: Int64
    var due: Int64
    let requestId: Int64?
    var reaped: Bool
    let ineligibleReason: String?

    init(
        attempt: Int,
        started: Int64,
        due: Int64,
        requestId: Int64?,
        reaped: Bool = false,
        ineligibleReason: String? = nil,
        reapStarted: Int64? = nil
    ) {
        self.attempt = attempt
        self.started = started
        self.reapStarted = reapStarted ?? started
        self.due = due
        self.requestId = requestId
        self.reaped = reaped
        self.ineligibleReason = ineligibleReason
    }
}

/// Pure-value controller governing the sliding 60s / 3-attempt read-timeout
/// recovery budget, exponential cooldown calculation, and exact-reap evaluation.
struct ReadRecoveryController {
    static let windowMs: Int64 = 60_000
    static let maxAttemptsPerWindow = 3
    static let reapTimeoutMs: Int64 = 1_000
    static let maxBackoffMs: Int64 = 30_000

    enum CleanupDecision: Equatable {
        case markReaped
        case alreadyReaped
        case waiting
        case block(cause: String, reason: String)
    }

    /// Sliding monotonic timestamps of recovery attempts; never reset by
    /// successful replies or application changes.
    private(set) var attempts: [Int64] = []

    mutating func pruneAndCheckExhausted(now: Int64) -> Bool {
        attempts.removeAll { now - $0 >= Self.windowMs }
        return attempts.count >= Self.maxAttemptsPerWindow
    }

    mutating func beginAttempt(
        now: Int64,
        reconciliationSpacing: Int64,
        requestId: Int64?,
        ineligibleReason: String? = nil
    ) -> (recovery: ReadRecoveryState, delay: Int64) {
        attempts.append(now)
        let attempt = attempts.count
        let delay = min(Self.maxBackoffMs, max(reconciliationSpacing, Int64(1_000 << (attempt - 1))))
        let recovery = ReadRecoveryState(attempt: attempt, started: now, due: now + delay, requestId: requestId, ineligibleReason: ineligibleReason)
        return (recovery, delay)
    }

    func evaluateCleanup(_ cleanup: ReadTimeoutCleanup, recovery: ReadRecoveryState, now: Int64) -> CleanupDecision {
        switch cleanup {
        case .reaped where now - recovery.reapStarted < Self.reapTimeoutMs:
            return recovery.reaped ? .alreadyReaped : .markReaped
        case .awaitingExit where now - recovery.reapStarted < Self.reapTimeoutMs:
            return .waiting
        case .reaped, .awaitingExit, .unconfirmed:
            return .block(cause: "worker-exit-unconfirmed", reason: "worker-exit-unconfirmed")
        case .ineligible:
            return .block(cause: "worker-ineligible", reason: recovery.ineligibleReason ?? "read-timeout-unrecoverable")
        }
    }

    static func correlationRequestId(forCause cause: String) -> String {
        if ["desktop", "secure-input", "accessibility"].contains(cause) { return "desktop" }
        if ["input-permission", "input-listener"].contains(cause) { return "input" }
        return "read-recovery"
    }

    static func trace(_ phase: String, _ outcome: String, _ recovery: ReadRecoveryState, now: Int64, delay: Int64? = nil) {
        guard CollectorDebugTrace.enabled else { return }
        var numbers: [String: Int64] = [
            "attempt": Int64(recovery.attempt),
            "elapsedMs": min(Int64(Int32.max), max(0, now - recovery.started)),
        ]
        if let delay { numbers["delayMs"] = delay }
        if let requestId = recovery.requestId { numbers["requestId"] = requestId }
        CollectorDebugTrace.record("engine-read-recovery", numbers: numbers, strings: ["phase": phase, "outcome": outcome])
    }
}
