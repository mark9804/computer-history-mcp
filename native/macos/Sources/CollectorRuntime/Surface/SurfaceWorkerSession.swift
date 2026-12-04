import Foundation
import AppKit
import ApplicationServices
import Carbon
import CollectorCore

/// Pure, platform-free verification of cross-process `SurfaceReadAnchor`
/// metadata so every bounds/role/subrole/HMAC-title drift case is unit-testable
/// without live AX permissions. Raw window titles and digests are never logged.
enum SurfaceAnchorMatcher {
    static func matches(
        expected: SurfaceReadAnchor,
        observedWindowBounds: QuantizedBounds?,
        observedFocusedBounds: QuantizedBounds?,
        observedWindowTitle: String?,
        observedFocusRole: String?,
        observedFocusSubrole: String?,
        anchorKeyHex: String,
        boundsTolerance: Int = 8
    ) -> Bool {
        guard AnchorTitleHMAC.isValidHexKey(anchorKeyHex) else { return false }
        // Require at least one verifiable window proof so nil == nil cannot pass.
        guard expected.windowBounds != nil || expected.windowTitleHmac != nil else { return false }

        switch (expected.windowBounds, observedWindowBounds) {
        case (.some(let lhs), .some(let rhs)):
            guard lhs.matches(rhs, tolerance: boundsTolerance) else { return false }
        case (.none, .none):
            break
        case (.some, .none), (.none, .some):
            return false
        }

        let observedTitleHmac = observedWindowTitle.flatMap { AnchorTitleHMAC.digest(title: $0, hexKey: anchorKeyHex) }
        guard expected.windowTitleHmac == observedTitleHmac else { return false }

        if !expected.focusAbsent {
            switch (expected.focusedBounds, observedFocusedBounds) {
            case (.some(let lhs), .some(let rhs)):
                guard lhs.matches(rhs, tolerance: boundsTolerance) else { return false }
            case (.none, .none):
                break
            case (.some, .none), (.none, .some):
                return false
            }
            guard let expectedRole = expected.focusRole, !expectedRole.isEmpty,
                  observedFocusRole == expectedRole else { return false }
            guard expected.focusSubrole == observedFocusSubrole else { return false }
        }
        return true
    }
}

/// Stateless-content surface traversal session hosted inside `SurfaceReadWorker`.
/// Holds zero `CGEventTap`, zero `AXObserver`, zero `CFRunLoop`, and never writes
/// `AXEnablement` attributes. Retains only handle-identity continuity (`lastWindow`,
/// `lastFocus`, `AXSurfaceNodeMap` <= 192) and pure-value `SurfaceBaseline` for
/// diff calculation, all cleared on `reset()` or session identity change.
final class SurfaceWorkerSession {
    private let clock = SystemCollectorClock()
    private let anchorKeyHex: String
    private var boundApplication: ApplicationIdentity?
    private var lastSessionIdentity: WorkerSurfaceIdentity?
    private var lastWindow: AXUIElement?
    private var lastFocus: AXUIElement?
    private var nodeMap = AXSurfaceNodeMap<AXUIElement>(equal: { CFEqual($0, $1) })
    private let baseline = SurfaceBaseline()

    init(anchorKeyHex: String) {
        self.anchorKeyHex = anchorKeyHex
    }

    func reset() {
        lastSessionIdentity = nil
        lastWindow = nil
        lastFocus = nil
        nodeMap.reset()
        baseline.reset()
    }

    private func desktopReadable() -> (unlocked: Bool, secureInput: Bool) {
        let assessment = desktopAssessment()
        if assessment.isSecureInputOnly { return (false, true) }
        return (assessment.desktopStatus == .unlocked, false)
    }

