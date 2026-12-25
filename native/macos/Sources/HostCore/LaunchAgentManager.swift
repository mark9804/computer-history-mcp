import Darwin
import Foundation

public enum LaunchAgentError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsafePath(String)
    case serializationFailed
    case ioFailure(String, Int32)

    public var description: String {
        switch self {
        case .unsafePath(let path):
            return "unsafe-path: \(path)"
        case .serializationFailed:
            return "serialization-failed"
        case .ioFailure(let operation, let code):
            return "io-failure(\(operation)): errno \(code)"
        }
    }
}

public struct InstalledLaunchAgentOptions: Sendable, Equatable {
    public let port: UInt16?
    public let dataDir: String?
    public let debugTrace: Bool

    public init(port: UInt16?, dataDir: String?, debugTrace: Bool) {
        self.port = port
        self.dataDir = dataDir
        self.debugTrace = debugTrace
    }
}

/// Manages the per-user Aqua `LaunchAgent` plist (`~/Library/LaunchAgents/com.computer-history.mcp.host.plist`)
/// for the Menu Bar `"Launch at Login"` toggle without disrupting an already-running host instance.
public final class LaunchAgentManager: Sendable {
    public static let agentLabel = "com.computer-history.mcp.host"
    public static let plistFilename = "com.computer-history.mcp.host.plist"
    public static let throttleIntervalSeconds = 10

    public let homeDirectory: String
    public let uid: uid_t
    private let launchctlRunner: @Sendable ([String]) -> Int32

    public var libraryDirPath: String {
        (homeDirectory as NSString).appendingPathComponent("Library")
    }

    public var launchAgentsDirPath: String {
        (libraryDirPath as NSString).appendingPathComponent("LaunchAgents")
    }

    public var plistPath: String {
        (launchAgentsDirPath as NSString).appendingPathComponent(Self.plistFilename)
    }

    public init(
        homeDirectory: String = NSHomeDirectory(),
        uid: uid_t = geteuid(),
        launchctlRunner: (@Sendable ([String]) -> Int32)? = nil
    ) {
        self.homeDirectory = URL(fileURLWithPath: homeDirectory).standardizedFileURL.path
        self.uid = uid
        self.launchctlRunner = launchctlRunner ?? Self.runLaunchctlDirect
    }

    public static func renderPlist(
        hostExecutablePath: String,
        port: UInt16,
        dataDir: String,
        debugTrace: Bool
    ) -> String {
        var programArgs = [
            hostExecutablePath,
            "--launched-by-agent",
            "--port",
            String(port),
            "--data-dir",
            dataDir,
        ]
        if debugTrace {
            programArgs.append("--debug-trace")
        }

        let argLines = programArgs.map { "    <string>\(xmlEscape($0))</string>" }.joined(separator: "\n")
        return [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
            "<plist version=\"1.0\">",
            "<dict>",
            "  <key>Label</key>",
            "  <string>\(Self.agentLabel)</string>",
            "  <key>AssociatedBundleIdentifiers</key>",
            "  <array>",
            "    <string>\(Self.agentLabel)</string>",
            "  </array>",
            "  <key>ProgramArguments</key>",
            "  <array>",
            argLines,
            "  </array>",
            "  <key>RunAtLoad</key>",
            "  <true/>",
            "  <key>KeepAlive</key>",
            "  <dict>",
            "    <key>SuccessfulExit</key>",
            "    <false/>",
            "  </dict>",
            "  <key>LimitLoadToSessionType</key>",
            "  <string>Aqua</string>",
            "  <key>ProcessType</key>",
            "  <string>Interactive</string>",
            "  <key>ThrottleInterval</key>",
            "  <integer>\(Self.throttleIntervalSeconds)</integer>",
            "</dict>",
            "</plist>",
            "",
        ].joined(separator: "\n")
    }

