import Foundation
import AppKit
import ApplicationServices
import Carbon
import CollectorCore

/// All AX handles, optional markers, subscriptions and input buffers live in this
/// one killable worker, never on Collector's control loop or in persistent data.
final class AXWorkerSession {
    private let clock = SystemCollectorClock()
    private let id = UUID().uuidString
    private let anchorKeyHex: String
    private var boundApplication: ApplicationIdentity?
    private var previousField: AXUIElement?
    private var previousWindow: AXUIElement?
    private var identity: WorkerSurfaceIdentity?
    private var serial: Int64 = 0
    private var nodeMap = AXSurfaceNodeMap<AXUIElement>(equal: { CFEqual($0, $1) })
    private let baseline = SurfaceBaseline()
    private let enablement = AXEnablementLease()
    private var menuPipeline: MenuActionPipeline!
    private var sessionObserver: AXSessionObserver!
    private var input: InputTextCapture?
    private var inputAttempted = false
    private var currentTicket: ReadTicket?
    private var activeReadDeadline: Int64?
    private var currentInputContext: InputTextContext?
    private(set) var dirty = false
    private(set) var submitDirty = false
    private(set) var invalidatedFocus = false
    private var focusInvalidationSerial: UInt64 = 0
    var inputFailure: String? {
        didSet {
            if inputFailure != nil { onInputFailure?() }
        }
    }
    var onInputFailure: (() -> Void)?
    private(set) var secureInputDetected = false
    private var inputGaps: [String] = []
    private var retiringForProcessExit = false
    private(set) var debugReadId: Int64 = 0
    var debugProgress: ((Int64, WorkerOperation, Int64) -> Void)?
    private var inputContextEstablishedNanoseconds: UInt64?

    init(anchorKeyHex: String = ProcessInfo.processInfo.environment["COMPUTER_HISTORY_ANCHOR_KEY"] ?? "") {
        self.anchorKeyHex = anchorKeyHex
        menuPipeline = MenuActionPipeline(context: .init(
            currentTicket: { [weak self] in self?.currentTicket },
            boundApplication: { [weak self] in self?.boundApplication },
            observer: { [weak self] in self?.sessionObserver?.observer },
            observerRefcon: { [weak self] in self?.sessionObserver?.refcon },
            isRetiring: { [weak self] in self?.retiringForProcessExit ?? true },
            isSecureInputDetected: { [weak self] in self?.secureInputDetected ?? true },
            desktopReadable: { [weak self] in self?.desktopReadable() ?? false },
            suppressSecureInput: { [weak self] in self?.suppressSecureInput() }
        ))
        sessionObserver = AXSessionObserver(callbacks: .init(
            markOperation: { [weak self] op, idx in self?.mark(op, index: idx) },
            onInvalidate: { [weak self] focusChanged in self?.invalidate(focus: focusChanged) },
            onMenuOpened: { [weak self] element in self?.menuPipeline.handleMenuOpened(element) },
            onMenuClosed: { [weak self] element in self?.menuPipeline.handleMenuClosed(element) },
            onMenuSelectionChanged: { [weak self] menu in self?.menuPipeline.handleMenuSelectionChanged(menu) },
            fetchMenuBarHandles: { [weak self] app, pid, deadline in
                self?.menuPipeline.fetchMenuBarHandles(application: app, expectedPid: pid, deadlineMs: deadline) ?? (nil, nil)
            },
            hasMenuBar: { [weak self] in self?.menuPipeline.hasMenuBar ?? false },
            needsMenuBarHandles: { [weak self] in self?.menuPipeline.needsMenuBarHandles ?? false },
            setMenuBarHandles: { [weak self] bar, apple in self?.menuPipeline.setMenuBarHandles(menuBar: bar, appleItem: apple) },
            detachMenuObservers: { [weak self] observer, deadline in
                self?.menuPipeline.detachAllMenuObservers(from: observer, deadlineMs: deadline)
            },
            onObserverReleased: { [weak self] in self?.menuPipeline.resetForObserverRelease() }
        ))
    }

    func suppressSecureInput() {
        guard !secureInputDetected else { input?.invalidate(); menuPipeline.clearState(forSecureInput: true); return }
        secureInputDetected = true
        currentInputContext = nil; input?.suppressSecureInput()
        menuPipeline.clearState(forSecureInput: true)
        inputGaps.removeAll(); baseline.reset(); nodeMap.reset(); dirty = true; submitDirty = false
    }

    private func desktopReadable() -> Bool {
        let assessment = WorkerProgress.withValue(api: .desktopAssessment) { desktopAssessment() }
        if assessment.isSecureInputOnly { suppressSecureInput() }
        return assessment.desktopStatus == .unlocked && !secureInputDetected
    }

    private func mark(_ operation: WorkerOperation, index: Int64 = -1) {
        WorkerProgress.stage(readId: debugReadId, operation: operation, index: index)
        debugProgress?(debugReadId, operation, index)
    }

