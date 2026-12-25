import Foundation
import Security

public enum HostUpdaterDisableReason: String, Sendable, Equatable {
    case disabledByEnvironment = "disabled-by-environment"
    case missingFeedURL = "missing-or-insecure-feed-url"
    case missingPublicEDKey = "missing-or-invalid-public-ed-key"
    case unsignedOrAdHocBuild = "unsigned-or-adhoc-build"

    public var menuTooltip: String {
        switch self {
        case .disabledByEnvironment:
            return "Updates are disabled by COMPUTER_HISTORY_DISABLE_UPDATER=1."
        case .missingFeedURL:
            return "Updates require an HTTPS SUFeedURL in Info.plist."
        case .missingPublicEDKey:
            return "Updates are not configured in this development build (missing SUPublicEDKey)."
        case .unsignedOrAdHocBuild:
            return "Automatic updates require a Developer ID signed release build."
        }
    }
}

public enum HostUpdaterAvailability: Sendable, Equatable {
    case enabled(feedURL: URL)
    case disabled(reason: HostUpdaterDisableReason)
}

public enum HostUpdatePolicy {
    public static let weeklyCheckIntervalSeconds: TimeInterval = 604_800
    public static let disableEnvironmentKey = "COMPUTER_HISTORY_DISABLE_UPDATER"

    public static func isValidEd25519PublicKey(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == 32 else {
            return false
        }
        return true
    }

    public static func detectTeamIdentifier(executablePath: String) -> String? {
        guard executablePath.hasPrefix("/") else {
            return nil
        }
        let url = URL(fileURLWithPath: executablePath)
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }

        var rawInfo: CFDictionary?
        let status = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &rawInfo
        )
        guard status == errSecSuccess,
              let info = rawInfo as? [String: Any],
              let teamId = info[kSecCodeInfoTeamIdentifier as String] as? String else {
            return nil
        }
        let trimmed = teamId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func evaluate(
        infoDictionary: [String: Any],
        teamIdentifier: String?,
        environment: [String: String]
    ) -> HostUpdaterAvailability {
        let disableFlag = environment[disableEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if disableFlag == "1" {
            return .disabled(reason: .disabledByEnvironment)
        }

        guard let rawFeed = (infoDictionary["SUFeedURL"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFeed.isEmpty,
              let components = URLComponents(string: rawFeed),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty,
              let feedURL = components.url else {
            return .disabled(reason: .missingFeedURL)
        }

        guard let rawKey = infoDictionary["SUPublicEDKey"] as? String,
              isValidEd25519PublicKey(rawKey) else {
            return .disabled(reason: .missingPublicEDKey)
        }

        guard let team = teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !team.isEmpty else {
            return .disabled(reason: .unsignedOrAdHocBuild)
        }

        return .enabled(feedURL: feedURL)
    }
}

public struct GentleUpdateReminderState: Sendable, Equatable {
    public private(set) var pendingVersion: String?

    public init(pendingVersion: String? = nil) {
        self.pendingVersion = pendingVersion
    }

    public mutating func recordScheduledUpdateFound(version: String, userInitiated: Bool) {
        guard !userInitiated else { return }
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingVersion = trimmed
    }

    public mutating func clearPendingReminder() {
        pendingVersion = nil
    }
}
