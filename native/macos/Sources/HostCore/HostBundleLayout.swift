import Darwin
import Foundation

public enum HostLaunchMode: Sendable, Equatable {
    case runApp
    case printLayout
    case renderIconset(svgPath: String, outputDir: String)
}

public enum HostLaunchError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidArguments(String)
    case invalidPort(String)
    case unsafePath(String)
    case missingBundleComponent(String)

    public var description: String {
        switch self {
        case .invalidArguments(let detail):
            return "invalid-arguments: \(detail)"
        case .invalidPort(let raw):
            return "invalid-port: \(raw)"
        case .unsafePath(let path):
            return "unsafe-path: \(path)"
        case .missingBundleComponent(let path):
            return "missing-bundle-component: \(path)"
        }
    }
}

public struct HostLaunchOptions: Sendable, Equatable {
    public static let defaultPort: UInt16 = 43180

    public let port: UInt16
    public let dataDir: String
    public let debugTrace: Bool
    public let launchedByAgent: Bool
    public let hasExplicitPort: Bool
    public let hasExplicitDataDir: Bool
    public let mode: HostLaunchMode

    public init(
        port: UInt16,
        dataDir: String,
        debugTrace: Bool,
        launchedByAgent: Bool = false,
        hasExplicitPort: Bool = false,
        hasExplicitDataDir: Bool = false,
        mode: HostLaunchMode
    ) {
        self.port = port
        self.dataDir = dataDir
        self.debugTrace = debugTrace
        self.launchedByAgent = launchedByAgent
        self.hasExplicitPort = hasExplicitPort
        self.hasExplicitDataDir = hasExplicitDataDir
        self.mode = mode
    }

    public func hydratingInstalledAgentDefaults(_ installed: InstalledLaunchAgentOptions?) -> HostLaunchOptions {
        guard !launchedByAgent, let installed else {
            return self
        }
        // When the caller explicitly targets a different data directory (e.g. an isolated
        // test/debug instance), never inherit the production LaunchAgent port or trace flag.
        if hasExplicitDataDir,
           let installedDataDir = installed.dataDir,
           installedDataDir != dataDir {
            return self
        }
        return HostLaunchOptions(
            port: hasExplicitPort ? port : (installed.port ?? port),
            dataDir: hasExplicitDataDir ? dataDir : (installed.dataDir ?? dataDir),
            debugTrace: debugTrace || installed.debugTrace,
            launchedByAgent: launchedByAgent,
            hasExplicitPort: hasExplicitPort,
            hasExplicitDataDir: hasExplicitDataDir,
            mode: mode
        )
    }

    public static func defaultDataDir(environment: [String: String], homeDirectory: String) -> String {
        if let override = environment["COMPUTER_HISTORY_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override).standardizedFileURL.path
        }
        return URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent("Library")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("computer-history-mcp")
            .standardizedFileURL.path
    }

    public static func parse(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) throws -> HostLaunchOptions {
        var port = Self.defaultPort
        let envDataDirOverride = environment["COMPUTER_HISTORY_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasEnvDataDir = envDataDirOverride != nil && !(envDataDirOverride?.isEmpty ?? true)
        var dataDir = Self.defaultDataDir(environment: environment, homeDirectory: homeDirectory)
        var debugTrace = false
        var launchedByAgent = false
        var hasExplicitPort = false
        var hasExplicitDataDir = hasEnvDataDir
        var mode: HostLaunchMode = .runApp

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            // macOS LaunchServices may pass -psn_0_<id> when launched via Finder or `open`.
            if arg.hasPrefix("-psn_") {
                index += 1
                continue
            }

            switch arg {
            case "--port":
                guard index + 1 < arguments.count else {
                    throw HostLaunchError.invalidArguments("missing value for --port")
                }
                let rawPort = arguments[index + 1]
                guard let parsed = Int(rawPort), parsed >= 1, parsed <= 65535 else {
                    throw HostLaunchError.invalidPort(rawPort)
                }
                port = UInt16(parsed)
                hasExplicitPort = true
                index += 2

            case "--data-dir":
                guard index + 1 < arguments.count else {
                    throw HostLaunchError.invalidArguments("missing value for --data-dir")
                }
                let rawDir = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawDir.isEmpty else {
                    throw HostLaunchError.invalidArguments("empty value for --data-dir")
                }
                dataDir = URL(fileURLWithPath: rawDir).standardizedFileURL.path
                hasExplicitDataDir = true
                index += 2

            case "--debug-trace":
                debugTrace = true
                index += 1

            case "--launched-by-agent":
                launchedByAgent = true
                index += 1

            case "--print-layout":
                guard mode == .runApp else {
                    throw HostLaunchError.invalidArguments("conflicting mode flags")
                }
                mode = .printLayout
                index += 1

            case "--render-iconset":
                guard mode == .runApp else {
                    throw HostLaunchError.invalidArguments("conflicting mode flags")
                }
                guard index + 2 < arguments.count else {
                    throw HostLaunchError.invalidArguments("--render-iconset requires <svg-path> <output-dir>")
                }
                let svgPath = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL.path
                let outputDir = URL(fileURLWithPath: arguments[index + 2]).standardizedFileURL.path
                mode = .renderIconset(svgPath: svgPath, outputDir: outputDir)
                index += 3

            default:
                throw HostLaunchError.invalidArguments("unknown option: \(arg)")
            }
        }

        return HostLaunchOptions(
            port: port,
            dataDir: dataDir,
            debugTrace: debugTrace,
            launchedByAgent: launchedByAgent,
            hasExplicitPort: hasExplicitPort,
            hasExplicitDataDir: hasExplicitDataDir,
            mode: mode
        )
    }
}