    private func traceInput(_ stage: InputDebugTrace.Stage, _ reason: InputDebugTrace.Reason,
                            targetPid: Int32? = nil, role: InputTextFieldRole? = nil, line: UInt = #line) {
        let now = DispatchTime.now().uptimeNanoseconds
        let age = inputContextEstablishedNanoseconds.flatMap { now >= $0 ? Int64((now - $0) / 1_000_000) : nil }
        InputDebugTrace.record(.context, stage: stage, reason: reason, readId: debugReadId,
            targetPid: targetPid ?? boundApplication?.processId, contextAgeMs: currentInputContext == nil ? nil : age,
            contextPresent: currentInputContext != nil, ticketPresent: currentTicket != nil,
            fieldPresent: previousField != nil, windowPresent: previousWindow != nil, role: role, file: #fileID, line: line)
    }

    func takeDirty() -> Bool { let value = dirty; dirty = false; return value }
    func takeSubmitDirty() -> Bool { let value = submitDirty; submitDirty = false; return value }
    func takeMenuTracking() -> Bool? { menuPipeline.takeMenuTracking() }
    func takeNextMenuAction() -> MenuActionRecord? { menuPipeline.takeNextMenuAction() }
    var hasPendingMenuFrame: Bool { menuPipeline.hasPendingFrame }
    var hasPendingDisabledGrace: Bool { menuPipeline.hasPendingDisabledGrace }
    var hasActiveTap: Bool { input?.isListening == true || menuPipeline.hasActiveMonitor || menuPipeline.hasPendingDisabledGrace }
    /// Only allow `sessionReadDeadlineExit` (76) when the input listener is either
    /// unattempted or demonstrably healthy, preventing an unhealthy tap from masquerading
    /// as a recoverable read timeout.
    var isInputHealthyForDeadlineExit: Bool {
        guard inputFailure == nil else { return false }
        if let input { return input.isHealthy }
        return !inputAttempted
    }

    /// Returns the next monotonic wait ceiling (in milliseconds) needed for buffered
    /// input flush or periodic tap health checks so the worker run loop can sleep
    /// instead of polling at 100 Hz.
    func nextPollIntervalSeconds(nowUnixMs: Int64) -> TimeInterval {
        var interval = menuPipeline.hasActiveMonitor ? 0.25 : 1.0
        if let inputInterval = input?.nextPollIntervalSeconds(nowUnixMs: nowUnixMs) {
            interval = min(interval, inputInterval)
        }
        if menuPipeline.hasPendingDisabledGrace {
            interval = min(interval, 0.05)
        }
        return interval
    }

    func poll() {
        input?.poll()
        menuPipeline.poll()
    }

    func invalidateReadFailure(_ code: ReadDiagnostic.Code?, reason: String? = nil) {
        input?.invalidate(); currentInputContext = nil
        if code == .browserExcluded || code == .secureField {
            // Detach any active AXObserver locally without blocking IPC so a
            // reused session worker never receives dirty/menu callbacks from a
            // private browser window or sensitive field.
            sessionObserver.remove(deadline: clock.monotonicMs)
        }
        if reason == "policy-boundary" || reason == "focus-unavailable" ||
           code == .applicationUnavailable || code == .browserExcluded {
            // Collector discards its Worker identity on these negative replies.
            // Even the same AX handles must establish a new identity so the
            // recovered input context advances with Collector's generations.
            invalidatedFocus = true; baseline.reset(); nodeMap.reset()
        }
    }

    func retireHealthy() -> Bool {
        // Seal content before checking listener health. Retirement never flushes
        // or reauthorizes a previous field, and no more run-loop callbacks follow.
        retiringForProcessExit = true
        submitDirty = false
        menuPipeline.clearState()
        currentTicket = nil; currentInputContext = nil; input?.invalidate()
        let started = clock.monotonicMs
        let healthy = input?.retireHealthy() ?? (inputFailure == nil && !inputAttempted)
        CollectorDebugTrace.record("session-retire-input-ended", numbers: ["elapsedMs": clock.monotonicMs - started], flags: ["healthy": inputFailure == nil && healthy])
        input = nil; baseline.reset(); nodeMap.reset(); inputGaps.removeAll()
        let detachStarted = clock.monotonicMs
        sessionObserver.remove(forProcessExit: true)
        CollectorDebugTrace.record("session-retire-observer-detached", numbers: ["elapsedMs": clock.monotonicMs - detachStarted])
        return inputFailure == nil && healthy
    }

    private func invalidate(focus: Bool) {
        dirty = true
        if focus {
            submitDirty = false
            focusInvalidationSerial &+= 1
            input?.invalidate(); invalidatedFocus = true; currentInputContext = nil; baseline.reset(); nodeMap.reset()
        }
    }

    private func nodeID(_ element: AXUIElement) -> String {
        // This is only called just after a real focus/window boundary reset.
        // Surface batches use a disposable map copy and can reject saturation.
        nodeMap.identifier(for: element) ?? UUID().uuidString
    }

    private func prepareSurface(_ capture: AXSurfaceCapture, focus: AXUIElement?) -> (nodes: [SurfaceNodeRead], map: AXSurfaceNodeMap<AXUIElement>, reset: Bool)? {
        var proposed = nodeMap
        let pin = focus.flatMap { field in identity.map { (field, $0.nodeId) } }
        let reset = proposed.prepareCommit(adapterId: capture.adapterId, selecting: capture.selectedHandles, pin: pin)
        guard let nodes = capture.materializeNodes(nodeID: { proposed.identifier(for: $0) }) else { return nil }
        return (nodes, proposed, reset)
    }

    private func commitSurface(_ capture: AXSurfaceCapture, prepared: (nodes: [SurfaceNodeRead], map: AXSurfaceNodeMap<AXUIElement>, reset: Bool),
                               surfaceId: String, scope: String) -> SurfaceReadResult {
        if prepared.reset { baseline.reset() }
        nodeMap = prepared.map
        return baseline.snapshot(surfaceId: surfaceId, scope: scope, nodes: prepared.nodes, complete: capture.complete,
            matchingKnown: true, truncated: capture.truncated, missingReasons: capture.reasons, geometry: capture.geometry)
    }

    private func buildSurfaceAnchor(
        application: ApplicationIdentity,
        identity: WorkerSurfaceIdentity,
        privateState: String,
        focusAbsent: Bool,
        focusRole: String?,
        fieldFacts: AXMetadataBatch.Snapshot?,
        windowFacts: AXMetadataBatch.Snapshot?
    ) -> SurfaceReadAnchor? {
        guard AnchorTitleHMAC.isValidHexKey(anchorKeyHex),
              let windowFacts,
              windowFacts.status == .success,
              !windowFacts.hasSensitiveEvidence,
              TextSecurityGate.mayTraverse(subrole: windowFacts.subroleRead, protectedContent: windowFacts.protectedRead) else {
            return nil
        }
        let windowBounds = windowFacts.safeRect.map(QuantizedBounds.init)
        let titleHmac = windowFacts.safeTitle.flatMap { AnchorTitleHMAC.digest(title: $0, hexKey: anchorKeyHex) }
        // Require at least one verifiable window anchor proof (bounds or HMAC title).
        guard windowBounds != nil || titleHmac != nil else { return nil }
        let subrole: String?
        let focusedBounds: QuantizedBounds?
        let resolvedRole: String?
        if focusAbsent {
            subrole = nil
            focusedBounds = nil
            resolvedRole = nil
        } else {
            guard let fieldFacts,
                  fieldFacts.status == .success,
                  !fieldFacts.hasSensitiveEvidence,
                  TextSecurityGate.mayTraverse(subrole: fieldFacts.subroleRead, protectedContent: fieldFacts.protectedRead),
                  let role = fieldFacts.role, !role.isEmpty,
                  let expectedRole = focusRole, !expectedRole.isEmpty,
                  role == expectedRole else {
                return nil
            }
            if case .value(let raw) = fieldFacts.subroleStatus, !raw.isEmpty {
                subrole = raw
            } else {
                subrole = nil
            }
            focusedBounds = fieldFacts.safeRect.map(QuantizedBounds.init)
            resolvedRole = role
        }
        // Keep Pipe A (<5ms AX + CGEventTap host) free of synchronous WindowServer/SkyLight
        // IPC; Pipe B resolves the unique SCWindow fail-closed inside ScreenCaptureKit.
        return SurfaceReadAnchor(
            application: application,
            sessionIdentity: identity,
            privateState: privateState,
            focusAbsent: focusAbsent,
            focusRole: resolvedRole,
            focusSubrole: subrole,
            windowBounds: windowBounds,
            focusedBounds: focusedBounds,
            windowTitleHmac: titleHmac,
            cgWindowId: nil,
            stamp: nil
        )
    }

    private func installObserver(for provider: AXFieldProvider, ticket: ReadTicket) {
        guard let application = provider.app else { return }
        let extraNotifications = AXSessionObserver.resolveExtraNotifications(
            from: provider.adapter.spec.extraObservedNotifications,
            application: application,
            window: provider.window,
            field: provider.field
        )
        sessionObserver.install(
            target: AXSessionObserver.Target(
                pid: provider.expected.processId,
                application: application,
                window: provider.window,
                field: provider.field,
                menuActionsEnabled: ticket.policy.menuActions == true,
                extraNotifications: extraNotifications
            ),
            hardDeadlineMs: ticket.deadlineMonotonicMs,
            phaseDeadlineMs: provider.deadlineMonotonicMs
        )
    }

    /// Shared final desktop / Secure Input / Accessibility gate used by both
    /// focused and unfocused read paths before accepting captured material.
    private func verifyFinalDesktopAuthority(ticket: ReadTicket) -> (reason: String, code: ReadDiagnostic.Code)? {
        mark(.finalDesktop)
        guard desktopReadable() else {
            return (secureInputDetected ? "secure-input-active" : "desktop-unavailable", .desktopUnavailable)
        }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else {
            suppressSecureInput()
            return ("secure-input-active", .secureField)
        }
        guard WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }) else {
            return ("permission-denied", .accessibilityDenied)
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            return ("stale", .readDeadline)
        }
        return nil
    }

    private static func recordSurfaceFailureForReadError(
        provider: AXFieldProvider?,
        code: ReadDiagnostic.Code?,
        surfaceAttempted: Bool
    ) {
        guard surfaceAttempted, let provider else { return }
        if code == .secureField { provider.noteSurfaceFailure(.securityExcluded) }
        else if code == .focusChanged || code == .fieldSecurityUnknown { provider.noteSurfaceFailure(.boundaryUnverified) }
        else if code == .readDeadline { provider.noteSurfaceFailure(.timeBudget) }
    }

    private func safety(_ request: InputTextSafetyRequest) -> Result<InputTextApprovedContext, InputTextGapReason> {
        // Reject as before. The typed receipt only describes the first failed
        // guard, does not perform new queries, and cannot permit any input.
        func reject(_ stage: InputDebugTrace.Stage, _ reason: InputDebugTrace.Reason,
                    _ gap: InputTextGapReason = .stale, targetPid: Int32? = nil, role: InputTextFieldRole? = nil,
                    line: UInt = #line) -> Result<InputTextApprovedContext, InputTextGapReason> {
            traceInput(stage, reason, targetPid: targetPid, role: role, line: line)
            return .failure(gap)
        }
        guard let ticket = currentTicket else { return reject(.safetyEntry, .ticketMissing) }
        guard let expected = boundApplication else { return reject(.safetyEntry, .applicationMissing) }
        guard let identity else { return reject(.safetyEntry, .identityMissing) }
        guard let context = currentInputContext else { return reject(.safetyEntry, .contextMissing) }
        guard ticket.policy.inputText == true else { return reject(.safetyEntry, .policyDisabled) }
        guard context.isValid else { return reject(.safetyEntry, .contextInvalid) }
        guard context.fieldSecurityMode == ticket.policy.fieldSecurityMode else { return reject(.safetyEntry, .fieldSecurityPolicyChanged) }
        guard ApplicationPolicy.allows(expected.applicationId, policy: ticket.policy) else { return reject(.safetyEntry, .applicationExcluded) }
        // Idle events retain the existing 180ms gate. A flush inside an explicit
        // read may not start a new safety window beyond that read's hard cutoff.
        if let activeReadDeadline, clock.monotonicMs >= activeReadDeadline { return reject(.safetyEntry, .deadlineExceeded, .verificationTimeout) }
        guard desktopReadable() else { return reject(.safetyEntry, .desktopUnavailable) }
        guard WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }) else { return reject(.safetyEntry, .accessibilityUnavailable) }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else { suppressSecureInput(); return reject(.safetyEntry, .secureInputActive) }
        guard let oldField = previousField else { return reject(.safetyEntry, .fieldMissing) }
        guard let oldWindow = previousWindow else { return reject(.safetyEntry, .windowMissing) }
        switch request {
        case .event(let metadata):
            guard metadata.targetProcessId == expected.processId else {
                return reject(.safetyRequest, .targetPidMismatch, metadata.targetProcessId > 1 ? .targetMismatch : .stale, targetPid: metadata.targetProcessId)
            }
        case .flush(let old):
            guard old == context else { return reject(.safetyRequest, .contextChanged, .contextMismatch(old, context)) }
        }
        // A new provider means every event gets fresh identity/role/security AX
        // evidence, not a cached permission. Hard worker watchdog bounds blocking.
        let check = AXFieldProvider(
            expected: expected,
            timeoutMs: min(100, ticket.policy.readTimeoutMs),
            policy: ticket.policy,
            privateState: context.privateState.rawValue,
            preverifiedNormalBrowserWindow: oldWindow
        )
        check.debugReadId = debugReadId
        check.secureInput = { [weak self] in self?.suppressSecureInput() }
        check.deadlineMonotonicMs = min(clock.monotonicMs + 180, activeReadDeadline ?? Int64.max)
        guard check.resolveFocusedField() else {
            if check.lastFocusResolveStatus == .mismatch { return reject(.safetyResolve, .focusUnresolved, .targetMismatch) }
            if check.lastFocusResolveDeadlineExceeded { return reject(.safetyResolve, .deadlineExceeded, .verificationTimeout) }
            return reject(.safetyResolve, .focusUnresolved)
        }
        guard let field = check.field else { return reject(.safetyResolve, .fieldMissing) }
        guard let window = check.window else { return reject(.safetyResolve, .windowMissing) }
        guard CFEqual(field, oldField) else { return reject(.safetyResolve, .fieldChanged, .targetMismatch) }
        guard CFEqual(window, oldWindow) else { return reject(.safetyResolve, .windowChanged, .targetMismatch) }
        let role: InputTextFieldRole
        switch check.inputEligibility() {
        case .sensitive: return reject(.safetySecurity, .fieldSensitive)
        case .unknown: return reject(.safetySecurity, .fieldSecurityUnknown, .fieldSecurityUnknown)
        case .roleNotEditable: return reject(.safetyRole, .roleUnsupported, .roleNotEditable)
        case .allowed(let approvedRole): role = approvedRole
        }
        var boundaryFailure: SurfaceReadFailure?
        guard check.remainsSameFocusAndWindow(onBoundaryFailure: { boundaryFailure = $0 }) else {
            switch boundaryFailure {
            case .boundaryMismatch: return reject(.safetyFinal, .focusWindowUnverified, .targetMismatch, role: role)
            case .boundaryIncomplete: return reject(.safetyFinal, .deadlineExceeded, .verificationTimeout, role: role)
            default: return reject(.safetyFinal, .focusWindowUnverified, role: role)
            }
        }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else { suppressSecureInput(); return reject(.safetyFinal, .secureInputActive) }
        guard desktopReadable() else { return reject(.safetyFinal, .desktopUnavailable) }
        guard context.surfaceId == identity.surfaceId else { return reject(.safetyFinal, .surfaceChanged, .targetMismatch, role: role) }
        guard clock.monotonicMs < check.deadlineMonotonicMs else { return reject(.safetyFinal, .deadlineExceeded, .verificationTimeout, role: role) }
        return .success(InputTextApprovedContext(context: context, metadataMonotonicNanoseconds: DispatchTime.now().uptimeNanoseconds, role: role))
    }

    /// A missing AX focus has no field/selection/input context. A separately
    /// verified window may still yield a current surface; never an empty text read.
    private func readUnfocusedWindow(_ ticket: ReadTicket, provider: AXFieldProvider, application app: ApplicationIdentity,
                                     started: Int64, enablement: AXEnablementResult) -> ReadResult {
        input?.invalidate(); currentInputContext = nil; inputGaps.removeAll()
        let anchorEpoch = focusInvalidationSerial
        var surfaceAttempted = false
        var accepted = false
        defer {
            provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs
            provider.finishWindowSampling()
            if !accepted { baseline.reset(); nodeMap.reset(); invalidatedFocus = true }
        }
        func failure(_ reason: String, _ code: ReadDiagnostic.Code) -> ReadResult {
            invalidateReadFailure(code, reason: reason)
            var result = ReadResult(token: ticket.token, reason: reason, diagnostic: .init(code: code), captureStartMs: started, captureEndMs: max(started, clock.unixMs))
            result.enablement = enablement
            Self.recordSurfaceFailureForReadError(provider: provider, code: code, surfaceAttempted: surfaceAttempted)
            result.surfaceFailure = provider.surfaceFailure
            if code != .secureField, result.surfaceFailure != .securityExcluded,
               !reason.hasPrefix("secure-input-") { result.diagnosticApplication = app }
            return result
        }
        guard ticket.policy.captureScope == "window", ticket.policy.enabled, ticket.policy.hasValidTextSettings,
              clock.monotonicMs < ticket.deadlineMonotonicMs else {
            provider.noteSurfaceFailure(.notStartedBudget); return failure("stale", .readDeadline)
        }
        guard let optionalDeadline = AXPhaseBudget.optionalDeadline(nowMs: clock.monotonicMs, hardDeadlineMs: ticket.deadlineMonotonicMs) else {
            provider.noteSurfaceFailure(.notStartedBudget); return failure("budget", .surfaceNotStartedBudget)
        }
        provider.deadlineMonotonicMs = optionalDeadline
        mark(.windowAnchor)
        guard provider.resolveUnfocusedWindow(), let window = provider.window, provider.field == nil else {
            // Restore the hard read deadline immediately so any post-optional-phase
            // browser privacy check or observer attachment never fails against the
            // already-elapsed optionalDeadline and misclassifies a slow normal window
            // as `.browserExcluded`.
            provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                menuPipeline.clearState(emitStopTracking: true)
                provider.noteSurfaceFailure(.securityExcluded)
                return failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
            }
            var verifiedNormalBrowser = false
            if provider.shouldBlockPrivateWindows, ticket.policy.inputActivity == true, !secureInputDetected,
               clock.monotonicMs < ticket.deadlineMonotonicMs {
                switch provider.checkForegroundBrowserWindowPrivacy() {
                case .privateOrSensitive(let isPrivate):
                    menuPipeline.clearState(emitStopTracking: true)
                    provider.noteSurfaceFailure(.securityExcluded)
                    return failure("policy-boundary", isPrivate ? .browserExcluded : .secureField)
                case .verifiedNormal:
                    if clock.monotonicMs >= ticket.deadlineMonotonicMs {
                        return failure("stale", .readDeadline)
                    }
                    verifiedNormalBrowser = true
                case .inconclusive:
                    if clock.monotonicMs >= ticket.deadlineMonotonicMs {
                        return failure("stale", .readDeadline)
                    }
                }
            }
            if ticket.policy.menuActions == true, !secureInputDetected, provider.app != nil,
               clock.monotonicMs < ticket.deadlineMonotonicMs {
                installObserver(for: provider, ticket: ticket)
                menuPipeline.ensureMenuMonitor(ticket)
            }
            var unavailable = failure("focus-unavailable", .focusedFieldUnavailable)
            let nonBrowserVerified = !provider.shouldBlockPrivateWindows &&
                provider.app != nil &&
                provider.surfaceFailure?.isRequiredBoundaryFailure != true
            if (nonBrowserVerified || verifiedNormalBrowser),
               !secureInputDetected, provider.surfaceFailure != .securityExcluded {
                unavailable.nonPrivateWindowVerified = true
            }
            return unavailable
        }
        let changed = invalidatedFocus || identity == nil || previousField != nil ||
            previousWindow.map { !CFEqual($0, window) } != false
        if changed {
            serial += 1; baseline.reset(); nodeMap.reset()
            // nodeId is an unused opaque DTO slot in this mode, NOT a fake focus.
            identity = WorkerSurfaceIdentity(sessionId: id, windowId: UUID().uuidString, nodeId: UUID().uuidString,
                surfaceId: UUID().uuidString, windowGeneration: serial, focusGeneration: serial)
        }
        installObserver(for: provider, ticket: ticket)
        if ticket.policy.menuActions == true { menuPipeline.ensureMenuMonitor(ticket) }
        guard let identity else {
            provider.noteSurfaceFailure(.anchorUnavailable)
            return failure("read-error", .surfaceAnchorUnavailable)
        }
        if ticket.skipSurface == true {
            // Dual-Worker fast path: skip full tree walk in `InputSessionWorker`,
            // revalidate the unfocused window boundary, and emit a non-PII anchor
            // for `SurfaceReadWorker`.
            provider.beginFinalWindowValidation(hardDeadlineMs: ticket.deadlineMonotonicMs)
            guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
                provider.noteSurfaceFailure(.boundaryIncomplete); return failure("stale", .readDeadline)
            }
            mark(.finalField)
            guard provider.remainsSameFocusAndWindow(onBoundaryFailure: { provider.noteSurfaceFailure($0) }) else {
                if secureInputDetected {
                    return failure("secure-input-active", .secureField)
                }
                if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                    menuPipeline.clearState(emitStopTracking: true)
                    provider.noteSurfaceFailure(.securityExcluded)
                    return failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
                }
                provider.noteSurfaceFailure(.boundaryUnverified); return failure("stale", .focusChanged)
            }
            guard focusInvalidationSerial == anchorEpoch else {
                provider.noteSurfaceFailure(.boundaryUnverified); return failure("stale", .focusChanged)
            }
            if let finalFailure = verifyFinalDesktopAuthority(ticket: ticket) {
                return failure(finalFailure.reason, finalFailure.code)
            }
            guard inputFailure == nil else { return failure(inputFailure!, .inputTextReadUnavailable) }
            guard focusInvalidationSerial == anchorEpoch else { return failure("stale", .focusChanged) }
            guard !secureInputDetected else { return failure("secure-input-active", .secureField) }
            guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
            guard let anchor = buildSurfaceAnchor(
                application: app,
                identity: identity,
                privateState: provider.privateState,
                focusAbsent: true,
                focusRole: nil,
                fieldFacts: nil,
                windowFacts: provider.lastWindowMetadata
            ) else {
                provider.noteSurfaceFailure(.anchorUnavailable)
                var unavailable = failure("focus-unavailable", .focusedFieldUnavailable)
                unavailable.nonPrivateWindowVerified = true
                return unavailable
            }
            var result = ReadResult(token: ticket.token, application: app, diagnostic: .init(code: .focusedFieldUnavailable),
                captureStartMs: started, captureEndMs: max(started, clock.unixMs))
            result.diagnosticApplication = app
            result.focusAbsent = true; result.enablement = enablement; result.sessionIdentity = identity
            result.privateState = provider.privateState
            result.surfaceAnchor = anchor
            previousField = nil; previousWindow = window; invalidatedFocus = false
            result.observerStatus = sessionObserver.state
            result.nonPrivateWindowVerified = true
            accepted = true
            return result
        }
        surfaceAttempted = true
        mark(.surface)
        guard let tree = provider.readSurface(scope: "window", maxNodes: ticket.policy.maxTreeNodes ?? 64,
                  maxText: min(8192, ticket.policy.maxTextCodeUnits)) else {
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                menuPipeline.clearState(emitStopTracking: true)
                provider.noteSurfaceFailure(.securityExcluded)
                return failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
            }
            let failedResult: ReadResult
            if let surfaceFailure = provider.surfaceFailure,
               let code = ReadDiagnostic.Code(rawValue: surfaceFailure.rawValue) {
                failedResult = failure(surfaceFailure.gapReason, code)
            } else {
                provider.noteSurfaceFailure(.providerUnavailable)
                failedResult = failure("read-error", .surfaceProviderUnavailable)
            }
            var annotated = failedResult
            if !secureInputDetected, provider.surfaceFailure?.isRequiredBoundaryFailure != true {
                annotated.nonPrivateWindowVerified = true
            }
            return annotated
        }
        guard !tree.nodes.isEmpty else {
            provider.noteSurfaceFailure(.providerUnavailable)
            var emptyResult = failure("read-error", .surfaceProviderUnavailable)
            if !secureInputDetected { emptyResult.nonPrivateWindowVerified = true }
            return emptyResult
        }
        // The shared surface AX counter remains active through these hard-phase
        // checks; no reset/refund and no authorization from cached window metadata.
        provider.beginFinalWindowValidation(hardDeadlineMs: ticket.deadlineMonotonicMs)
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            // A delivered candidate cannot be retained without this final proof.
            provider.noteSurfaceFailure(.boundaryIncomplete); return failure("stale", .readDeadline)
        }
        mark(.finalField)
        guard provider.remainsSameFocusAndWindow(onBoundaryFailure: { provider.noteSurfaceFailure($0) }) else {
            if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
                menuPipeline.clearState(emitStopTracking: true)
                provider.noteSurfaceFailure(.securityExcluded)
                return failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
            }
            provider.noteSurfaceFailure(.boundaryUnverified); return failure("stale", .focusChanged)
        }
        // A notification invalidates the old anchor, but need not mean AX
        // returned a different object. Preserve the unclassified boundary code.
        guard focusInvalidationSerial == anchorEpoch else {
            provider.noteSurfaceFailure(.boundaryUnverified); return failure("stale", .focusChanged)
        }
        if let finalFailure = verifyFinalDesktopAuthority(ticket: ticket) {
            return failure(finalFailure.reason, finalFailure.code)
        }
        guard inputFailure == nil else { return failure(inputFailure!, .inputTextReadUnavailable) }
        guard focusInvalidationSerial == anchorEpoch else { return failure("stale", .focusChanged) }
        guard !secureInputDetected else { return failure("secure-input-active", .secureField) }
        guard provider.actualTextReadUnits <= 8192 else { return failure("read-error", .textResultInvalid) }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        var result = ReadResult(token: ticket.token, application: app, diagnostic: .init(code: .focusedFieldUnavailable),
            captureStartMs: started, captureEndMs: max(started, clock.unixMs))
        result.diagnosticApplication = app
        result.focusAbsent = true; result.enablement = enablement; result.sessionIdentity = identity
        result.privateState = provider.privateState
        guard let prepared = prepareSurface(tree, focus: nil) else { return failure("read-error", .textResultInvalid) }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        result.surface = commitSurface(tree, prepared: prepared, surfaceId: identity.surfaceId, scope: "window")
        result.captureEndMs = max(started, clock.unixMs)
        previousField = nil; previousWindow = window; invalidatedFocus = false
        result.observerStatus = sessionObserver.state
        result.nonPrivateWindowVerified = true
        accepted = true
        return result
    }

    func read(_ ticket: ReadTicket) -> ReadResult {
        debugReadId += 1
        input?.debugReadId = debugReadId
        let started = clock.unixMs
        activeReadDeadline = ticket.deadlineMonotonicMs
        mark(.authority)
        defer { activeReadDeadline = nil; mark(.completed) }
        // Provider is strictly scoped to this read invocation so AXUIElement
        // handles are never retained across reads.
        var activeProvider: AXFieldProvider?
        var surfaceAttempted = false
        let fastOnly = ticket.focusedFastOnly == true
        let skipSurface = ticket.skipSurface == true
        var diagnosticApplication: ApplicationIdentity?
        func failure(_ reason: String, _ code: ReadDiagnostic.Code? = nil) -> ReadResult {
            invalidateReadFailure(code, reason: reason)
            var result = ReadResult(token: ticket.token, reason: reason, diagnostic: code.map { ReadDiagnostic(code: $0) }, captureStartMs: started, captureEndMs: max(started, clock.unixMs))
            if !fastOnly, !skipSurface, ticket.policy.captureScope == "region" || ticket.policy.captureScope == "window" {
                Self.recordSurfaceFailureForReadError(provider: activeProvider, code: code, surfaceAttempted: surfaceAttempted)
                result.surfaceFailure = activeProvider?.surfaceFailure
            }
            if code != .secureField, result.surfaceFailure != .securityExcluded,
               !reason.hasPrefix("secure-input-") { result.diagnosticApplication = diagnosticApplication }
            return result
        }
        currentTicket = ticket
        if ticket.policy.inputText == true, let inputFailure { return failure(inputFailure) }
        guard !secureInputDetected else { return failure("secure-input-active") }
        guard desktopReadable() else { return failure(secureInputDetected ? "secure-input-active" : "desktop-unavailable", .desktopUnavailable) }
        guard !WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) else { suppressSecureInput(); return failure("secure-input-active", .secureField) }
        guard WorkerProgress.withValue(api: .axIsProcessTrusted, { AXIsProcessTrusted() }) else { return failure("permission-denied", .accessibilityDenied) }
        let application: (application: NSRunningApplication, applicationId: String)
        switch ApplicationAvailability.application(WorkerProgress.withValue(api: .frontmostApplication, { NSWorkspace.shared.frontmostApplication }),
            bundleIdentifier: { $0.bundleIdentifier }) {
        case .success(let observed): application = observed
        case .failure(let rejection):
            ApplicationAvailability.record(rejection, phase: .sessionApplication, readId: debugReadId)
            return failure("policy-boundary", .applicationUnavailable)
        }
        let running = application.application, applicationId = application.applicationId
        if case let .denied(reason, code) = ApplicationPolicy.evaluate(applicationId, policy: ticket.policy) {
            menuPipeline.clearState()
            return failure(reason, code)
        }
        let app: ApplicationIdentity
        switch WorkerProgress.withValue(api: .applicationIdentity, { AppIdentityGate.identityObservation(running) }) {
        case .success(let observed): app = observed
        case .failure(let rejection):
            ApplicationAvailability.record(rejection, phase: .sessionIdentity, readId: debugReadId)
            return failure("policy-boundary", .applicationUnavailable)
        }
        guard AppIdentityGate.permittedApplication(running, policy: ticket.policy) else { menuPipeline.clearState(); return failure("policy-boundary", .browserExcluded) }
        guard boundApplication == nil || boundApplication == app else { menuPipeline.clearState(); return failure("session-app-changed", .focusChanged) }
        boundApplication = app
        if let hint = ticket.hint, hint.application != app { return failure("stale", .focusChanged) }
        diagnosticApplication = app
        CollectorDebugTrace.record("session-read-context", numbers: ["readId": debugReadId, "targetPid": Int64(app.processId)],
            strings: ["applicationId": app.applicationId, "applicationName": running.localizedName ?? "unknown"])
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        let adapter = AppAdapterRegistry.shared.adapter(for: app.applicationId)
        mark(.enablement)
        let enabled = enablement.acquire(
            applicationId: app.applicationId,
            policy: ticket.policy,
            activation: adapter.spec.activation,
            provider: NativeAXEnablementProvider(pid: app.processId, timeoutMs: ticket.policy.readTimeoutMs, hardDeadlineMs: ticket.deadlineMonotonicMs),
            allowWrite: ticket.readOnlyAXEnablement != true
        )
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        let provider = AXFieldProvider(
            expected: app,
            timeoutMs: ticket.policy.readTimeoutMs,
            policy: ticket.policy,
            adapter: adapter,
            privateState: AppIdentityGate.privateState(for: running)
        )
        provider.debugReadId = debugReadId
        if ticket.policy.inputText == true {
            if let inputFailure { return failure(inputFailure) }
            guard CGPreflightListenEventAccess() else {
                inputFailure = "input-monitoring-required"; return failure("input-monitoring-required")
            }
            if inputAttempted, input?.isHealthy != true {
                inputFailure = "input-monitoring-disabled"; return failure("input-monitoring-disabled")
            }
            if WorkerProgress.withValue(api: .isSecureEventInputEnabled, { IsSecureEventInputEnabled() }) {
                suppressSecureInput(); return failure("secure-input-active", .secureField)
            }
            provider.recoverableFocusDeadline = ticket.deadlineMonotonicMs
        }
        provider.secureInput = { [weak self] in self?.suppressSecureInput() }
        provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs
        activeProvider = provider
        mark(.focusedReader)
        var result = BoundedTextReader().read(
            ticket: ticket,
            provider: provider,
            clock: clock,
            staticTextProbe: adapter.spec.staticTextProbe
        )
        guard !secureInputDetected else { return failure("secure-input-active", .secureField) }
        // Pre-focus application rejections happened before AX focus/surface work:
        // avoid attaching the prior app's diagnosticApplication or a bogus anchorUnavailable.
        if provider.app == nil {
            if result.reason == "application-excluded" ||
               result.diagnostic?.code == .applicationNotAllowed ||
               result.diagnostic?.code == .browserExcluded {
                menuPipeline.clearState()
                diagnosticApplication = nil
                return failure(result.reason ?? "policy-boundary", result.diagnostic?.code)
            }
            if result.diagnostic?.code == .applicationUnavailable {
                diagnosticApplication = nil
                return failure("policy-boundary", .applicationUnavailable)
            }
            if result.diagnostic?.code == .focusChanged {
                return failure("stale", .focusChanged)
            }
        }
        if result.diagnostic?.code != .secureField { result.diagnosticApplication = diagnosticApplication }
        result.enablement = enabled
        if provider.privateWindowBlocked || provider.surfaceFailure == .securityExcluded {
            menuPipeline.clearState(emitStopTracking: true)
            provider.noteSurfaceFailure(.securityExcluded)
            var blocked = failure("policy-boundary", provider.privateWindowBlocked ? .browserExcluded : .secureField)
            blocked.surfaceFailure = .securityExcluded
            blocked.diagnosticApplication = nil
            return blocked
        }
        if !fastOnly, provider.field == nil, ticket.policy.captureScope == "window",
           adapter.spec.windowAnchor.allowsUnfocusedWindow,
           result.diagnostic?.code == .focusedFieldUnavailable,
           provider.canFallbackToUnfocusedWindow {
            return readUnfocusedWindow(ticket, provider: provider, application: app, started: started, enablement: enabled)
        }
        guard let field = provider.field, let window = provider.window else {
            // Failed resolution closes the old input context and forces the next
            // successful read to rebaseline, even if AX returns the same handles.
            input?.invalidate(); currentInputContext = nil; invalidatedFocus = true
            baseline.reset(); nodeMap.reset()
            let canVerifyNonPrivate = !provider.privateWindowBlocked && !secureInputDetected &&
                provider.app != nil && provider.surfaceFailure != .securityExcluded &&
                result.diagnostic?.code != .secureField &&
                result.reason != "application-excluded" && result.reason != "policy-boundary"
            if canVerifyNonPrivate {
                if !provider.shouldBlockPrivateWindows,
                   provider.surfaceFailure?.isRequiredBoundaryFailure != true,
                   result.diagnostic?.code != .focusChanged {
                    result.nonPrivateWindowVerified = true
                } else if provider.shouldBlockPrivateWindows, ticket.policy.inputActivity == true, !fastOnly, clock.monotonicMs < ticket.deadlineMonotonicMs {
                    switch provider.checkForegroundBrowserWindowPrivacy() {
                    case .privateOrSensitive(let isPrivate):
                        menuPipeline.clearState(emitStopTracking: true)
                        provider.noteSurfaceFailure(.securityExcluded)
                        var blocked = failure("policy-boundary", isPrivate ? .browserExcluded : .secureField)
                        blocked.surfaceFailure = .securityExcluded
                        blocked.diagnosticApplication = nil
                        return blocked
                    case .verifiedNormal:
                        if clock.monotonicMs >= ticket.deadlineMonotonicMs {
                            return failure("stale", .readDeadline)
                        }
                        result.nonPrivateWindowVerified = true
                    case .inconclusive:
                        if clock.monotonicMs >= ticket.deadlineMonotonicMs {
                            return failure("stale", .readDeadline)
                        }
                    }
                }
            }
            if ticket.policy.menuActions == true, !provider.privateWindowBlocked, !secureInputDetected,
               provider.app != nil, provider.surfaceFailure != .securityExcluded,
               result.diagnostic?.code != .secureField,
               result.reason != "application-excluded", result.reason != "policy-boundary",
               clock.monotonicMs < ticket.deadlineMonotonicMs {
                installObserver(for: provider, ticket: ticket)
                menuPipeline.ensureMenuMonitor(ticket)
            }
            if !fastOnly, !skipSurface, ticket.policy.captureScope == "region" || ticket.policy.captureScope == "window" { result.surfaceFailure = provider.surfaceFailure ?? .anchorUnavailable }
            return result
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        mark(.fieldGate)
        let focusRole = provider.role()
        let textFocus = ["AXTextField", "AXTextArea", "AXStaticText"].contains(focusRole)
        let focusSecurity = provider.secureStatus()
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        guard focusSecurity != .sensitive, !textFocus || ticket.policy.allows(focusSecurity) else {
            var failed = failure("stale", focusSecurity == .sensitive ? .secureField : .fieldSecurityUnknown)
            if focusSecurity != .sensitive { failed.nonPrivateWindowVerified = true }
            return failed
        }
        // Each optional channel is independent of prefix-text availability. A
        // menu focus is not text, but an explicitly requested window tree can
        // still be traversed with per-leaf safety checks; no input is permitted.
        result.application = app
        let changed = invalidatedFocus || identity == nil || previousField.map { !CFEqual($0, field) } != false || previousWindow.map { !CFEqual($0, window) } != false
        if changed {
            // Discard any stale buffered input immediately, but defer committing
            // the new identity/handles until final validation succeeds so a late
            // read failure can never desync Worker and Collector generations.
            input?.invalidate()
            currentInputContext = nil
        }
        result.privateState = provider.privateState
        installObserver(for: provider, ticket: ticket)
        if ticket.policy.menuActions == true { menuPipeline.ensureMenuMonitor(ticket) }
        result.observerStatus = sessionObserver.state
        var remaining = max(0, 8192 - provider.actualTextReadUnits - (ticket.policy.inputText == true ? 2048 : 0))
        let scopeNeedsSurface = ticket.policy.captureScope == "region" || ticket.policy.captureScope == "window"
        let surfaceRequested = !fastOnly && !skipSurface && scopeNeedsSurface
        let wantsSurfaceAnchor = !fastOnly && skipSurface && scopeNeedsSurface
        var pendingSurface: AXSurfaceCapture?
        var anchorWindowFacts: AXMetadataBatch.Snapshot?
        var anchorFieldFacts: AXMetadataBatch.Snapshot?
        // A soft timeout drops optional channels, not already-read focused text.
        // Fast submit reads skip selection and surface traversal to finish in 2-3 AX IPCs.
        if !fastOnly {
            if let optionalDeadline = AXPhaseBudget.optionalDeadline(nowMs: clock.monotonicMs, hardDeadlineMs: ticket.deadlineMonotonicMs) {
                provider.deadlineMonotonicMs = optionalDeadline
                defer { provider.deadlineMonotonicMs = ticket.deadlineMonotonicMs }
                mark(.selection)
                if ticket.policy.selectionCapture == true, let selected = provider.readSelection(maxUnits: min(remaining, ticket.policy.maxTextCodeUnits)) {
                    result.selection = selected
                }
                remaining = max(0, 8192 - provider.actualTextReadUnits - (ticket.policy.inputText == true ? 2048 : 0))
                if wantsSurfaceAnchor, clock.monotonicMs < optionalDeadline {
                    // Read fresh window metadata here (not stale pre-text `lastWindowMetadata`)
                    // so browser tab-title updates or window moves match `SurfaceReadWorker`.
                    let windowFacts = provider.metadata(window)
                    if windowFacts.hasSensitiveEvidence {
                        menuPipeline.clearState(emitStopTracking: true)
                        provider.noteSurfaceFailure(.securityExcluded)
                        var blocked = failure("policy-boundary", .secureField)
                        blocked.surfaceFailure = .securityExcluded
                        blocked.diagnosticApplication = nil
                        return blocked
                    }
                    if windowFacts.status != .success {
                        let timedOut = windowFacts.status == .notPermitted || clock.monotonicMs >= optionalDeadline
                        provider.noteSurfaceFailure(timedOut ? .timeBudget : .boundaryUnverified)
                    } else if provider.rejectIfPrivateWindow(window, facts: windowFacts) {
                        menuPipeline.clearState(emitStopTracking: true)
                        provider.noteSurfaceFailure(.securityExcluded)
                        var blocked = failure("policy-boundary", .browserExcluded)
                        blocked.surfaceFailure = .securityExcluded
                        blocked.diagnosticApplication = nil
                        return blocked
                    } else if !TextSecurityGate.mayTraverse(subrole: windowFacts.subroleRead, protectedContent: windowFacts.protectedRead) {
                        provider.noteSurfaceFailure(.boundaryUnverified)
                    } else {
                        let fieldFacts = provider.metadata(field)
                        if fieldFacts.hasSensitiveEvidence {
                            menuPipeline.clearState(emitStopTracking: true)
                            provider.noteSurfaceFailure(.securityExcluded)
                            var blocked = failure("policy-boundary", .secureField)
                            blocked.surfaceFailure = .securityExcluded
                            blocked.diagnosticApplication = nil
                            return blocked
                        }
                        if fieldFacts.status == .success,
                           TextSecurityGate.mayTraverse(subrole: fieldFacts.subroleRead, protectedContent: fieldFacts.protectedRead) {
                            anchorWindowFacts = windowFacts
                            anchorFieldFacts = fieldFacts
                        } else if fieldFacts.status == .notPermitted || clock.monotonicMs >= optionalDeadline {
                            provider.noteSurfaceFailure(.timeBudget)
                        } else {
                            provider.noteSurfaceFailure(.boundaryUnverified)
                        }
                    }
                }
                if surfaceRequested, let scope = ticket.policy.captureScope {
                    if clock.monotonicMs < optionalDeadline {
                        surfaceAttempted = true
                        mark(.surface)
                        if let tree = provider.readSurface(scope: scope, maxNodes: ticket.policy.maxTreeNodes ?? 64, maxText: min(remaining, ticket.policy.maxTextCodeUnits)) {
                            pendingSurface = tree
                            remaining -= provider.surfaceReadUnits
                        } else {
                            if provider.privateWindowBlocked {
                                menuPipeline.clearState(emitStopTracking: true)
                                provider.noteSurfaceFailure(.securityExcluded)
                                var blocked = failure("policy-boundary", .browserExcluded)
                                blocked.surfaceFailure = .securityExcluded
                                blocked.diagnosticApplication = nil
                                return blocked
                            }
                            result.surfaceFailure = provider.surfaceFailure ?? .providerUnavailable
                        }
                    } else { provider.noteSurfaceFailure(.notStartedBudget); result.surfaceFailure = .notStartedBudget }
                }
            } else if surfaceRequested { provider.noteSurfaceFailure(.notStartedBudget); result.surfaceFailure = .notStartedBudget }
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else {
            if pendingSurface != nil { provider.noteSurfaceFailure(.boundaryIncomplete) }
            return failure("stale", .readDeadline)
        }
        if surfaceRequested && pendingSurface == nil {
            result.surfaceFailure = provider.surfaceFailure ?? .notStartedBudget
        }
        mark(.finalField)
        let sameFocus = surfaceAttempted
            ? provider.remainsSameFocusAndWindow(onBoundaryFailure: { provider.noteSurfaceFailure($0) })
            : provider.remainsSameFocusAndWindow()
        var finalRoleFailure: SurfaceReadFailure?
        let finalRole = surfaceAttempted
            ? provider.finalSurfaceRole(onBoundaryFailure: { finalRoleFailure = $0 })
            : provider.role()
        if surfaceAttempted && finalRole == "AXSecureTextField" { provider.noteSurfaceFailure(.securityExcluded) }
        if surfaceAttempted && finalRole != focusRole {
            // A missing role isn't a positive contradiction. Only use its typed
            // cause when this comparison actually rejected the candidate.
            if let finalRole, let focusRole, !finalRole.isEmpty, !focusRole.isEmpty {
                provider.noteSurfaceFailure(.boundaryMismatch)
            } else {
                provider.noteSurfaceFailure(finalRoleFailure ?? .boundaryUnverified)
            }
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        guard sameFocus, finalRole == focusRole else { return failure("stale", .focusChanged) }
        let finalSecurity = surfaceAttempted && textFocus
            ? provider.finalSurfaceSecurity(onBoundaryFailure: { provider.noteSurfaceFailure($0) })
            : provider.secureStatus()
        if surfaceAttempted {
            if finalSecurity == .sensitive { provider.noteSurfaceFailure(.securityExcluded) }
            else if textFocus && !ticket.policy.allows(finalSecurity) { provider.noteSurfaceFailure(.boundaryUnverified) }
        }
        guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
        guard finalSecurity != .sensitive, !textFocus || ticket.policy.allows(finalSecurity) else {
            var failed = failure("stale", finalSecurity == .sensitive ? .secureField : .fieldSecurityUnknown)
            if finalSecurity != .sensitive { failed.nonPrivateWindowVerified = true }
            return failed
        }
        if let finalFailure = verifyFinalDesktopAuthority(ticket: ticket) {
            return failure(finalFailure.reason, finalFailure.code)
        }
        // Transactionally commit a new focus identity only after final authority
        // checks pass; roll back cleanly if any post-gate step aborts before return.
        var accepted = false
        defer {
            if !accepted && changed {
                identity = nil
                previousField = nil
                previousWindow = nil
                invalidatedFocus = true
                baseline.reset()
                nodeMap.reset()
                currentInputContext = nil
                input?.invalidate()
            }
        }
        if changed {
            serial += 1; baseline.reset(); nodeMap.reset()
            identity = WorkerSurfaceIdentity(sessionId: id, windowId: UUID().uuidString, nodeId: nodeID(field), surfaceId: UUID().uuidString, windowGeneration: serial, focusGeneration: serial)
            previousField = field; previousWindow = window
        }
        let frozen = identity!
        result.sessionIdentity = frozen
        currentInputContext = InputTextContext(target: InputTextTarget(application: app, deviceId: ticket.deviceId, osSessionId: ticket.osSessionId, desktopId: ticket.desktopId, windowId: frozen.windowId, windowGeneration: frozen.windowGeneration), surfaceId: frozen.surfaceId, captureEpoch: ticket.captureEpoch,
            foregroundGeneration: (ticket.foregroundGeneration ?? 0) + (changed ? 1 : 0), focusGeneration: (ticket.focusGeneration ?? 0) + (changed ? 1 : 0), policyRevision: ticket.policyRevision,
            privateState: provider.privateState == "user-authorized" ? .userAuthorized : .normal, fieldSecurity: ticket.policy.fieldSecurityMode)
        inputContextEstablishedNanoseconds = DispatchTime.now().uptimeNanoseconds
        if ticket.policy.inputText == true { traceInput(.contextEstablish, .accepted, role: focusRole.flatMap { InputTextFieldRole(rawValue: $0) }) }
        if ticket.policy.inputText == true, !inputAttempted {
            mark(.inputBegin)
            let capture = InputTextCapture(policy: ticket.policy, safetyProvider: { [weak self] in self?.safety($0) ?? .failure(.stale) })
            capture.debugReadId = debugReadId
            capture.gap = { [weak self] reason in
                guard let self else { return }; self.dirty = true
                if self.inputGaps.count < 4 { self.inputGaps.append(reason.rawValue) }
            }
            capture.disabled = { [weak self] reason in self?.inputFailure = reason; self?.dirty = true }
            capture.secureInput = { [weak self] in self?.suppressSecureInput() }
            capture.submitTrigger = { [weak self] in
                guard let self, !self.secureInputDetected else { return }
                self.submitDirty = true
            }
            if capture.begin() { input = capture; inputAttempted = true }
            else if capture.reason == "secure-input-active" { suppressSecureInput() }
            else { inputAttempted = true; inputFailure = capture.reason }
        }
        if let inputFailure { return failure(inputFailure) }
        mark(.inputDrain)
        let pending = input?.drainPending() ?? []
        guard !secureInputDetected else { return failure("secure-input-active", .secureField) }
        guard provider.actualTextReadUnits <= 8192 else { return failure("read-error", .textResultInvalid) }
        remaining = max(0, 8192 - provider.actualTextReadUnits)
        result.inputRecords = pending.filter { record in
            guard record.text.utf16.count <= remaining else { if inputGaps.count < 4 { inputGaps.append("budget") }; return false }
            remaining -= record.text.utf16.count; return true
        }
        if let pendingSurface {
            guard let prepared = prepareSurface(pendingSurface, focus: field) else { return failure("read-error", .textResultInvalid) }
            // Stable-ID allocation is local and bounded, but it may still cross
            // the ticket cutoff. Never advance a baseline for a late candidate.
            guard clock.monotonicMs < ticket.deadlineMonotonicMs else { return failure("stale", .readDeadline) }
            result.surface = commitSurface(pendingSurface, prepared: prepared, surfaceId: frozen.surfaceId,
                scope: ticket.policy.captureScope!)
        } else if wantsSurfaceAnchor {
            if let anchor = buildSurfaceAnchor(
                application: app,
                identity: frozen,
                privateState: provider.privateState,
                focusAbsent: false,
                focusRole: focusRole,
                fieldFacts: anchorFieldFacts,
                windowFacts: anchorWindowFacts
            ) {
                result.surfaceAnchor = anchor
            } else {
                result.surfaceFailure = provider.surfaceFailure ?? (anchorWindowFacts != nil ? .anchorUnavailable : .notStartedBudget)
            }
        }
        previousField = field; previousWindow = window; invalidatedFocus = false
        result.nonPrivateWindowVerified = true
        accepted = true
        result.inputGaps = inputGaps; inputGaps.removeAll()
        result.captureEndMs = max(started, clock.unixMs)
        return result
    }

    deinit {
        input?.end()
        menuPipeline?.clearState()
        sessionObserver?.remove(forProcessExit: retiringForProcessExit)
        enablement.release()
    }
}
