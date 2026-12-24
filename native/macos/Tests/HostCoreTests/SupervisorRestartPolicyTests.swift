import XCTest
@testable import HostCore

final class SupervisorRestartPolicyTests: XCTestCase {
    func testExit75RespawnsImmediatelyWithoutCountingAsCrash() {
        var policy = SupervisorRestartPolicy()
        var now: Int64 = 1_000
        for _ in 0..<20 {
            policy.recordStart(atMs: now)
            now += 100
            let decision = policy.decideOnExit(exitCode: 75, terminatedBySignal: false, atMs: now, shuttingDown: false)
            XCTAssertEqual(decision, .respawnAfter(delayMs: 0))
            XCTAssertFalse(policy.isFaulted)
            XCTAssertTrue(policy.crashTimestampsMs.isEmpty)
        }
    }

    func testExponentialBackoffUptimeResetAndCrashLoopFault() {
        var policy = SupervisorRestartPolicy()
        var now: Int64 = 10_000

        // First 6 rapid crashes follow [1s, 2s, 4s, 8s, 15s, 15s].
        let expectedDelays: [Int64] = [1_000, 2_000, 4_000, 8_000, 15_000, 15_000]
        for expected in expectedDelays {
            policy.recordStart(atMs: now)
            now += 500
            XCTAssertEqual(
                policy.decideOnExit(exitCode: 1, terminatedBySignal: false, atMs: now, shuttingDown: false),
                .respawnAfter(delayMs: expected)
            )
        }

        // Healthy uptime >= 30s resets consecutive backoff back to 1s.
        policy.recordStart(atMs: now)
        now += 35_000
        XCTAssertEqual(
            policy.decideOnExit(exitCode: 1, terminatedBySignal: false, atMs: now, shuttingDown: false),
            .respawnAfter(delayMs: 1_000)
        )

        // Fresh crash storm (> 8 crashes within 60s) latches faulted state.
        var storm = SupervisorRestartPolicy()
        var t: Int64 = 100_000
        for _ in 0..<8 {
            storm.recordStart(atMs: t)
            t += 1_000
            let decision = storm.decideOnExit(exitCode: 2, terminatedBySignal: false, atMs: t, shuttingDown: false)
            if case .respawnAfter = decision {
                // Expected for crashes 1..8.
            } else {
                XCTFail("Expected respawn before exceeding maxCrashesInWindow")
            }
        }
        storm.recordStart(atMs: t)
        t += 1_000
        XCTAssertEqual(
            storm.decideOnExit(exitCode: 2, terminatedBySignal: false, atMs: t, shuttingDown: false),
            .faulted(exitCode: 2, terminatedBySignal: false)
        )
        XCTAssertTrue(storm.isFaulted)

        storm.resetManualRestart()
        XCTAssertFalse(storm.isFaulted)
        storm.recordStart(atMs: t)
        XCTAssertEqual(
            storm.decideOnExit(exitCode: 1, terminatedBySignal: false, atMs: t + 100, shuttingDown: false),
            .respawnAfter(delayMs: 1_000)
        )
    }

    func testShuttingDownAlwaysStops() {
        var policy = SupervisorRestartPolicy()
        policy.recordStart(atMs: 0)
        XCTAssertEqual(
            policy.decideOnExit(exitCode: 75, terminatedBySignal: false, atMs: 100, shuttingDown: true),
            .stop
        )
        XCTAssertEqual(
            policy.decideOnExit(exitCode: 1, terminatedBySignal: true, atMs: 200, shuttingDown: true),
            .stop
        )
    }

    func testBackoffSpacedCrashStormLatchesFaultedState() {
        var policy = SupervisorRestartPolicy()
        var now: Int64 = 10_000
        for attempt in 1...8 {
            policy.recordStart(atMs: now)
            now += 200
            let decision = policy.decideOnExit(exitCode: 1, terminatedBySignal: false, atMs: now, shuttingDown: false)
            if case .respawnAfter(let delayMs) = decision {
                now += delayMs
            } else {
                XCTFail("Expected respawnAfter on attempt \(attempt)")
            }
        }
        policy.recordStart(atMs: now)
        now += 200
        XCTAssertEqual(
            policy.decideOnExit(exitCode: 1, terminatedBySignal: false, atMs: now, shuttingDown: false),
            .faulted(exitCode: 1, terminatedBySignal: false)
        )
        XCTAssertTrue(policy.isFaulted)
    }
}
