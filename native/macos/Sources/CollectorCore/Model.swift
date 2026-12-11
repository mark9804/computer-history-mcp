import Foundation
import HistoryContract

public enum DesktopStatus: String { case unlocked, locked, unknown }
public enum SecureStatus: String { case safe, notDeclaredSensitive = "not-declared-sensitive", sensitive, unknown }

public struct CapturePolicy: Codable, Equatable {
    public enum TextRangeBasis: String, Equatable, Sendable { case prefix, visible }
    public enum ApplicationScopeMode: String, Equatable, Sendable { case allowlist, denylist }
    public enum CaptureScopeMode: String, Equatable, Sendable { case focused, region, window }
    public enum FieldSecurityMode: String, Equatable, Sendable { case strict, denylist }

    public static let supportedVisualOcrLanguages: [String] = [
        "en-US",
        "zh-Hans",
        "zh-Hant",
        "ja-JP",
        "ko-KR",
    ]

    public var enabled: Bool
    /// Absent in older policies; only an explicit true enables coarse input metrics.
    public var inputActivity: Bool?
    /// Omission preserves the original bounded focused-field prefix scope.
    public var textRange: String?
    /// Delay after a read completes; absent policies retain the native default.
    public var sampleIntervalMs: Int?
    /// Explicit per-app opt-in for Layer 1 visual OCR fallback; defaults to disabled (`[]`).
    public var visualFallbackApplicationIds: [String]?
    /// Ordered recognition languages for visual OCR; defaults to `["en-US"]`.
    public var visualOcrLanguages: [String]?
    public var allowedApplicationIds: [String]
    public var applicationScope: String?
    public var excludedApplicationIds: [String]?
    public var allowBrowserContent: Bool?
    public var axCompatibility: Bool?
    public var textMarkers: Bool?
    public var captureScope: String?
    public var maxTreeNodes: Int?
    public var inputText: Bool?
    public var selectionCapture: Bool?
    /// Absent in older policies; only an explicit true enables foreground top menu bar capture.
    public var menuActions: Bool?
    /// Omission preserves legacy strict field classification; denylist is explicit.
    public var fieldSecurity: String?
    public var maxTextCodeUnits: Int
    public var maxPending: Int
    public var debounceMs: Int
    public var maxWaitMs: Int
    public var readTimeoutMs: Int

