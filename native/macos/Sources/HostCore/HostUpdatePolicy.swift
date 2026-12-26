import Darwin
import Foundation
import Security

public enum HostUpdateChannel: String, Sendable, Equatable, CaseIterable {
    case stable = "stable"
    case canary = "canary"

    public var menuTitle: String {
        switch self {
        case .stable:
            return "Stable"
        case .canary:
            return "Canary"
        }
    }
}

public enum UpdateChannelStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsafeFile(String)
    case ioFailure(String, Int32)

    public var description: String {
        switch self {
        case .unsafeFile(let path):
            return "unsafe-update-channel-file: \(path)"
        case .ioFailure(let operation, let code):
            return "io-failure(\(operation)): errno \(code)"
        }
    }
}

private struct PersistedUpdateChannelRecord: Codable {
    let version: Int
    let channel: String
    let updatedAtMs: Int64?
}

public enum UpdateChannelStore {
    public static let filename = "update-channel.json"
    public static let maxFileBytes = 4096
    public static let defaultChannelInfoKey = "CHDefaultUpdateChannel"
    public static let defaultChannelEnvKey = "COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL"

    public static func parseChannel(_ raw: String?) -> HostUpdateChannel? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return HostUpdateChannel(rawValue: trimmed)
    }

    public static func readSavedChannel(dataDir: String) -> HostUpdateChannel? {
        guard dataDir.hasPrefix("/") else {
            return nil
        }
        let filePath = (dataDir as NSString).appendingPathComponent(filename)

        var preStat = stat()
        guard lstat(filePath, &preStat) == 0 else {
            return nil
        }
        guard (preStat.st_mode & S_IFMT) == S_IFREG,
              preStat.st_size > 0,
              preStat.st_size <= off_t(maxFileBytes) else {
            return nil
        }

        let fd = open(filePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { _ = close(fd) }

        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG,
              fdStat.st_size > 0,
              fdStat.st_size <= off_t(maxFileBytes),
              fdStat.st_dev == preStat.st_dev,
              fdStat.st_ino == preStat.st_ino else {
            return nil
        }

        // Read up to maxFileBytes + 1 bytes so concurrent file growth is detected and rejected.
        var buffer = [UInt8](repeating: 0, count: maxFileBytes + 1)
        let bufferCapacity = buffer.count
        var totalRead = 0
        while totalRead < bufferCapacity {
            let chunkRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), raw.count - totalRead)
            }
            if chunkRead < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if chunkRead == 0 {
                break
            }
            totalRead += chunkRead
        }
        guard totalRead > 0, totalRead <= maxFileBytes else {
            return nil
        }

        let data = Data(buffer.prefix(totalRead))
        guard let decoded = try? JSONDecoder().decode(PersistedUpdateChannelRecord.self, from: data),
              decoded.version == 1,
              let channel = HostUpdateChannel(rawValue: decoded.channel) else {
            return nil
        }
        return channel
    }

    public static func resolveDefaultChannel(
        infoDictionary: [String: Any],
        environment: [String: String]
    ) -> HostUpdateChannel {
        if let fromInfo = parseChannel(infoDictionary[defaultChannelInfoKey] as? String) {
            return fromInfo
        }
        if let fromEnv = parseChannel(environment[defaultChannelEnvKey]) {
            return fromEnv
        }
        return .stable
    }

    public static func resolveChannel(
        dataDir: String,
        infoDictionary: [String: Any],
        environment: [String: String]
    ) -> HostUpdateChannel {
        if let saved = readSavedChannel(dataDir: dataDir) {
            return saved
        }
        return resolveDefaultChannel(infoDictionary: infoDictionary, environment: environment)
    }

    public static func saveChannel(
        _ channel: HostUpdateChannel,
        dataDir: String,
        nowMs: Int64? = nil
    ) throws {
        try SingleInstanceLock.ensureSafeDataDirectory(dataDir)
        let targetPath = (dataDir as NSString).appendingPathComponent(filename)

        try verifyNotSymlinkOrNonRegular(targetPath)

        let timestampMs = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        let payload = PersistedUpdateChannelRecord(
            version: 1,
            channel: channel.rawValue,
            updatedAtMs: timestampMs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(payload)
        bytes.append(0x0a)

        let tempName = ".update-channel.tmp.\(getpid()).\(UUID().uuidString)"
        let tempPath = (dataDir as NSString).appendingPathComponent(tempName)
        let fd = open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw UpdateChannelStoreError.ioFailure("open", errno)
        }

        var committed = false
        defer {
            if !committed {
                _ = unlink(tempPath)
            }
        }

        if fchmod(fd, mode_t(0o600)) != 0 {
            let code = errno
            _ = close(fd)
            throw UpdateChannelStoreError.ioFailure("fchmod", code)
        }

        let writeErr: Int32 = bytes.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return EINVAL }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
            }
            return 0
        }
        if writeErr != 0 {
            _ = close(fd)
            throw UpdateChannelStoreError.ioFailure("write", writeErr)
        }

        if fsync(fd) != 0 {
            let code = errno
            _ = close(fd)
            throw UpdateChannelStoreError.ioFailure("fsync", code)
        }

        if close(fd) != 0 {
            throw UpdateChannelStoreError.ioFailure("close", errno)
        }

        // Re-check target right before atomic rename so a concurrent symlink swap is rejected.
        try verifyNotSymlinkOrNonRegular(targetPath)

        if rename(tempPath, targetPath) != 0 {
            throw UpdateChannelStoreError.ioFailure("rename", errno)
        }
        committed = true
    }

    private static func verifyNotSymlinkOrNonRegular(_ path: String) throws {
        var existingStat = stat()
        if lstat(path, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                throw UpdateChannelStoreError.unsafeFile(path)
            }
        } else if errno != ENOENT {
            throw UpdateChannelStoreError.ioFailure("lstat", errno)
        }
    }
}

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
    case enabled(stableFeedURL: URL, canaryFeedURL: URL)
    case disabled(reason: HostUpdaterDisableReason)
}