public struct HostBundlePaths: Sendable, Equatable, Codable {
    public let bundleRoot: String
    public let contentsDir: String
    public let hostExecutablePath: String
    public let frameworksDir: String
    public let sparkleFrameworkPath: String
    public let nodeExecutablePath: String
    public let nativeBinDir: String
    public let collectorExecutablePath: String
    public let keyStoreExecutablePath: String
    public let nativeManifestDir: String
    public let nativeManifestPath: String
    public let storageLockPath: String
    public let storageLockManifestPath: String
    public let runtimeRoot: String
    public let cliScriptPath: String

    public init(
        bundleRoot: String,
        contentsDir: String,
        hostExecutablePath: String,
        frameworksDir: String,
        sparkleFrameworkPath: String,
        nodeExecutablePath: String,
        nativeBinDir: String,
        collectorExecutablePath: String,
        keyStoreExecutablePath: String,
        nativeManifestDir: String,
        nativeManifestPath: String,
        storageLockPath: String,
        storageLockManifestPath: String,
        runtimeRoot: String,
        cliScriptPath: String
    ) {
        self.bundleRoot = bundleRoot
        self.contentsDir = contentsDir
        self.hostExecutablePath = hostExecutablePath
        self.frameworksDir = frameworksDir
        self.sparkleFrameworkPath = sparkleFrameworkPath
        self.nodeExecutablePath = nodeExecutablePath
        self.nativeBinDir = nativeBinDir
        self.collectorExecutablePath = collectorExecutablePath
        self.keyStoreExecutablePath = keyStoreExecutablePath
        self.nativeManifestDir = nativeManifestDir
        self.nativeManifestPath = nativeManifestPath
        self.storageLockPath = storageLockPath
        self.storageLockManifestPath = storageLockManifestPath
        self.runtimeRoot = runtimeRoot
        self.cliScriptPath = cliScriptPath
    }