    public init(_ json: JSONValue) throws {
        self = try JSONDecoder().decode(Self.self, from: json.canonicalData())
    }
    public init(enabled: Bool = true, inputActivity: Bool? = false, textRange: String? = nil, sampleIntervalMs: Int? = nil, allowedApplicationIds: [String] = ["test.allowed"], maxTextCodeUnits: Int = 128, maxPending: Int = 8, debounceMs: Int = 10, maxWaitMs: Int = 50, readTimeoutMs: Int = 200, applicationScope: String? = nil, excludedApplicationIds: [String]? = nil, allowBrowserContent: Bool? = nil, axCompatibility: Bool? = nil, textMarkers: Bool? = nil, captureScope: String? = nil, maxTreeNodes: Int? = nil, inputText: Bool? = nil, selectionCapture: Bool? = nil, fieldSecurity: String? = nil, menuActions: Bool? = nil, visualFallbackApplicationIds: [String]? = nil, visualOcrLanguages: [String]? = nil) {
        self.enabled = enabled; self.inputActivity = inputActivity; self.textRange = textRange; self.sampleIntervalMs = sampleIntervalMs
        self.visualFallbackApplicationIds = visualFallbackApplicationIds
        self.visualOcrLanguages = visualOcrLanguages
        self.allowedApplicationIds = allowedApplicationIds
        self.applicationScope = applicationScope; self.excludedApplicationIds = excludedApplicationIds
        self.allowBrowserContent = allowBrowserContent; self.axCompatibility = axCompatibility; self.textMarkers = textMarkers
        self.captureScope = captureScope; self.maxTreeNodes = maxTreeNodes; self.inputText = inputText; self.selectionCapture = selectionCapture
        self.menuActions = menuActions
        self.fieldSecurity = fieldSecurity
        self.maxTextCodeUnits = maxTextCodeUnits; self.maxPending = maxPending
        self.debounceMs = debounceMs; self.maxWaitMs = maxWaitMs; self.readTimeoutMs = readTimeoutMs
    }
    public var textRangeBasis: TextRangeBasis? {
        textRange.map(TextRangeBasis.init(rawValue:)) ?? .prefix
    }
    public var applicationScopeMode: ApplicationScopeMode? {
        applicationScope.map(ApplicationScopeMode.init(rawValue:)) ?? .allowlist
    }
    public var captureScopeMode: CaptureScopeMode? {
        captureScope.map(CaptureScopeMode.init(rawValue:)) ?? .focused
    }
    public var fieldSecuritySetting: FieldSecurityMode? {
        fieldSecurity.map(FieldSecurityMode.init(rawValue:)) ?? .strict
    }
    public var resolvedVisualOcrLanguages: [String] {
        guard let langs = visualOcrLanguages, !langs.isEmpty else { return ["en-US"] }
        return langs
    }
    private static func isValidAppId(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf16.count <= 256,
              let match = id.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$", options: .regularExpression) else {
            return false
        }
        return match == id.startIndex..<id.endIndex
    }
    private static func isValidAppIdList(_ ids: [String]) -> Bool {
        ids.count <= 64 &&
            Set(ids.map { $0.lowercased() }).count == ids.count &&
            ids.allSatisfy(isValidAppId)
    }
    private static func isValidVisualOcrLanguages(_ langs: [String]?) -> Bool {
        guard let langs else { return true }
        return (1...4).contains(langs.count) &&
            Set(langs).count == langs.count &&
            langs.allSatisfy(supportedVisualOcrLanguages.contains)
    }
    /// Also checked at the one-shot worker boundary, which decodes its private
    /// ticket rather than the public Configure schema. Unknown scopes never widen.
    public var hasValidTextSettings: Bool {
        textRangeBasis != nil &&
            applicationScopeMode != nil &&
            captureScopeMode != nil &&
            fieldSecuritySetting != nil &&
            (sampleIntervalMs == nil || (1_000...30_000).contains(sampleIntervalMs!)) &&
            (maxTreeNodes == nil || (1...96).contains(maxTreeNodes!)) &&
            (1...8192).contains(maxTextCodeUnits) &&
            (1...64).contains(maxPending) &&
            (0...2_000).contains(debounceMs) &&
            (max(1, debounceMs)...5_000).contains(maxWaitMs) &&
            (1...5_000).contains(readTimeoutMs) &&
            Self.isValidAppIdList(allowedApplicationIds) &&
            Self.isValidAppIdList(excludedApplicationIds ?? []) &&
            Self.isValidAppIdList(visualFallbackApplicationIds ?? []) &&
            Self.isValidVisualOcrLanguages(visualOcrLanguages)
    }
    public var fieldSecurityMode: String { fieldSecurity ?? "strict" }
    /// Static helper avoiding throwaway `CapturePolicy` allocations in hot paths.
    public static func contentGateSecure(forFieldSecurity value: String?) -> String {
        (value ?? "strict") == "denylist" ? SecureStatus.notDeclaredSensitive.rawValue : SecureStatus.safe.rawValue
    }
    /// Central permission decision: provider failures never become absence.
    public func allows(_ status: SecureStatus) -> Bool {
        guard let mode = fieldSecuritySetting else { return false }
        return status == .safe || (mode == .denylist && status == .notDeclaredSensitive)
    }
    /// Uniform conservative evidence, including ordinary fields under denylist.
    public var contentGateSecure: String { Self.contentGateSecure(forFieldSecurity: fieldSecurity) }
    public var usesSessionWorker: Bool {
        axCompatibility == true || textMarkers == true || inputText == true || selectionCapture == true || menuActions == true || (captureScope != nil && captureScopeMode != .focused)
    }
    /// True when surface tree traversal can be delegated to the isolated
    /// `SurfaceReadWorker` process (`region` or `window` capture scopes).
    public var usesDualSurfaceWorker: Bool {
        captureScope == "region" || captureScope == "window"
    }
}


