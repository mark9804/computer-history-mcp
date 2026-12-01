import Foundation

/// Unified budget metering AX queries, text code units, and monotonic deadlines.
public struct ReadBudget: Equatable {
    public static let defaultFinalValidationReserveCalls = 32
    public static let defaultFinalValidationReserveMs: Int64 = AXPhaseBudget.surfaceExplorationReserveMs
    public static let minimumExplorationWindowMs: Int64 = AXPhaseBudget.minimumSurfaceExplorationWindowMs

    public let deadlineMs: Int64
    public let finalValidationReserveMs: Int64
    public let maxCalls: Int
    public let validationReserveCalls: Int
    public let maxTextUnits: Int

    public private(set) var calls = 0
    public private(set) var textUnits = 0
    public private(set) var textViolated = false
    public private(set) var isFinalValidation = false

    public init(
        deadlineMs: Int64 = Int64.max,
        finalValidationReserveMs: Int64 = Self.defaultFinalValidationReserveMs,
        maxCalls: Int = 768,
        validationReserveCalls: Int = Self.defaultFinalValidationReserveCalls,
        maxTextUnits: Int = 8192
    ) {
        self.deadlineMs = deadlineMs
        self.finalValidationReserveMs = max(0, finalValidationReserveMs)
        self.maxCalls = min(2048, max(1, maxCalls))
        self.validationReserveCalls = min(max(0, validationReserveCalls), self.maxCalls)
        self.maxTextUnits = min(8192, max(0, maxTextUnits))
    }

    public var explorationDeadlineMs: Int64 {
        deadlineMs == Int64.max ? Int64.max : deadlineMs - finalValidationReserveMs
    }

    public var activeDeadlineMs: Int64 {
        isFinalValidation ? deadlineMs : explorationDeadlineMs
    }

    public var activeCallLimit: Int {
        isFinalValidation ? maxCalls : max(0, maxCalls - validationReserveCalls)
    }

    public var remainingCalls: Int {
        max(0, activeCallLimit - calls)
    }

    public var remainingTextUnits: Int {
        textViolated ? 0 : max(0, maxTextUnits - textUnits)
    }

    public func hasExplorationHeadroom(nowMs: Int64) -> Bool {
        guard !textViolated, remainingCalls > 0 else { return false }
        if explorationDeadlineMs == Int64.max { return nowMs >= 0 }
        let minimum = finalValidationReserveMs > 0 ? Self.minimumExplorationWindowMs : 1
        return nowMs >= 0 && explorationDeadlineMs - nowMs >= minimum
    }

    @discardableResult
    public mutating func consumeCalls(_ count: Int = 1, nowMs: Int64) -> Bool {
        guard count > 0, !textViolated, nowMs < activeDeadlineMs, calls <= activeCallLimit - count else {
            return false
        }
        calls += count
        return true
    }

    @discardableResult
    public mutating func consumeText(_ units: Int, requested: Int? = nil) -> Bool {
        guard !textViolated else { return false }
        guard units >= 0,
              requested.map({ $0 >= 0 && units <= $0 }) != false,
              units <= maxTextUnits - textUnits else {
            textViolated = true
            textUnits = maxTextUnits + 1
            return false
        }
        textUnits += units
        return true
    }

    public mutating func beginFinalValidation() {
        isFinalValidation = true
    }

    /// Charges calls spent in a scoped child budget (such as surface traversal)
    /// back into the owning window-sampling budget without resetting totals.
    public mutating func recordExternalCalls(_ count: Int) {
        guard count > 0 else { return }
        calls = min(maxCalls, calls + count)
    }

    /// Transitions an active budget into hard final validation with a fresh
    /// hard deadline while preserving cumulative calls and text accounting.
    public func transitioningToFinalValidation(hardDeadlineMs: Int64) -> ReadBudget {
        var next = ReadBudget(
            deadlineMs: hardDeadlineMs,
            finalValidationReserveMs: 0,
            maxCalls: maxCalls,
            validationReserveCalls: 0,
            maxTextUnits: maxTextUnits
        )
        next.calls = calls
        next.textUnits = textUnits
        next.textViolated = textViolated
        next.isFinalValidation = true
        return next
    }
}