    func read(_ ticket: SurfaceReadTicket) -> SurfaceReadResponse {
        let started = clock.unixMs
        let anchor = ticket.anchor

        func makeFailure(
            reason: String? = nil,
            diagnostic: ReadDiagnostic.Code? = nil,
            surfaceFailure: SurfaceReadFailure? = nil,
            anchorDrifted: Bool = false,
            privateWindowBlocked: Bool = false,
            secureInputDetected: Bool = false
        ) -> SurfaceReadResponse {
            SurfaceReadResponse(
                token: ticket.token,
                application: anchor.application,
                sessionIdentity: anchor.sessionIdentity,
                surface: nil,
                surfaceFailure: surfaceFailure,
                anchorDrifted: anchorDrifted ? true : nil,
                privateWindowBlocked: privateWindowBlocked ? true : nil,
                secureInputDetected: secureInputDetected ? true : nil,
                reason: reason,
                diagnostic: diagnostic.map { ReadDiagnostic(code: $0) },
                captureStartMs: started,
                captureEndMs: max(started, clock.unixMs)
            )
        }

        guard ticket.policy.enabled, ticket.policy.hasValidTextSettings,
              let scope = ticket.policy.captureScope, scope == "region" || scope == "window",
              AnchorTitleHMAC.isValidHexKey(anchorKeyHex) else {
            return makeFailure(reason: "read-error", diagnostic: .invalidSamplingPolicy, surfaceFailure: .providerUnavailable)
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            return makeFailure(reason: "stale", diagnostic: .readDeadline, surfaceFailure: .timeBudget)
        }

        // Independent Fail-Closed pre-read desktop/privacy gates (never trust anchor as a permit).
        let preDesktop = desktopReadable()
        if preDesktop.secureInput {
            reset()
            return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
        }
        guard preDesktop.unlocked else {
            reset()
            return makeFailure(reason: "desktop-unavailable", diagnostic: .desktopUnavailable)
        }
        guard !IsSecureEventInputEnabled() else {
            reset()
            return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
        }
        guard AXIsProcessTrusted() else {
            reset()
            return makeFailure(reason: "permission-denied", diagnostic: .accessibilityDenied)
        }

        // Verify foreground application independently matches the anchored application.
        let runningApp: NSRunningApplication
        let bundleId: String
        switch ApplicationAvailability.application(NSWorkspace.shared.frontmostApplication, bundleIdentifier: { $0.bundleIdentifier }) {
        case .success(let observed):
            runningApp = observed.application
            bundleId = observed.applicationId
        case .failure:
            reset()
            return makeFailure(reason: "policy-boundary", diagnostic: .applicationUnavailable)
        }
        if case let .denied(reason, code) = ApplicationPolicy.evaluate(bundleId, policy: ticket.policy) {
            reset()
            // Never attribute a newly foregrounded excluded app's security boundary
            // onto the previous allowed `anchor.application` as a surface gap.
            return makeFailure(reason: reason, diagnostic: code)
        }
        let observedApp: ApplicationIdentity
        switch AppIdentityGate.identityObservation(runningApp) {
        case .success(let identity):
            observedApp = identity
        case .failure:
            reset()
            return makeFailure(reason: "policy-boundary", diagnostic: .applicationUnavailable)
        }
        guard AppIdentityGate.permittedApplication(runningApp, policy: ticket.policy) else {
            reset()
            let switchedAway = observedApp != anchor.application
            return makeFailure(
                reason: switchedAway ? "application-excluded" : "policy-boundary",
                diagnostic: switchedAway ? .applicationNotAllowed : .browserExcluded
            )
        }
        guard observedApp == anchor.application else {
            reset()
            return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
        }
        if boundApplication != observedApp {
            reset()
            boundApplication = observedApp
        }

        let adapter = AppAdapterRegistry.shared.adapter(for: observedApp.applicationId)
        let provider = AXFieldProvider(
            expected: observedApp,
            timeoutMs: ticket.policy.readTimeoutMs,
            policy: ticket.policy,
            adapter: adapter,
            privateState: AppIdentityGate.privateState(for: runningApp)
        )
        var secureTriggered = false
        provider.secureInput = { secureTriggered = true }
        provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs
        defer { provider.finishWindowSampling() }

        let targetWindow: AXUIElement
        let focusedAnchor: AXUIElement?
        let focusRole: String?

        if anchor.focusAbsent {
            guard scope == "window", adapter.spec.windowAnchor.allowsUnfocusedWindow else {
                return makeFailure(reason: "read-error", diagnostic: .surfaceAnchorUnavailable, surfaceFailure: .anchorUnavailable)
            }
            if provider.resolveFocusedField() {
                // Focus appeared since the fast unfocused read -> anchor drifted.
                reset()
                return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
            }
            if secureTriggered || IsSecureEventInputEnabled() {
                reset()
                return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
            }
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: provider.privateWindowBlocked ? .browserExcluded : .secureField, surfaceFailure: .securityExcluded, privateWindowBlocked: provider.privateWindowBlocked)
            }
            guard provider.canFallbackToUnfocusedWindow else {
                return makeFailure(reason: "focus-unavailable", diagnostic: .focusedFieldUnavailable, surfaceFailure: provider.surfaceFailure ?? .anchorUnavailable)
            }
            guard let optionalDeadline = AXPhaseBudget.optionalDeadline(nowMs: clock.monotonicMs, hardDeadlineMs: ticket.deadlineMonotonicMs) else {
                return makeFailure(reason: "budget", diagnostic: .surfaceNotStartedBudget, surfaceFailure: .notStartedBudget)
            }
            provider.deadlineMonotonicMs = optionalDeadline
            guard provider.resolveUnfocusedWindow(), let window = provider.window, provider.field == nil else {
                if secureTriggered || IsSecureEventInputEnabled() {
                    reset()
                    return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
                }
                if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                    reset()
                    return makeFailure(reason: "policy-boundary", diagnostic: provider.privateWindowBlocked ? .browserExcluded : .secureField, surfaceFailure: .securityExcluded, privateWindowBlocked: provider.privateWindowBlocked)
                }
                let sf = provider.surfaceFailure ?? .anchorUnavailable
                let timedOut = clock.monotonicMs >= optionalDeadline || sf == .timeBudget || sf == .notStartedBudget || sf == .boundaryIncomplete || sf == .callBudget
                if timedOut {
                    return makeFailure(reason: sf.gapReason, diagnostic: ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceTimeBudget, surfaceFailure: sf)
                }
                return makeFailure(reason: "stale", diagnostic: .focusChanged, surfaceFailure: sf, anchorDrifted: sf == .boundaryMismatch || sf == .anchorUnavailable)
            }
            if lastSessionIdentity == anchor.sessionIdentity {
                guard let prevWin = lastWindow, lastFocus == nil, CFEqual(window, prevWin) else {
                    reset()
                    return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
                }
            }
            let windowFacts = provider.lastWindowMetadata ?? provider.metadata(window)
            if windowFacts.hasSensitiveEvidence {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .secureField, surfaceFailure: .securityExcluded)
            }
            guard windowFacts.status == .success,
                  TextSecurityGate.mayTraverse(subrole: windowFacts.subroleRead, protectedContent: windowFacts.protectedRead) else {
                let sf: SurfaceReadFailure = windowFacts.status == .notPermitted ? .timeBudget : .boundaryUnverified
                return makeFailure(reason: sf.gapReason, diagnostic: ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceBoundaryUnverified, surfaceFailure: sf)
            }
            if provider.rejectIfPrivateWindow(window, facts: windowFacts) {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .browserExcluded, surfaceFailure: .securityExcluded, privateWindowBlocked: true)
            }
            guard SurfaceAnchorMatcher.matches(
                expected: anchor,
                observedWindowBounds: windowFacts.safeRect.map(QuantizedBounds.init),
                observedFocusedBounds: nil,
                observedWindowTitle: windowFacts.safeTitle,
                observedFocusRole: nil,
                observedFocusSubrole: nil,
                anchorKeyHex: anchorKeyHex
            ) else {
                reset()
                return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
            }
            targetWindow = window
            focusedAnchor = nil
            focusRole = nil
        } else {
            // Resolve focused field & browser privacy check under the hard deadline
            // so a slow normal browser chrome probe cannot falsely hit `optionalDeadline`
            // and trigger `privateWindowBlocked`; switch to `optionalDeadline` for traversal.
            guard provider.resolveFocusedField(), let field = provider.field, let window = provider.window else {
                if secureTriggered || IsSecureEventInputEnabled() {
                    reset()
                    return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
                }
                if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                    reset()
                    return makeFailure(reason: "policy-boundary", diagnostic: provider.privateWindowBlocked ? .browserExcluded : .secureField, surfaceFailure: .securityExcluded, privateWindowBlocked: provider.privateWindowBlocked)
                }
                if provider.lastFocusResolveDeadlineExceeded || clock.monotonicMs >= ticket.deadlineMonotonicMs {
                    return makeFailure(reason: "timeout", diagnostic: .surfaceTimeBudget, surfaceFailure: .timeBudget)
                }
                let drifted = provider.lastFocusResolveStatus == .mismatch || provider.lastFocusResolveStatus == .noValue || provider.lastFocusResolveStatus == .unsupported
                let sf = provider.surfaceFailure ?? .anchorUnavailable
                return makeFailure(reason: drifted ? "stale" : sf.gapReason, diagnostic: drifted ? .focusChanged : (ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceAnchorUnavailable), surfaceFailure: sf, anchorDrifted: drifted)
            }
            if lastSessionIdentity == anchor.sessionIdentity {
                guard let prevWin = lastWindow, let prevField = lastFocus,
                      CFEqual(window, prevWin), CFEqual(field, prevField) else {
                    reset()
                    return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
                }
            }
            guard let optionalDeadline = AXPhaseBudget.optionalDeadline(nowMs: clock.monotonicMs, hardDeadlineMs: ticket.deadlineMonotonicMs) else {
                return makeFailure(reason: "budget", diagnostic: .surfaceNotStartedBudget, surfaceFailure: .notStartedBudget)
            }
            provider.deadlineMonotonicMs = optionalDeadline
            let windowFacts = provider.lastWindowMetadata ?? provider.metadata(window)
            if windowFacts.hasSensitiveEvidence {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .secureField, surfaceFailure: .securityExcluded)
            }
            guard windowFacts.status == .success,
                  TextSecurityGate.mayTraverse(subrole: windowFacts.subroleRead, protectedContent: windowFacts.protectedRead) else {
                let sf: SurfaceReadFailure = windowFacts.status == .notPermitted ? .timeBudget : .boundaryUnverified
                return makeFailure(reason: sf.gapReason, diagnostic: ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceBoundaryUnverified, surfaceFailure: sf)
            }
            if provider.rejectIfPrivateWindow(window, facts: windowFacts) {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .browserExcluded, surfaceFailure: .securityExcluded, privateWindowBlocked: true)
            }
            let fieldFacts = provider.metadata(field)
            if fieldFacts.hasSensitiveEvidence {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .secureField, surfaceFailure: .securityExcluded)
            }
            guard fieldFacts.status == .success,
                  let observedRole = fieldFacts.role, !observedRole.isEmpty,
                  TextSecurityGate.mayTraverse(subrole: fieldFacts.subroleRead, protectedContent: fieldFacts.protectedRead) else {
                let sf: SurfaceReadFailure = fieldFacts.status == .notPermitted ? .timeBudget : .boundaryUnverified
                return makeFailure(reason: sf.gapReason, diagnostic: ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceBoundaryUnverified, surfaceFailure: sf)
            }
            let observedSubrole: String?
            if case .value(let raw) = fieldFacts.subroleStatus, !raw.isEmpty {
                observedSubrole = raw
            } else {
                observedSubrole = nil
            }
            guard SurfaceAnchorMatcher.matches(
                expected: anchor,
                observedWindowBounds: windowFacts.safeRect.map(QuantizedBounds.init),
                observedFocusedBounds: fieldFacts.safeRect.map(QuantizedBounds.init),
                observedWindowTitle: windowFacts.safeTitle,
                observedFocusRole: observedRole,
                observedFocusSubrole: observedSubrole,
                anchorKeyHex: anchorKeyHex
            ) else {
                reset()
                return makeFailure(reason: "stale", diagnostic: .focusChanged, anchorDrifted: true)
            }
            targetWindow = window
            focusedAnchor = field
            focusRole = observedRole
        }

        // Traverse the window/region surface within bounded node/text/time budgets.
        let maxNodes = max(1, min(96, min(ticket.maxNodes, ticket.policy.maxTreeNodes ?? 64)))
        let maxText = max(0, min(8192, min(ticket.maxTextUnits, ticket.policy.maxTextCodeUnits)))
        guard let tree = provider.readSurface(scope: scope, maxNodes: maxNodes, maxText: maxText) else {
            if secureTriggered || IsSecureEventInputEnabled() {
                reset()
                return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
            }
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: provider.privateWindowBlocked ? .browserExcluded : .secureField, surfaceFailure: .securityExcluded, privateWindowBlocked: provider.privateWindowBlocked)
            }
            let sf = provider.surfaceFailure ?? .providerUnavailable
            let code = ReadDiagnostic.Code(rawValue: sf.rawValue) ?? .surfaceProviderUnavailable
            return makeFailure(reason: sf.gapReason, diagnostic: code, surfaceFailure: sf)
        }
        if anchor.focusAbsent && tree.nodes.isEmpty {
            return makeFailure(reason: "read-error", diagnostic: .surfaceProviderUnavailable, surfaceFailure: .providerUnavailable)
        }

        // Transition into reserved hard final validation phase.
        if anchor.focusAbsent {
            provider.beginFinalWindowValidation(hardDeadlineMs: ticket.deadlineMonotonicMs)
        } else {
            provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            return makeFailure(reason: "stale", diagnostic: .readDeadline, surfaceFailure: .boundaryIncomplete)
        }
        guard provider.remainsSameFocusAndWindow(onBoundaryFailure: { provider.noteSurfaceFailure($0) }) else {
            if secureTriggered || IsSecureEventInputEnabled() {
                reset()
                return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
            }
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: provider.privateWindowBlocked ? .browserExcluded : .secureField, surfaceFailure: .securityExcluded, privateWindowBlocked: provider.privateWindowBlocked)
            }
            return makeFailure(reason: "stale", diagnostic: .focusChanged, surfaceFailure: provider.surfaceFailure ?? .boundaryUnverified)
        }
        if !anchor.focusAbsent {
            var finalRoleFailure: SurfaceReadFailure?
            let finalRole = provider.finalSurfaceRole(onBoundaryFailure: { finalRoleFailure = $0 })
            if finalRole == "AXSecureTextField" {
                reset()
                return makeFailure(reason: "policy-boundary", diagnostic: .secureField, surfaceFailure: .securityExcluded)
            }
            guard let finalRole, !finalRole.isEmpty, finalRole == focusRole else {
                let failure: SurfaceReadFailure
                if let finalRole, let focusRole, !finalRole.isEmpty, !focusRole.isEmpty {
                    failure = .boundaryMismatch
                } else {
                    failure = finalRoleFailure ?? .boundaryUnverified
                }
                return makeFailure(reason: "stale", diagnostic: .focusChanged, surfaceFailure: failure)
            }
            let textFocus = ["AXTextField", "AXTextArea", "AXStaticText"].contains(focusRole)
            let finalSecurity = textFocus
                ? provider.finalSurfaceSecurity(onBoundaryFailure: { provider.noteSurfaceFailure($0) })
                : provider.secureStatus()
            guard finalSecurity != .sensitive, !textFocus || ticket.policy.allows(finalSecurity) else {
                let isSensitive = finalSecurity == .sensitive
                if isSensitive { reset() }
                return makeFailure(
                    reason: "stale",
                    diagnostic: isSensitive ? .secureField : .fieldSecurityUnknown,
                    surfaceFailure: isSensitive ? .securityExcluded : (provider.surfaceFailure ?? .boundaryUnverified)
                )
            }
        }

        // Final desktop/Secure Input/AX authority gate before committing snapshot.
        let postDesktop = desktopReadable()
        if postDesktop.secureInput || secureTriggered || IsSecureEventInputEnabled() {
            reset()
            return makeFailure(reason: "secure-input-active", diagnostic: .secureField, surfaceFailure: .securityExcluded, secureInputDetected: true)
        }
        guard postDesktop.unlocked else {
            reset()
            return makeFailure(reason: "desktop-unavailable", diagnostic: .desktopUnavailable)
        }
        guard AXIsProcessTrusted() else {
            reset()
            return makeFailure(reason: "permission-denied", diagnostic: .accessibilityDenied)
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            return makeFailure(reason: "stale", diagnostic: .readDeadline, surfaceFailure: .timeBudget)
        }

        // Pin focused node ID to `anchor.sessionIdentity.nodeId` so focused text and
        // surface tree observations share exact cross-process node identity.
        if lastSessionIdentity != anchor.sessionIdentity {
            nodeMap.reset()
            baseline.reset()
        }
        var proposed = nodeMap
        let pin: (AXUIElement, String)? = focusedAnchor.map { ($0, anchor.sessionIdentity.nodeId) }
        let resetBaseline = proposed.prepareCommit(adapterId: tree.adapterId, selecting: tree.selectedHandles, pin: pin)
        guard let nodes = tree.materializeNodes(nodeID: { proposed.identifier(for: $0) }) else {
            return makeFailure(reason: "read-error", diagnostic: .textResultInvalid, surfaceFailure: .providerUnavailable)
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            return makeFailure(reason: "stale", diagnostic: .readDeadline, surfaceFailure: .timeBudget)
        }
        if resetBaseline { baseline.reset() }
        nodeMap = proposed
        lastSessionIdentity = anchor.sessionIdentity
        lastWindow = targetWindow
        lastFocus = focusedAnchor

        let snapshot = baseline.snapshot(
            surfaceId: anchor.sessionIdentity.surfaceId,
            scope: scope,
            nodes: nodes,
            complete: tree.complete,
            matchingKnown: true,
            truncated: tree.truncated,
            missingReasons: tree.reasons,
            geometry: tree.geometry
        )
        return SurfaceReadResponse(
            token: ticket.token,
            application: anchor.application,
            sessionIdentity: anchor.sessionIdentity,
            surface: snapshot,
            captureStartMs: started,
            captureEndMs: max(started, clock.unixMs)
        )
    }
}
