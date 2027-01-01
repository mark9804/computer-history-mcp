import Foundation

public enum WorkerRuntimeState: Sendable, Equatable {
    case starting
    case running
    case faulted
}

public enum HostBadgeState: String, Sendable, Equatable {
    case running
    case paused
    case attention
    case idle
}

public enum PrimaryCaptureAction: Sendable, Equatable {
    case start
    case pause
    case resume

    public var menuTitle: String {
        switch self {
        case .start:
            return "Start Capture"
        case .pause:
            return "Pause Capture"
        case .resume:
            return "Resume Capture"
        }
    }
}

public struct ObservedStorageInitProgress: Sendable, Equatable {
    public let phase: String
    public let segmentsLoaded: Int
    public let segmentsTotal: Int
    public let bytesLoaded: Int64
    public let bytesTotal: Int64

    public init(
        phase: String,
        segmentsLoaded: Int,
        segmentsTotal: Int,
        bytesLoaded: Int64,
        bytesTotal: Int64
    ) {
        self.phase = phase
        self.segmentsLoaded = segmentsLoaded
        self.segmentsTotal = segmentsTotal
        self.bytesLoaded = bytesLoaded
        self.bytesTotal = bytesTotal
    }
}

public struct ObservedPermissions: Sendable, Equatable {
    public let accessibility: String
    public let inputMonitoring: String
    public let screenRecording: String

    public init(accessibility: String, inputMonitoring: String, screenRecording: String) {
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
        self.screenRecording = screenRecording
    }
}

public struct ObservedStatus: Sendable, Equatable {
    public let state: String
    public let reason: String
    public let storageInitProgress: ObservedStorageInitProgress?
    public let permissions: ObservedPermissions?
    public let pauseAutoResumable: Bool?

    public init(
        state: String,
        reason: String,
        storageInitProgress: ObservedStorageInitProgress? = nil,
        permissions: ObservedPermissions? = nil,
        pauseAutoResumable: Bool? = nil
    ) {
        self.state = state
        self.reason = reason
        self.storageInitProgress = storageInitProgress
        self.permissions = permissions
        self.pauseAutoResumable = pauseAutoResumable
    }

    public func mergingPermissions(fallback: ObservedPermissions?) -> ObservedStatus {
        ObservedStatus(
            state: state,
            reason: reason,
            storageInitProgress: storageInitProgress,
            permissions: permissions ?? fallback,
            pauseAutoResumable: pauseAutoResumable
        )
    }
}

public struct ParsedStatusResponse: Sendable, Equatable {
    public let status: ObservedStatus
    public let activeScopeJSON: Data?

    public init(status: ObservedStatus, activeScopeJSON: Data?) {
        self.status = status
        self.activeScopeJSON = activeScopeJSON
    }
}

public enum StatusParseError: Error, Sendable, Equatable {
    case invalidPayload
}

public enum StatusResponseParser {
    /// Parses both `/api/status` envelopes (`{ status, permissions }`) and direct `ServiceStatus` objects.
    public static func parse(_ data: Data) throws -> ParsedStatusResponse {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StatusParseError.invalidPayload
        }

        let statusObject: [String: Any]
        let permissionsObject: [String: Any]?
        if let nested = root["status"] as? [String: Any] {
            statusObject = nested
            permissionsObject = root["permissions"] as? [String: Any]
        } else {
            statusObject = root
            permissionsObject = nil
        }

        guard let state = statusObject["state"] as? String else {
            throw StatusParseError.invalidPayload
        }
        let reason = (statusObject["reason"] as? String) ?? ""

        var initProgress: ObservedStorageInitProgress? = nil
        if let progressObj = statusObject["storageInitProgress"] as? [String: Any],
           let phase = progressObj["phase"] as? String {
            initProgress = ObservedStorageInitProgress(
                phase: phase,
                segmentsLoaded: (progressObj["segmentsLoaded"] as? NSNumber)?.intValue ?? 0,
                segmentsTotal: (progressObj["segmentsTotal"] as? NSNumber)?.intValue ?? 0,
                bytesLoaded: (progressObj["bytesLoaded"] as? NSNumber)?.int64Value ?? 0,
                bytesTotal: (progressObj["bytesTotal"] as? NSNumber)?.int64Value ?? 0
            )
        }

        var permissions: ObservedPermissions? = nil
        if let permObj = permissionsObject {
            permissions = ObservedPermissions(
                accessibility: (permObj["accessibility"] as? String) ?? "unknown",
                inputMonitoring: (permObj["inputMonitoring"] as? String) ?? "unknown",
                screenRecording: (permObj["screenRecording"] as? String) ?? "unknown"
            )
        }