public enum HostUpdatePolicy {
    public static let weeklyCheckIntervalSeconds: TimeInterval = 604_800
    public static let disableEnvironmentKey = "COMPUTER_HISTORY_DISABLE_UPDATER"
    public static let canaryFeedInfoKey = "CHCanaryFeedURL"
    public static let stableFeedSuffix = "/releases/latest/download/appcast.xml"
    public static let canaryFeedSuffix = "/releases/download/canary/appcast.xml"
    public static let defaultRepositoryURL = URL(string: "https://github.com/mark9804/computer-history-mcp")!

    private static func isValidGitHubSlug(_ segment: Substring) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != "..", !segment.contains("..") else {
            return false
        }
        return segment.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z") ||
            (scalar >= "a" && scalar <= "z") ||
            (scalar >= "0" && scalar <= "9") ||
            scalar == "_" || scalar == "." || scalar == "-"
        }
    }

    public static func resolveRepositoryURL(infoDictionary: [String: Any]) -> URL {
        guard let rawFeed = (infoDictionary["SUFeedURL"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFeed.isEmpty,
              let components = URLComponents(string: rawFeed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil else {
            return defaultRepositoryURL
        }
        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/") else {
            return defaultRepositoryURL
        }
        let segments = encodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        // Require a canonical /<owner>/<repo>/releases/... GitHub Releases feed with no empty,
        // percent-encoded, or dot-traversal segments anywhere in the path.
        guard segments.count >= 4,
              segments.allSatisfy({ seg in
                  !seg.isEmpty && !seg.contains("%") && seg != "." && seg != ".."
              }),
              isValidGitHubSlug(segments[0]),
              isValidGitHubSlug(segments[1]),
              segments[2] == "releases" else {
            return defaultRepositoryURL
        }
        var repoComponents = URLComponents()
        repoComponents.scheme = "https"
        repoComponents.host = "github.com"
        repoComponents.path = "/\(segments[0])/\(segments[1])"
        return repoComponents.url ?? defaultRepositoryURL
    }

    private static func normalizeVersionDisplayString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let stripped: String
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            stripped = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stripped = trimmed
        }
        return stripped.isEmpty ? nil : stripped
    }

    public static func formatVersionMenuTitle(
        infoDictionary: [String: Any],
        fallbackVersion: String? = nil
    ) -> String {
        if let bundleVersion = normalizeVersionDisplayString(infoDictionary["CFBundleShortVersionString"] as? String) {
            return "Computer History \(bundleVersion)"
        }
        if let fallback = normalizeVersionDisplayString(fallbackVersion) {
            return "Computer History \(fallback)"
        }
        return "Computer History"
    }

    public static func isValidEd25519PublicKey(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == 32 else {
            return false
        }
        return true
    }

    public static func parseHTTPSFeedURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    public static func resolveCanaryFeedURL(infoDictionary: [String: Any], stableFeedURL: URL) -> URL {
        if let explicitCanary = parseHTTPSFeedURL(infoDictionary[canaryFeedInfoKey] as? String) {
            return explicitCanary
        }
        if var components = URLComponents(url: stableFeedURL, resolvingAgainstBaseURL: false),
           components.path.hasSuffix(stableFeedSuffix) {
            let prefix = components.path.dropLast(stableFeedSuffix.count)
            components.path = String(prefix) + canaryFeedSuffix
            if let derived = components.url {
                return derived
            }
        }
        return stableFeedURL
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

        guard let stableFeedURL = parseHTTPSFeedURL(infoDictionary["SUFeedURL"] as? String) else {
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

        let canaryFeedURL = resolveCanaryFeedURL(infoDictionary: infoDictionary, stableFeedURL: stableFeedURL)
        return .enabled(stableFeedURL: stableFeedURL, canaryFeedURL: canaryFeedURL)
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