    private func readValidatedProgramArguments(expectedHostExecutablePath: String?) -> [String]? {
        guard isSafeExistingDirectory(homeDirectory),
              isSafeExistingDirectory(libraryDirPath),
              isSafeExistingDirectory(launchAgentsDirPath) else {
            return nil
        }

        let fd = open(plistPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == uid,
              (st.st_mode & 0o022) == 0,
              st.st_size > 0,
              st.st_size <= 65_536 else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: Int(st.st_size))
        let total = buffer.count
        var offset = 0
        while offset < total {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base.advanced(by: offset), raw.count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            offset += n
        }
        guard offset > 0 else { return nil }

        let data = Data(buffer.prefix(offset))
        guard let rawObj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = rawObj as? [String: Any],
              (dict["Label"] as? String) == Self.agentLabel,
              (dict["RunAtLoad"] as? Bool) == true,
              let programArgs = dict["ProgramArguments"] as? [String],
              let firstArg = programArgs.first,
              !firstArg.isEmpty else {
            return nil
        }

        if let expected = expectedHostExecutablePath, firstArg != expected {
            return nil
        }
        return programArgs
    }

    public func isEnabled(expectedHostExecutablePath: String? = nil) -> Bool {
        readValidatedProgramArguments(expectedHostExecutablePath: expectedHostExecutablePath) != nil
    }

