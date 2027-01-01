import Foundation

/// Algebraic pause sub-states making mutually exclusive pause semantics
/// (user/fault latch, transient desktop lock, Secure Input interval, and
/// bounded read-timeout recovery) unrepresentable in combination.
enum PauseMode: Equatable {
    /// Explicit owner pause, listener/policy fault, or exhausted recovery.
    /// Only an explicit owner `resume` (or `configure`) can leave this state.
    case latched(primaryReason: String?)
    /// Temporary OS desktop/session lock boundary (`screen-locked`,
    /// `desktop-lock-transition`, `console-unavailable`, etc.); tears down
    /// listeners on lock and automatically rebuilds them on verified unlock
    /// with Accessibility and Input Monitoring still granted.
    case transientDesktop(primaryReason: String?)
    /// Privacy interval while Secure Input is active; automatically resumes
    /// once Secure Input clears and any worker retirement finishes.
    case secureInput
    /// Bounded read-timeout recovery waiting for exact child reap and cooldown.
    case readRecovery(ReadRecoveryState, primaryReason: String?)

    var blocksStart: Bool {
        switch self {
        case .latched, .readRecovery: return true
        case .transientDesktop, .secureInput: return false
        }
    }

    var isLatched: Bool {
        if case .latched = self { return true }
        return false
    }

    var isTransientDesktop: Bool {
        if case .transientDesktop = self { return true }
        return false
    }

    var isSecureInput: Bool {
        if case .secureInput = self { return true }
        return false
    }

    var recoveryState: ReadRecoveryState? {
        if case .readRecovery(let state, _) = self { return state }
        return nil
    }

    var primaryReason: String? {
        switch self {
        case .latched(let reason),
             .transientDesktop(let reason),
             .readRecovery(_, let reason):
            return reason
        case .secureInput:
            return nil
        }
    }

    func withPrimaryReason(_ reason: String) -> PauseMode {
        switch self {
        case .latched: return .latched(primaryReason: reason)
        case .transientDesktop: return .transientDesktop(primaryReason: reason)
        case .readRecovery(let state, _): return .readRecovery(state, primaryReason: reason)
        case .secureInput: return .secureInput
        }
    }

    func updatingRecovery(_ update: (inout ReadRecoveryState) -> Void) -> PauseMode {
        guard case .readRecovery(var state, let primary) = self else { return self }
        update(&state)
        return .readRecovery(state, primaryReason: primary)
    }
}

/// Explicit control-plane lifecycle replacing scattered string/boolean flags.
enum EngineLifecycle: Equatable {
    case unconfigured
    case ready
    case running
    case paused(PauseMode)
    case stopped

    var wireState: String {
        switch self {
        case .unconfigured: return "unconfigured"
        case .ready: return "ready"
        case .running: return "running"
        case .paused: return "paused"
        case .stopped: return "stopped"
        }
    }

    var isRunning: Bool { self == .running }
    var isStopped: Bool { self == .stopped }

    var pauseMode: PauseMode? {
        if case .paused(let mode) = self { return mode }
        return nil
    }

    var isLatchedPause: Bool {
        pauseMode?.isLatched == true
    }

    var isTransientDesktopPaused: Bool {
        pauseMode?.isTransientDesktop == true
    }

    var isSecureInputPaused: Bool {
        pauseMode?.isSecureInput == true
    }

    var readRecovery: ReadRecoveryState? {
        pauseMode?.recoveryState
    }
}
