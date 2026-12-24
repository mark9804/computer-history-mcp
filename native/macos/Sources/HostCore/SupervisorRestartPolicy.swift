import Foundation

public enum RestartDecision: Sendable, Equatable {
    case stop
    case respawnAfter(delayMs: Int64)
    case faulted(exitCode: Int32, terminatedBySignal: Bool)
}

/// Deterministic restart and crash-loop backoff policy for the supervised Node `--worker`.
public struct SupervisorRestartPolicy: Sendable, Equatable {
    public static let restartExitCode: Int32 = 75
    public static let backoffScheduleMs: [Int64] = [1_000, 2_000, 4_000, 8_000, 15_000]
    public static let healthyUptimeResetMs: Int64 = 30_000
    // Wide enough for 9 consecutive crashes spaced by backoffScheduleMs (~75s) to latch faulted.
    public static let crashWindowMs: Int64 = 120_000
    public static let maxCrashesInWindow: Int = 8

    public private(set) var lastStartMs: Int64?
    public private(set) var consecutiveFailures: Int = 0
    public private(set) var crashTimestampsMs: [Int64] = []
    public private(set) var isFaulted: Bool = false

    public init() {}

    public mutating func recordStart(atMs: Int64) {
        lastStartMs = atMs
    }

    public mutating func decideOnExit(
        exitCode: Int32,
        terminatedBySignal: Bool,
        atMs: Int64,
        shuttingDown: Bool
    ) -> RestartDecision {
        if shuttingDown {
            return .stop
        }

        // Exit code 75 (RESTART_EXIT_CODE) is a planned server reload; respawn immediately.
        if !terminatedBySignal && exitCode == Self.restartExitCode {
            return .respawnAfter(delayMs: 0)
        }

        if let started = lastStartMs, atMs - started >= Self.healthyUptimeResetMs {
            consecutiveFailures = 0
        }

        let cutoff = atMs - Self.crashWindowMs
        crashTimestampsMs.removeAll { $0 < cutoff }
        crashTimestampsMs.append(atMs)

        if crashTimestampsMs.count > Self.maxCrashesInWindow {
            isFaulted = true
            return .faulted(exitCode: exitCode, terminatedBySignal: terminatedBySignal)
        }

        consecutiveFailures += 1
        let scheduleIndex = min(consecutiveFailures - 1, Self.backoffScheduleMs.count - 1)
        return .respawnAfter(delayMs: Self.backoffScheduleMs[scheduleIndex])
    }

    public mutating func resetManualRestart() {
        isFaulted = false
        consecutiveFailures = 0
        crashTimestampsMs.removeAll(keepingCapacity: false)
    }
}