        var pauseAutoResumable: Bool? = nil
        if let collectorObj = statusObject["collector"] as? [String: Any],
           let autoResumable = collectorObj["pauseAutoResumable"] as? Bool {
            pauseAutoResumable = autoResumable
        }

        var activeScopeJSON: Data? = nil
        if let rawScope = statusObject["activeScope"], !(rawScope is NSNull) {
            if JSONSerialization.isValidJSONObject(rawScope) {
                activeScopeJSON = try? JSONSerialization.data(withJSONObject: rawScope, options: [])
            }
        }

        return ParsedStatusResponse(
            status: ObservedStatus(
                state: state,
                reason: reason,
                storageInitProgress: initProgress,
                permissions: permissions,
                pauseAutoResumable: pauseAutoResumable
            ),
            activeScopeJSON: activeScopeJSON
        )
    }
}

public struct HostUpdateMenuState: Sendable, Equatable {
    public static let unavailable = HostUpdateMenuState(
        canCheckForUpdates: false,
        pendingVersion: nil,
        disabledReason: HostUpdaterDisableReason.unsignedOrAdHocBuild.menuTooltip,
        updateChannel: .stable
    )

    public let canCheckForUpdates: Bool
    public let pendingVersion: String?
    public let disabledReason: String?
    public let updateChannel: HostUpdateChannel

    public init(
        canCheckForUpdates: Bool,
        pendingVersion: String? = nil,
        disabledReason: String? = nil,
        updateChannel: HostUpdateChannel = .stable
    ) {
        self.canCheckForUpdates = canCheckForUpdates
        self.pendingVersion = pendingVersion
        self.disabledReason = disabledReason
        self.updateChannel = updateChannel
    }
}

public struct MenuProjection: Sendable, Equatable {
    public let badgeState: HostBadgeState
    public let headlineText: String
    public let showAuthorizeKeychain: Bool
    public let showInitializeStorage: Bool
    public let primaryCaptureAction: PrimaryCaptureAction?
    public let canStopCapture: Bool
    public let canReloadCollector: Bool
    public let showRestartServer: Bool
    public let mcpEndpointURL: String
    public let canCheckForUpdates: Bool
    public let hasPendingUpdate: Bool
    public let updateMenuTitle: String
    public let updateDisabledReason: String?
    public let updateChannel: HostUpdateChannel
    public let versionMenuTitle: String
    public let repositoryURL: URL

    private static let benignPausedReasons: Set<String> = [
        "",
        "paused",
        "user-paused",
        "stopped",
        "ready",
    ]

    private static let transientGatePausedReasons: Set<String> = [
        "desktop-unavailable",
        "session-unavailable",
        "console-unavailable",
        "login-incomplete",
        "lock-state-unavailable",
        "screen-locked",
        "desktop-signal-invalid",
        "desktop-session-changed",
        "desktop-session-mismatch",
        "desktop-lock-transition",
        "secure-input-suppressed",
        "read-timeout-recovering",
    ]

