import AppKit
import Darwin
import Foundation
import HostCore

private func writeStderr(_ message: String) {
    if let data = "\(message)\n".data(using: .utf8) {
        try? FileHandle.standardError.write(contentsOf: data)
    }
}

private func resolveCurrentExecutablePath() -> String {
    if let bundleExe = Bundle.main.executablePath, bundleExe.hasPrefix("/") {
        return bundleExe
    }
    let raw = CommandLine.arguments.first ?? ""
    return URL(fileURLWithPath: raw).standardizedFileURL.path
}

@MainActor
private func runHost() -> Int32 {
    signal(SIGPIPE, SIG_IGN)

    let options: HostLaunchOptions
    do {
        options = try HostLaunchOptions.parse(arguments: CommandLine.arguments)
    } catch {
        writeStderr("ComputerHistoryHost: \(error)")
        return 64
    }

    switch options.mode {
    case .renderIconset(let svgPath, let outputDir):
        do {
            try IconsetRenderer.render(svgPath: svgPath, outputDir: outputDir)
            return 0
        } catch {
            writeStderr("ComputerHistoryHost: \(error)")
            return 1
        }

    case .printLayout:
        do {
            let paths = try HostBundlePaths.resolveAndVerify(executablePath: resolveCurrentExecutablePath())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(paths)
            try FileHandle.standardOutput.write(contentsOf: data)
            try FileHandle.standardOutput.write(contentsOf: Data([0x0a]))
            return 0
        } catch {
            writeStderr("ComputerHistoryHost: \(error)")
            return 1
        }

    case .runApp:
        let paths: HostBundlePaths
        do {
            paths = try HostBundlePaths.resolveAndVerify(executablePath: resolveCurrentExecutablePath())
        } catch {
            writeStderr("ComputerHistoryHost: bundle verification failed: \(error)")
            return 1
        }

        // When launched via LaunchServices (Finder or Sparkle relaunch after update), inherit
        // custom port/data-dir/debug-trace settings from the installed LaunchAgent plist unless
        // explicitly overridden on the command line or environment.
        let installedAgentOptions = LaunchAgentManager()
            .readInstalledOptions(expectedHostExecutablePath: paths.hostExecutablePath)
        let effectiveOptions = options.hydratingInstalledAgentDefaults(installedAgentOptions)

        let lockOutcome: SingleInstanceOutcome
        do {
            lockOutcome = try SingleInstanceLock.acquire(dataDir: effectiveOptions.dataDir, port: effectiveOptions.port)
        } catch {
            writeStderr("ComputerHistoryHost: single-instance lock failed: \(error)")
            return 1
        }

        switch lockOutcome {
        case .alreadyRunning(let existingPort):
            if !effectiveOptions.launchedByAgent {
                let token = AdminTokenReader.readToken(dataDir: effectiveOptions.dataDir)
                let url = AdminTokenReader.controlPanelURL(port: existingPort, adminToken: token)
                NSWorkspace.shared.open(url)
            }
            return 0

        case .acquired(let instanceLock):
            let logWriter = BoundedLogWriter(dataDir: effectiveOptions.dataDir)
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = HostAppDelegate(
                paths: paths,
                options: effectiveOptions,
                instanceLock: instanceLock,
                logWriter: logWriter
            )
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
            return 0
        }
    }
}

exit(runHost())