public struct ApplicationIdentity: Codable, Equatable {
    public var applicationId: String
    public var processId: Int32
    public var processStartTime: String
    public init(applicationId: String, processId: Int32, processStartTime: String) {
        self.applicationId = applicationId; self.processId = processId; self.processStartTime = processStartTime
    }
}

/// An AppKit activation notification's identity is retained; it is not replaced
/// with a later current application. Reconciliation requests deliberately have no hint.
public struct SourceHint: Codable, Equatable {
    public var application: ApplicationIdentity
    public var eventTimeMs: Int64
    public init(application: ApplicationIdentity, eventTimeMs: Int64) {
        self.application = application; self.eventTimeMs = eventTimeMs
    }
}

public struct ReadTicket: Codable, Equatable {
    public var token: String
    public var policyRevision: Int64
    public var captureEpoch: Int64
    public var policy: CapturePolicy
    public var hint: SourceHint?
    public var deadlineMonotonicMs: Int64
    public var deviceId: String
    public var osSessionId: String
    public var desktopId: String
    public var foregroundGeneration: Int64? = nil
    public var focusGeneration: Int64? = nil
    /// Local diagnostic correlation only; omitted by old internal DTOs and never
    /// copied to public observations, content gates or persistent evidence.
    public var debugRequestId: Int64? = nil
    /// Recovery never replays an AX compatibility setting write with an unknown
    /// outcome. The next worker may inspect but not change the app's settings.
    public var readOnlyAXEnablement: Bool? = nil
    /// When true, read focused field + pending input only, skipping selection and surface tree.
    public var focusedFastOnly: Bool? = nil
    /// When true, `InputSessionWorker` skips inline `readSurface` traversal and
    /// instead emits a non-PII `SurfaceReadAnchor` for `SurfaceReadWorker`.
    public var skipSurface: Bool? = nil
}