    public static func resolveAndVerify(executablePath: String) throws -> HostBundlePaths {
        guard executablePath.hasPrefix("/") else {
            throw HostLaunchError.unsafePath(executablePath)
        }
        let normalizedExe = URL(fileURLWithPath: executablePath).standardized.path
        let macOSDir = URL(fileURLWithPath: normalizedExe).deletingLastPathComponent().path
        let contentsDir = URL(fileURLWithPath: macOSDir).deletingLastPathComponent().path
        let bundleRoot = URL(fileURLWithPath: contentsDir).deletingLastPathComponent().path

        let frameworksDir = (contentsDir as NSString).appendingPathComponent("Frameworks")
        let sparkleFrameworkPath = (frameworksDir as NSString).appendingPathComponent("Sparkle.framework")
        let helpersDir = (contentsDir as NSString).appendingPathComponent("Helpers")
        let plugInsDir = (contentsDir as NSString).appendingPathComponent("PlugIns")
        let resourcesDir = (contentsDir as NSString).appendingPathComponent("Resources")
        let manifestsDir = (resourcesDir as NSString).appendingPathComponent("manifests")
        let runtimeRoot = (resourcesDir as NSString).appendingPathComponent("runtime")

        let nodeExecutablePath = (helpersDir as NSString).appendingPathComponent("node")
        let collectorExecutablePath = (helpersDir as NSString).appendingPathComponent("computer-history-collector")
        let keyStoreExecutablePath = (helpersDir as NSString).appendingPathComponent("computer-history-key-store")
        let nativeManifestPath = (manifestsDir as NSString).appendingPathComponent("manifest.json")
        let storageLockPath = (plugInsDir as NSString).appendingPathComponent("computer-history-storage-lock.node")
        let storageLockManifestPath = (manifestsDir as NSString).appendingPathComponent("storage-lock.manifest.json")
        let runtimeDistDir = (runtimeRoot as NSString).appendingPathComponent("dist")
        let runtimeServerDir = (runtimeDistDir as NSString).appendingPathComponent("server")
        let cliScriptPath = (runtimeServerDir as NSString).appendingPathComponent("cli.js")

        for dir in [
            bundleRoot,
            contentsDir,
            macOSDir,
            frameworksDir,
            sparkleFrameworkPath,
            helpersDir,
            plugInsDir,
            resourcesDir,
            manifestsDir,
            runtimeRoot,
            runtimeDistDir,
            runtimeServerDir,
        ] {
            try verifySafeDirectory(dir)
        }
        for exe in [normalizedExe, nodeExecutablePath, collectorExecutablePath, keyStoreExecutablePath] {
            try verifySafeFile(exe, requireExecutable: true)
        }
        for file in [nativeManifestPath, storageLockPath, storageLockManifestPath, cliScriptPath] {
            try verifySafeFile(file, requireExecutable: false)
        }

        return HostBundlePaths(
            bundleRoot: bundleRoot,
            contentsDir: contentsDir,
            hostExecutablePath: normalizedExe,
            frameworksDir: frameworksDir,
            sparkleFrameworkPath: sparkleFrameworkPath,
            nodeExecutablePath: nodeExecutablePath,
            nativeBinDir: helpersDir,
            collectorExecutablePath: collectorExecutablePath,
            keyStoreExecutablePath: keyStoreExecutablePath,
            nativeManifestDir: manifestsDir,
            nativeManifestPath: nativeManifestPath,
            storageLockPath: storageLockPath,
            storageLockManifestPath: storageLockManifestPath,
            runtimeRoot: runtimeRoot,
            cliScriptPath: cliScriptPath
        )
    }

    public static func childEnvironment(
        parentEnv: [String: String],
        paths: HostBundlePaths,
        dataDir: String,
        infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]
    ) -> [String: String] {
        let allowedParentKeys = [
            "HOME",
            "USER",
            "LOGNAME",
            "TMPDIR",
            "LANG",
            "LC_ALL",
            "__CF_USER_TEXT_ENCODING",
            "SECURITYSESSIONID",
        ]
        var env: [String: String] = [:]
        for key in allowedParentKeys {
            if let value = parentEnv[key], !value.isEmpty {
                env[key] = value
            }
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["COMPUTER_HISTORY_DATA_DIR"] = dataDir
        env["COMPUTER_HISTORY_NATIVE_BIN_DIR"] = paths.nativeBinDir
        env["COMPUTER_HISTORY_NATIVE_MANIFEST_DIR"] = paths.nativeManifestDir
        env["COMPUTER_HISTORY_STORAGE_LOCK_PATH"] = paths.storageLockPath
        env["COMPUTER_HISTORY_STORAGE_LOCK_MANIFEST_PATH"] = paths.storageLockManifestPath
        env["COMPUTER_HISTORY_PARENT_LIFELINE"] = "1"
        let defaultChannel =
            UpdateChannelStore.parseChannel(
                infoDictionary[UpdateChannelStore.defaultChannelInfoKey] as? String
            ) ?? .stable
        env[UpdateChannelStore.defaultChannelEnvKey] = defaultChannel.rawValue
        if let shortVersion = (infoDictionary["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !shortVersion.isEmpty {
            env["COMPUTER_HISTORY_APP_SHORT_VERSION"] = shortVersion
        }
        if let buildVersion = (infoDictionary["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !buildVersion.isEmpty {
            env["COMPUTER_HISTORY_APP_BUILD_VERSION"] = buildVersion
        }
        return env
    }

    private static func verifySafeDirectory(_ path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw HostLaunchError.missingBundleComponent(path)
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFDIR, (st.st_mode & 0o022) == 0 else {
            throw HostLaunchError.unsafePath(path)
        }
    }

    private static func verifySafeFile(_ path: String, requireExecutable: Bool) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw HostLaunchError.missingBundleComponent(path)
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFREG, st.st_size > 0, (st.st_mode & 0o022) == 0 else {
            throw HostLaunchError.unsafePath(path)
        }
        if requireExecutable && (st.st_mode & 0o111) == 0 {
            throw HostLaunchError.unsafePath(path)
        }
    }
}