    /// Reads custom port/dataDir/debugTrace arguments from an installed LaunchAgent plist matching
    /// `expectedHostExecutablePath` so LaunchServices / Sparkle relaunches preserve agent settings.
    public func readInstalledOptions(expectedHostExecutablePath: String) -> InstalledLaunchAgentOptions? {
        guard let programArgs = readValidatedProgramArguments(expectedHostExecutablePath: expectedHostExecutablePath) else {
            return nil
        }

        var port: UInt16? = nil
        var dataDir: String? = nil
        var debugTrace = false
        var index = 1
        while index < programArgs.count {
            let token = programArgs[index]
            if token == "--port", index + 1 < programArgs.count {
                if let parsed = Int(programArgs[index + 1]), parsed >= 1, parsed <= 65535 {
                    port = UInt16(parsed)
                }
                index += 2
            } else if token == "--data-dir", index + 1 < programArgs.count {
                let candidate = programArgs[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix("/") {
                    dataDir = URL(fileURLWithPath: candidate).standardizedFileURL.path
                }
                index += 2
            } else if token == "--debug-trace" {
                debugTrace = true
                index += 1
            } else {
                index += 1
            }
        }
        return InstalledLaunchAgentOptions(port: port, dataDir: dataDir, debugTrace: debugTrace)
    }

    public func setEnabled(
        _ enabled: Bool,
        hostExecutablePath: String,
        options: HostLaunchOptions
    ) throws {
        guard homeDirectory.hasPrefix("/") else {
            throw LaunchAgentError.unsafePath(homeDirectory)
        }
        guard hostExecutablePath.hasPrefix("/") else {
            throw LaunchAgentError.unsafePath(hostExecutablePath)
        }

        if !enabled {
            try verifySafeExistingDirectory(homeDirectory)
            var libStat = stat()
            if lstat(libraryDirPath, &libStat) != 0 {
                if errno == ENOENT { return }
                throw LaunchAgentError.ioFailure("lstat-library", errno)
            }
            try verifySafeExistingDirectory(libraryDirPath)

            var agentsStat = stat()
            if lstat(launchAgentsDirPath, &agentsStat) != 0 {
                if errno == ENOENT { return }
                throw LaunchAgentError.ioFailure("lstat-launch-agents", errno)
            }
            try verifySafeExistingDirectory(launchAgentsDirPath)

            var plistStat = stat()
            if lstat(plistPath, &plistStat) != 0 {
                if errno == ENOENT { return }
                throw LaunchAgentError.ioFailure("lstat-plist", errno)
            }
            guard (plistStat.st_mode & S_IFMT) == S_IFREG, plistStat.st_uid == uid else {
                throw LaunchAgentError.unsafePath(plistPath)
            }
            // Only remove the LaunchAgent plist so the currently running Menu Bar instance
            // stays alive for the rest of this session and does not auto-launch on next login.
            if unlink(plistPath) != 0 && errno != ENOENT {
                throw LaunchAgentError.ioFailure("unlink-plist", errno)
            }
            return
        }

        try verifySafeExistingDirectory(homeDirectory)
        try ensureSafeDirectory(libraryDirPath, createMode: 0o700)
        try ensureSafeDirectory(launchAgentsDirPath, createMode: 0o755)

        var existingPlist = stat()
        if lstat(plistPath, &existingPlist) == 0 {
            guard (existingPlist.st_mode & S_IFMT) == S_IFREG, existingPlist.st_uid == uid else {
                throw LaunchAgentError.unsafePath(plistPath)
            }
        } else if errno != ENOENT {
            throw LaunchAgentError.ioFailure("lstat-plist", errno)
        }

        let xml = Self.renderPlist(
            hostExecutablePath: hostExecutablePath,
            port: options.port,
            dataDir: options.dataDir,
            debugTrace: options.debugTrace
        )
        let bytes = Array(xml.utf8)
        guard (try? PropertyListSerialization.propertyList(from: Data(bytes), options: [], format: nil)) as? [String: Any] != nil else {
            throw LaunchAgentError.serializationFailed
        }

        let tmpPath = (launchAgentsDirPath as NSString)
            .appendingPathComponent(".\(Self.plistFilename).tmp.\(getpid()).\(UUID().uuidString)")
        let fd = open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else {
            throw LaunchAgentError.ioFailure("open-tmp", errno)
        }

        var wroteAll = true
        var writeErr: Int32 = 0
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                wroteAll = false
                writeErr = EINVAL
                return
            }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    wroteAll = false
                    writeErr = errno
                    return
                }
                offset += n
            }
        }
        if wroteAll {
            _ = fchmod(fd, mode_t(0o644))
            _ = fsync(fd)
        }
        _ = close(fd)

        guard wroteAll else {
            _ = unlink(tmpPath)
            throw LaunchAgentError.ioFailure("write-tmp", writeErr)
        }

        if rename(tmpPath, plistPath) != 0 {
            let code = errno
            _ = unlink(tmpPath)
            throw LaunchAgentError.ioFailure("rename-plist", code)
        }
        _ = chmod(plistPath, mode_t(0o644))

        // Best-effort clear of any prior `launchctl disable` override for next login.
        _ = launchctlRunner(["enable", "gui/\(uid)/\(Self.agentLabel)"])
    }

    private func isSafeExistingDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == uid && (st.st_mode & 0o022) == 0
    }

    private func verifySafeExistingDirectory(_ path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw LaunchAgentError.ioFailure("lstat-dir", errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid, (st.st_mode & 0o022) == 0 else {
            throw LaunchAgentError.unsafePath(path)
        }
    }

    private func ensureSafeDirectory(_ path: String, createMode: mode_t) throws {
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno != ENOENT {
                throw LaunchAgentError.ioFailure("lstat-dir", errno)
            }
            if mkdir(path, createMode) != 0 && errno != EEXIST {
                throw LaunchAgentError.ioFailure("mkdir", errno)
            }
            guard lstat(path, &st) == 0 else {
                throw LaunchAgentError.ioFailure("lstat-dir-post", errno)
            }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid, (st.st_mode & 0o022) == 0 else {
            throw LaunchAgentError.unsafePath(path)
        }
    }

    private static func xmlEscape(_ value: String) -> String {
        var out = String()
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func runLaunchctlDirect(_ args: [String]) -> Int32 {
        let executable = "/bin/launchctl"
        let argvStrings = [executable] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs {
                if let ptr { free(ptr) }
            }
        }

        let envStrings = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer {
            for ptr in cEnv {
                if let ptr { free(ptr) }
            }
        }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return -1 }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }
        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var pid: pid_t = 0
        let spawnErr = posix_spawn(&pid, executable, &fileActions, nil, &cArgs, &cEnv)
        guard spawnErr == 0 else { return spawnErr }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno == EINTR { continue }
            return -1
        }
        // WIFEXITED / WEXITSTATUS equivalent in Darwin.
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + (status & 0x7f)
    }
}