public struct TextRead: Codable, Equatable {
    public var text: String
    public var source: String
    public var totalLength: Int?
    public var selection: TextSelection?
    public var rangeStart: Int
    public var rangeBasis: String
    public var complete: Bool
    public var truncated: Bool
    public var missingReasons: [String]
    /// Worker-internal accounting of returned UTF-16, including discarded probe
    /// prefixes. Never exported as a text-evidence field or refunded by selection.
    public var readUnits: Int?
    public var chargedUnits: Int { max(text.utf16.count, readUnits ?? 0) }
    public init(text: String, source: String, totalLength: Int?, selection: TextSelection? = nil, rangeStart: Int = 0, rangeBasis: String = "prefix", complete: Bool, truncated: Bool? = nil, missingReasons: [String], readUnits: Int? = nil) {
        self.text = text; self.source = source; self.totalLength = totalLength; self.selection = selection
        self.rangeStart = rangeStart; self.rangeBasis = rangeBasis
        self.complete = complete; self.truncated = truncated ?? !complete; self.missingReasons = missingReasons
        self.readUnits = readUnits
    }
}
public struct TextSelection: Codable, Equatable {
    public var start: Int
    public var length: Int
    public init(start: Int, length: Int) { self.start = start; self.length = length }
}
/// Pure bounded slicing for the synthetic provider: never fabricate replacement
/// glyphs when a requested UTF-16 boundary bisects a surrogate pair.
public func boundedUTF16Slice(_ text: String, start: Int, length: Int) -> String? {
    let units = Array(text.utf16)
    guard start >= 0, length >= 0, start <= units.count, length <= units.count - start else { return nil }
    guard start == units.count || !(0xDC00...0xDFFF).contains(units[start]) else { return nil }
    var end = start + length
    if end > start && (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
    return String(decoding: units[start..<end], as: UTF16.self)
}

/// Fixed vocabulary only: no provider strings, field content or identifying metadata.
/// Unknown wire values fail decoding instead of reaching a public gap.
public struct ReadDiagnostic: Codable, Equatable, Sendable {
    public enum Code: String, Codable, CaseIterable, Sendable {
        case applicationNotAllowed = "application-not-allowed"
        case applicationUnavailable = "application-unavailable"
        case browserExcluded = "browser-excluded"
        case focusedFieldUnavailable = "focused-field-unavailable"
        case focusedRoleNotText = "focused-role-not-text"
        case secureField = "secure-field"
        case fieldSecurityUnknown = "field-security-unknown"
        case visibleRangeUnavailable = "visible-range-unavailable"
        case textReadUnavailable = "text-read-unavailable"
        case textResultInvalid = "text-result-invalid"
        case focusChanged = "focus-changed"
        case invalidSamplingPolicy = "invalid-sampling-policy"
        case readDeadline = "read-deadline"
        case inputContextUnverified = "input-context-unverified"
        case inputTargetMismatch = "input-target-mismatch"
        case inputRoleNotEditable = "input-role-not-editable"
        case inputVerificationTimeout = "input-verification-timeout"
        case inputFieldSecurityUnknown = "input-field-security-unknown"
        case inputTextBudget = "input-text-budget"
        case inputTextBackpressure = "input-text-backpressure"
        case inputTextReadUnavailable = "input-text-read-unavailable"
        case inputPolicyBoundary = "input-policy-boundary"
        case captureAuthorityChanged = "capture-authority-changed"
        case workerRetirementPending = "worker-retirement-pending"
        case accessibilityDenied = "accessibility-denied"
        case desktopUnavailable = "desktop-unavailable"
        case surfaceNotStartedBudget = "surface-not-started-budget"
        case surfaceCallBudget = "surface-call-budget"
        case surfaceTimeBudget = "surface-time-budget"
        case surfaceAnchorUnavailable = "surface-anchor-unavailable"
        case surfaceBoundaryUnverified = "surface-boundary-unverified"
        case surfaceBoundaryMismatch = "surface-boundary-mismatch"
        case surfaceBoundaryAXFailed = "surface-boundary-ax-failed"
        case surfaceBoundaryIncomplete = "surface-boundary-incomplete"
        case surfaceSecurityExcluded = "surface-security-excluded"
        case surfaceProviderUnavailable = "surface-provider-unavailable"
    }
    public enum Role: String, Codable, CaseIterable, Sendable {
        case textField = "AXTextField"
        case textArea = "AXTextArea"
        case staticText = "AXStaticText"
        case secureTextField = "AXSecureTextField"
        case menuItem = "AXMenuItem"
        case menu = "AXMenu"
        case webArea = "AXWebArea"
        case group = "AXGroup"
        case button = "AXButton"
        case other, unavailable

        public init(normalizing role: String?) {
            self = role.map { Role(rawValue: $0) ?? .other } ?? .unavailable
        }
    }
    public var code: Code
    public var role: Role?
    public init(code: Code, role: Role? = nil) { self.code = code; self.role = role }
    public var json: JSONValue {
        var value: [String: JSONValue] = ["code": .string(code.rawValue)]
        if let role { value["role"] = .string(role.rawValue) }
        return .object(value)
    }
}

public struct ReadResult: Codable {
    public var token: String
    public var application: ApplicationIdentity?
    /// Current read-attempt provider only. Never a content/identity admission permit.
    public var diagnosticApplication: ApplicationIdentity? = nil
    public var text: TextRead?
    public var reason: String?
    public var diagnostic: ReadDiagnostic?
    public var enablement: AXEnablementResult? = nil
    public var sessionIdentity: WorkerSurfaceIdentity? = nil
    public var surface: SurfaceReadResult? = nil
    public var selection: SelectionReadResult? = nil
    public var inputRecords: [InputTextEmission]? = nil
    public var inputGaps: [String]? = nil
    public var privateState: String? = nil
    public var observerStatus: String? = nil
    /// Explicitly observed AX focus absence; never inferred from failed queries.
    /// This private worker marker authorizes no field, selection or input channel.
    public var focusAbsent: Bool? = nil
    /// Only an actually requested, unsuccessful surface attempt reports this.
    /// Independent focused text can still succeed; geometry-only gaps stay coverage.
    public var surfaceFailure: SurfaceReadFailure? = nil
    /// Internal worker-to-engine proof that the current foreground window passed
    /// non-private verification (non-browser app or verified normal browser window),
    /// allowing private-window input.activity suppression to clear even when no
    /// text/surface channel was emitted. Never forwarded on the external wire.
    public var nonPrivateWindowVerified: Bool? = nil
    /// Non-PII cross-process anchor emitted when `ReadTicket.skipSurface == true`
    /// so the parent daemon can dispatch surface traversal to `SurfaceReadWorker`.
    public var surfaceAnchor: SurfaceReadAnchor? = nil
    /// One eligibility predicate is shared by no-focus admission and actual
    /// surface emission, so an identity-only reply cannot masquerade as a surface.
    public func validSurface(policy: CapturePolicy) -> Bool {
        guard let sessionIdentity, let surface, policy.captureScope == surface.scope,
              surface.source == "ax.tree",
              surface.surfaceId == sessionIdentity.surfaceId,
              surface.nodes.count <= (policy.maxTreeNodes ?? 64), surface.nodes.count <= 96,
              surface.nodes.allSatisfy({ $0.observedAtMs >= captureStartMs && $0.observedAtMs <= captureEndMs }) else { return false }
        var remaining = min(8192, max(0, policy.maxTextCodeUnits))
        for node in surface.nodes {
            let units = node.text?.utf16.count ?? 0
            guard units <= remaining else { return false }; remaining -= units
        }
        return true
    }
    public func validWindowOnlyChannels(policy: CapturePolicy, delegatedSurface: Bool = false) -> Bool {
        guard focusAbsent == true else { return true }
        guard policy.captureScope == "window", reason == nil, surfaceFailure == nil,
              diagnostic?.code == .focusedFieldUnavailable,
              text == nil, selection == nil, (inputRecords ?? []).isEmpty else { return false }
        if delegatedSurface {
            guard surface == nil,
                  let anchor = surfaceAnchor,
                  anchor.focusAbsent == true,
                  let app = application, anchor.application == app,
                  let identity = sessionIdentity, anchor.sessionIdentity == identity else { return false }
            return true
        }
        guard validSurface(policy: policy), let surface, surface.scope == "window",
              !surface.nodes.isEmpty, surface.nodes.allSatisfy({ $0.focused != true }) else { return false }
        return true
    }
    public var captureStartMs: Int64
    public var captureEndMs: Int64
    public init(token: String, application: ApplicationIdentity? = nil, text: TextRead? = nil, reason: String? = nil, diagnostic: ReadDiagnostic? = nil, captureStartMs: Int64, captureEndMs: Int64) {
        self.token = token; self.application = application; self.text = text; self.reason = reason; self.diagnostic = diagnostic
        self.captureStartMs = captureStartMs; self.captureEndMs = captureEndMs
    }
}

public protocol CollectorClock {
    var monotonicMs: Int64 { get }
    var unixMs: Int64 { get }
}
/// Zero-allocation value clock replacing per-tick heap allocations.
public struct SystemCollectorClock: CollectorClock, Sendable {
    public init() {}
    public var monotonicMs: Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    public var unixMs: Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }
}