    private static func formatUpdateTitle(pendingVersion: String?) -> String {
        guard let raw = pendingVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return "Check for Updates..."
        }
        let formattedVersion = (raw.hasPrefix("v") || raw.hasPrefix("V")) ? raw : "v\(raw)"
        return "Update Available (\(formattedVersion))..."
    }

    public static func project(
        workerState: WorkerRuntimeState,
        status: ObservedStatus?,
        port: UInt16,
        updateState: HostUpdateMenuState = .unavailable,
        versionMenuTitle: String = HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: [:]),
        repositoryURL: URL = HostUpdatePolicy.defaultRepositoryURL
    ) -> MenuProjection {
        let mcpURL = "http://127.0.0.1:\(port)/mcp"
        let trimmedPending = updateState.pendingVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPending = (trimmedPending?.isEmpty == false) ? trimmedPending : nil
        let hasPendingUpdate = updateState.canCheckForUpdates && normalizedPending != nil
        let updateMenuTitle = formatUpdateTitle(pendingVersion: hasPendingUpdate ? normalizedPending : nil)
        let updateDisabledReason = updateState.canCheckForUpdates ? nil : updateState.disabledReason

        if workerState == .faulted {
            return MenuProjection(
                badgeState: .attention,
                headlineText: "Background Server Stopped (Crash Loop)",
                showAuthorizeKeychain: false,
                showInitializeStorage: false,
                primaryCaptureAction: nil,
                canStopCapture: false,
                canReloadCollector: false,
                showRestartServer: true,
                mcpEndpointURL: mcpURL,
                canCheckForUpdates: updateState.canCheckForUpdates,
                hasPendingUpdate: hasPendingUpdate,
                updateMenuTitle: updateMenuTitle,
                updateDisabledReason: updateDisabledReason,
                updateChannel: updateState.updateChannel,
                versionMenuTitle: versionMenuTitle,
                repositoryURL: repositoryURL
            )
        }

        guard let status else {
            return MenuProjection(
                badgeState: .idle,
                headlineText: "Server Starting...",
                showAuthorizeKeychain: false,
                showInitializeStorage: false,
                primaryCaptureAction: nil,
                canStopCapture: false,
                canReloadCollector: false,
                showRestartServer: false,
                mcpEndpointURL: mcpURL,
                canCheckForUpdates: updateState.canCheckForUpdates,
                hasPendingUpdate: hasPendingUpdate,
                updateMenuTitle: updateMenuTitle,
                updateDisabledReason: updateDisabledReason,
                updateChannel: updateState.updateChannel,
                versionMenuTitle: versionMenuTitle,
                repositoryURL: repositoryURL
            )
        }

        let needsKeychainAuth = status.reason == "keychain-ui-required" || status.reason == "key-denied"
        let accessibilityNotGranted = status.permissions?.accessibility == "not-granted"
        let isTransientGatePause =
            status.state == "paused" &&
            status.pauseAutoResumable != false &&
            transientGatePausedReasons.contains(status.reason)
        let pausedFault = status.state == "paused" && !benignPausedReasons.contains(status.reason) && !isTransientGatePause

        let badgeState: HostBadgeState
        if needsKeychainAuth || status.state == "failed" || accessibilityNotGranted || pausedFault {
            badgeState = .attention
        } else if status.state == "running" {
            badgeState = .running
        } else if status.state == "paused" {
            badgeState = .paused
        } else {
            badgeState = .idle
        }

        let headlineText: String
        if let progress = status.storageInitProgress {
            if progress.segmentsTotal > 0 {
                let pct = min(100, max(0, Int((Double(progress.segmentsLoaded) * 100.0 / Double(progress.segmentsTotal)).rounded())))
                headlineText = "Opening Store (\(pct)% - \(progress.segmentsLoaded)/\(progress.segmentsTotal) segments)..."
            } else {
                headlineText = "Opening Store..."
            }
        } else if needsKeychainAuth {
            headlineText = "Keychain Access Required"
        } else if accessibilityNotGranted {
            headlineText = "Accessibility Permission Required"
        } else {
            switch status.state {
            case "running":
                headlineText = "Capturing Desktop History"
            case "paused":
                if pausedFault || isTransientGatePause {
                    headlineText = "Capture Paused (\(status.reason))"
                } else {
                    headlineText = "Capture Paused"
                }
            case "stopped":
                headlineText = "Ready (Capture Stopped)"
            case "not-initialized":
                headlineText = "Storage Not Initialized"
            case "failed":
                headlineText = status.reason.isEmpty ? "Capture Failed" : "Capture Failed (\(status.reason))"
            default:
                headlineText = "Status: \(status.state)"
            }
        }

        let primaryAction: PrimaryCaptureAction?
        switch status.state {
        case "running":
            primaryAction = .pause
        case "paused":
            primaryAction = .resume
        case "stopped":
            primaryAction = .start
        default:
            primaryAction = nil
        }

        let showInitializeStorage =
            status.state == "not-initialized" &&
            !needsKeychainAuth &&
            status.storageInitProgress == nil

        return MenuProjection(
            badgeState: badgeState,
            headlineText: headlineText,
            showAuthorizeKeychain: needsKeychainAuth,
            showInitializeStorage: showInitializeStorage,
            primaryCaptureAction: primaryAction,
            canStopCapture: status.state == "running" || status.state == "paused",
            canReloadCollector: workerState == .running,
            showRestartServer: false,
            mcpEndpointURL: mcpURL,
            canCheckForUpdates: updateState.canCheckForUpdates,
            hasPendingUpdate: hasPendingUpdate,
            updateMenuTitle: updateMenuTitle,
            updateDisabledReason: updateDisabledReason,
            updateChannel: updateState.updateChannel,
            versionMenuTitle: versionMenuTitle,
            repositoryURL: repositoryURL
        )
    }
}