/// Ownership result from the private transport, not debug output or a child reply.
public enum ReadTimeoutCleanup: Equatable { case awaitingExit, reaped, unconfirmed, ineligible }

public protocol CollectorEnvironment: AnyObject {
    var desktopReason: String { get }
    /// Result of the same fresh native validation; never a cached content permit.
    var secureInputBlocked: Bool { get }
    /// Called only after an enabled configure ACK followed by start/resume.
    func beginMonitoring() -> (desktop: DesktopStatus, accessibility: Bool)
    /// Fresh check at result acceptance, not the prior poll or worker snapshot.
    func validateBeforeAccept() -> (desktop: DesktopStatus, accessibility: Bool)
    func endMonitoring()
    var inputActivityReason: String { get }
    /// Non-prompting permission check, including before a temporary block clears.
    func inputMonitoringGranted() -> Bool
    /// An owned start/resume, or its deferred first setup after Secure Input,
    /// may create a listener. Never recreate a failed tap or prompt/post events.
    func beginInputActivity(policy: CapturePolicy) -> Bool
    func endInputActivity()
    func clearInputActivity()
    /// Fresh post-gate for the exact app identity frozen in a completed bucket.
    func validateInputActivity(application: ApplicationIdentity) -> Bool
    func configurePolicy(_ policy: CapturePolicy)
    func launch(_ ticket: ReadTicket)
    /// Must kill and reap any outstanding worker before returning.
    func cancelRead()
    /// App boundary only: input-bearing sessions require a healthy retirement ACK.
    func retireRead()
    /// Active or synchronously completing expired ticket only. Drains queued
    /// boundary frames first, terminates live workers before closing pipes, and
    /// never replays content output.
    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup
    func timedOutReadCleanup() -> ReadTimeoutCleanup
    /// Read-only check of the existing coarse listener; never creates a new tap.
    var inputActivityHealthy: Bool { get }
    /// Returns a monotonic wake deadline when an active coarse listener is
    /// waiting inside its bounded disabled-tap grace window for the owning
    /// run loop to deliver `.tapDisabledByTimeout` vs `.tapDisabledByUserInput`.
    func inputActivityDisabledGraceDeadlineMs() -> Int64?
    func readyForRead() -> Bool
    /// True when the environment hosts a dedicated `SurfaceReadWorker` process
    /// (native non-fixture runtime and dual-worker unit tests).
    var supportsDualSurfaceWorker: Bool { get }
    /// Independent readiness of `SurfaceReadWorker` so asynchronous surface child
    /// reaping never blocks `resume` or fast input reads.
    func readyForSurfaceRead() -> Bool
    @discardableResult
    func launchSurface(_ ticket: SurfaceReadTicket) -> SurfaceLaunchOutcome
    /// Asynchronously kills and reaps any in-flight or boundary-invalidated
    /// `SurfaceReadWorker` without blocking the control loop or touching input capture.
    func cancelSurfaceRead()
    /// Resets an idle `SurfaceReadWorker` in-place on intra-app focus switches
    /// (avoiding `posix_spawn` churn), falling back to async cancel if busy.
    func resetSurfaceWorker(for application: ApplicationIdentity, policy: CapturePolicy, policyRevision: Int64, captureEpoch: Int64)
    /// Synchronously drains higher-priority Pipe A (`InputSessionWorker` + coarse
    /// `InputActivityMonitor`) immediately before admitting any Pipe B surface reply.
    func drainInputWorkerBeforeSurfaceAccept()
}

public extension CollectorEnvironment {
    var desktopReason: String { "desktop-unavailable" }
    var secureInputBlocked: Bool { false }
    func configurePolicy(_ policy: CapturePolicy) {}
    func retireRead() { cancelRead() }
    func abortTimedOutRead(_ ticket: ReadTicket) -> ReadTimeoutCleanup { .ineligible }
    func timedOutReadCleanup() -> ReadTimeoutCleanup { .ineligible }
    var inputActivityHealthy: Bool { false }
    func inputActivityDisabledGraceDeadlineMs() -> Int64? { nil }
    func readyForRead() -> Bool { true }
    var supportsDualSurfaceWorker: Bool { false }
    func readyForSurfaceRead() -> Bool { true }
    @discardableResult
    func launchSurface(_ ticket: SurfaceReadTicket) -> SurfaceLaunchOutcome { .failed }
    func cancelSurfaceRead() {}
    func resetSurfaceWorker(for application: ApplicationIdentity, policy: CapturePolicy, policyRevision: Int64, captureEpoch: Int64) {
        cancelSurfaceRead()
    }
    func drainInputWorkerBeforeSurfaceAccept() {}
    var inputActivityReason: String { "input-monitoring-unavailable" }
    func inputMonitoringGranted() -> Bool { false }
    func beginInputActivity(policy: CapturePolicy) -> Bool { false }
    func endInputActivity() {}
    func clearInputActivity() {}
    func validateInputActivity(application: ApplicationIdentity) -> Bool { false }
}

func j(_ value: Int64) -> JSONValue { .number(Double(value)) }
func j(_ value: Int) -> JSONValue { .number(Double(value)) }
func textRange(start: Int = 0, length: Int) -> JSONValue {
    .object(["unit": .string("utf16"), "start": j(start), "length": j(length)])
}
