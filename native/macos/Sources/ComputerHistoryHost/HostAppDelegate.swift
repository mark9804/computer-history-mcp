import AppKit
import Darwin
import Foundation
import HostCore

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let paths: HostBundlePaths
    private let options: HostLaunchOptions
    private let instanceLock: SingleInstanceLock
    private let logWriter: BoundedLogWriter
    private let client: LoopbackAdminClient
    private let launchAgentManager = LaunchAgentManager()
    private let updaterController: HostUpdaterController
    private let versionMenuTitle: String
    private let repositoryURL: URL

    private var supervisor: NodeWorkerSupervisor?
    private var statusItem: NSStatusItem?
    private var menu: NSMenu?

    private let headlineItem = NSMenuItem(title: "Server Starting...", action: nil, keyEquivalent: "")
    private let authorizeKeychainItem = NSMenuItem(title: "Authorize Keychain Access...", action: #selector(authorizeKeychainClicked), keyEquivalent: "")
    private let initializeStorageItem = NSMenuItem(title: "Initialize Encrypted Storage", action: #selector(initializeStorageClicked), keyEquivalent: "")
    private let restartServerItem = NSMenuItem(title: "Restart Background Server", action: #selector(restartServerClicked), keyEquivalent: "")
    private let primaryCaptureItem = NSMenuItem(title: "Start Capture", action: #selector(primaryCaptureClicked), keyEquivalent: "")
    private let stopCaptureItem = NSMenuItem(title: "Stop Capture", action: #selector(stopCaptureClicked), keyEquivalent: "")
    private let openPanelItem = NSMenuItem(title: "Open Control Panel...", action: #selector(openControlPanelClicked), keyEquivalent: "o")
    private let copyMcpItem = NSMenuItem(title: "Copy MCP Endpoint URL", action: #selector(copyMcpEndpointClicked), keyEquivalent: "")
    private let reloadCollectorItem = NSMenuItem(title: "Reload Collector", action: #selector(reloadCollectorClicked), keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLoginClicked), keyEquivalent: "")
    // Right-aligned external-link arrow in AppKit's native shortcut column (zero custom view / width inflation).
    private let versionItem = NSMenuItem(title: "Computer History", action: #selector(openRepositoryClicked), keyEquivalent: "\u{2197}")
    private let checkForUpdatesItem = NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdatesClicked), keyEquivalent: "")
    private let updateChannelItem = NSMenuItem(title: "Update Channel", action: nil, keyEquivalent: "")
    private let stableChannelItem = NSMenuItem(title: HostUpdateChannel.stable.menuTitle, action: #selector(selectStableChannelClicked), keyEquivalent: "")
    private let canaryChannelItem = NSMenuItem(title: HostUpdateChannel.canary.menuTitle, action: #selector(selectCanaryChannelClicked), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "Quit Computer History", action: #selector(quitClicked), keyEquivalent: "q")

    private var workerState: WorkerRuntimeState = .starting
    private var observedStatus: ObservedStatus?
    private var currentProjection: MenuProjection
    private var statusEpoch: UInt64 = 0
    private var actionInFlight = false
    private var pollTimer: Timer?
    private var startupPollTask: Task<Void, Never>?
    private var signalSources: [DispatchSourceSignal] = []
    private var wakeObserver: NSObjectProtocol?
    private var terminationStarted = false

    init(
        paths: HostBundlePaths,
        options: HostLaunchOptions,
        instanceLock: SingleInstanceLock,
        logWriter: BoundedLogWriter
    ) {
        self.paths = paths
        self.options = options
        self.instanceLock = instanceLock
        self.logWriter = logWriter
        self.client = LoopbackAdminClient(port: options.port, dataDir: options.dataDir)
        let info = Bundle.main.infoDictionary ?? [:]
        let resolvedVersionTitle = HostUpdatePolicy.formatVersionMenuTitle(infoDictionary: info)
        let resolvedRepoURL = HostUpdatePolicy.resolveRepositoryURL(infoDictionary: info)
        self.versionMenuTitle = resolvedVersionTitle
        self.repositoryURL = resolvedRepoURL
        let updater = HostUpdaterController(
            executablePath: paths.hostExecutablePath,
            dataDir: options.dataDir,
            logWriter: logWriter
        )
        self.updaterController = updater
        self.currentProjection = MenuProjection.project(
            workerState: .starting,
            status: nil,
            port: options.port,
            updateState: updater.menuState,
            versionMenuTitle: resolvedVersionTitle,
            repositoryURL: resolvedRepoURL
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        updaterController.onStateChange = { [weak self] _ in
            self?.applyProjection()
        }
        setupStatusBar()
        updaterController.start()
        applyProjection()
        observeSystemWake()

        let sup = NodeWorkerSupervisor(
            paths: paths,
            options: options,
            logWriter: logWriter
        ) { [weak self] nextWorkerState in
            guard let self else { return }
            self.statusEpoch &+= 1
            self.workerState = nextWorkerState
            if nextWorkerState != .running {
                self.observedStatus = nil
            }
            self.applyProjection()
            if nextWorkerState == .running {
                self.startBootstrapPolling()
            }
        }
        self.supervisor = sup
        sup.start()
        scheduleBackgroundPollTimer()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationStarted {
            return .terminateLater
        }
        terminationStarted = true
        Task { @MainActor [weak self] in
            if let self {
                await self.performGracefulShutdown()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
            // Wake NSApplication's event loop immediately so idle accessory runs do not stall exit.
            if let wakeEvent = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                subtype: 0,
                data1: 0,
                data2: 0
            ) {
                NSApp.postEvent(wakeEvent, atStart: true)
            }
        }
        return .terminateLater
    }

    func menuWillOpen(_ menu: NSMenu) {
        syncLaunchAtLoginState()
        updaterController.reloadChannelFromDiskIfNeeded()
        // Avoid queueing checkPermissions() behind long-running exclusive() operations
        // (such as initializeKey / authorizeKey) so live storageInitProgress stays responsive.
        refreshStatus(includePermissions: !actionInFlight)
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        headlineItem.isEnabled = false
        for actionItem in [
            authorizeKeychainItem,
            initializeStorageItem,
            restartServerItem,
            primaryCaptureItem,
            stopCaptureItem,
            openPanelItem,
            copyMcpItem,
            reloadCollectorItem,
            launchAtLoginItem,
            versionItem,
            checkForUpdatesItem,
            stableChannelItem,
            canaryChannelItem,
            quitItem,
        ] {
            actionItem.target = self
        }

        versionItem.keyEquivalentModifierMask = []
        versionItem.toolTip = "Open GitHub Repository (\(repositoryURL.absoluteString))"

        let channelMenu = NSMenu()
        channelMenu.autoenablesItems = false
        channelMenu.addItem(stableChannelItem)
        channelMenu.addItem(canaryChannelItem)
        updateChannelItem.submenu = channelMenu

        menu.addItem(headlineItem)
        menu.addItem(authorizeKeychainItem)
        menu.addItem(initializeStorageItem)
        menu.addItem(restartServerItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(primaryCaptureItem)
        menu.addItem(stopCaptureItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(openPanelItem)
        menu.addItem(copyMcpItem)
        menu.addItem(reloadCollectorItem)
        menu.addItem(launchAtLoginItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(versionItem)
        menu.addItem(checkForUpdatesItem)
        menu.addItem(updateChannelItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
        self.menu = menu
        applyProjection()
    }

    private func applyProjection() {
        let projection = MenuProjection.project(
            workerState: workerState,
            status: observedStatus,
            port: options.port,
            updateState: updaterController.menuState,
            versionMenuTitle: versionMenuTitle,
            repositoryURL: repositoryURL
        )
        currentProjection = projection

        if let button = statusItem?.button {
            button.image = MenuBarIconRenderer.image(
                for: projection.badgeState,
                hasUpdate: projection.hasPendingUpdate
            )
            let updateSuffix = projection.hasPendingUpdate ? " (Update Available)" : ""
            button.toolTip = "Computer History - \(projection.headlineText)\(updateSuffix)"
        }

        headlineItem.title = projection.headlineText

        authorizeKeychainItem.isHidden = !projection.showAuthorizeKeychain
        authorizeKeychainItem.isEnabled = !actionInFlight && projection.showAuthorizeKeychain

        initializeStorageItem.isHidden = !projection.showInitializeStorage
        initializeStorageItem.isEnabled = !actionInFlight && projection.showInitializeStorage

        restartServerItem.isHidden = !projection.showRestartServer
        restartServerItem.isEnabled = !actionInFlight && projection.showRestartServer

        if let primary = projection.primaryCaptureAction {
            primaryCaptureItem.isHidden = false
            primaryCaptureItem.title = primary.menuTitle
            primaryCaptureItem.isEnabled = !actionInFlight
        } else {
            primaryCaptureItem.isHidden = true
            primaryCaptureItem.isEnabled = false
        }

        stopCaptureItem.isHidden = !projection.canStopCapture
        stopCaptureItem.isEnabled = !actionInFlight && projection.canStopCapture

        openPanelItem.isEnabled = true
        copyMcpItem.isEnabled = true
        reloadCollectorItem.isEnabled = !actionInFlight && projection.canReloadCollector
        syncLaunchAtLoginState()
        versionItem.title = projection.versionMenuTitle
        versionItem.isEnabled = !terminationStarted
        checkForUpdatesItem.title = projection.updateMenuTitle
        checkForUpdatesItem.isEnabled = !terminationStarted && projection.canCheckForUpdates
        checkForUpdatesItem.toolTip = projection.updateDisabledReason
        updateChannelItem.isEnabled = !terminationStarted
        stableChannelItem.state = projection.updateChannel == .stable ? .on : .off
        stableChannelItem.isEnabled = !terminationStarted
        canaryChannelItem.state = projection.updateChannel == .canary ? .on : .off
        canaryChannelItem.isEnabled = !terminationStarted
        quitItem.isEnabled = !terminationStarted
    }

    private func syncLaunchAtLoginState() {
        let enabled = launchAgentManager.isEnabled(expectedHostExecutablePath: paths.hostExecutablePath)
        launchAtLoginItem.state = enabled ? .on : .off
        launchAtLoginItem.isEnabled = !terminationStarted
    }

    private func startBootstrapPolling() {
        startupPollTask?.cancel()
        let expectedEpoch = statusEpoch
        startupPollTask = Task { @MainActor [weak self] in
            let delaysMs: [UInt64] = [250, 500, 1_000, 2_000, 3_000]
            for delay in delaysMs {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                guard !Task.isCancelled, let self,
                      self.workerState == .running,
                      !self.terminationStarted,
                      self.statusEpoch == expectedEpoch else { return }
                let includePerms = !self.actionInFlight
                if let status = try? await self.client.fetchStatus(includePermissions: includePerms) {
                    guard !Task.isCancelled,
                          self.workerState == .running,
                          !self.terminationStarted,
                          self.statusEpoch == expectedEpoch else { return }
                    let mergedPermissions = status.permissions ?? self.observedStatus?.permissions
                    self.observedStatus = ObservedStatus(
                        state: status.state,
                        reason: status.reason,
                        storageInitProgress: status.storageInitProgress,
                        permissions: mergedPermissions
                    )
                    self.applyProjection()
                    return
                }
            }
        }
    }

    private func scheduleBackgroundPollTimer() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.workerState == .running, !self.terminationStarted else { return }
                let includePerms = !self.actionInFlight && self.currentProjection.badgeState == .attention
                self.refreshStatus(includePermissions: includePerms)
            }
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func observeSystemWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshStatus(includePermissions: !self.actionInFlight)
            }
        }
    }

    private func refreshStatus(includePermissions: Bool) {
        guard workerState == .running, !terminationStarted else { return }
        let requestEpoch = statusEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fresh = try await self.client.fetchStatus(includePermissions: includePermissions)
                guard self.workerState == .running,
                      !self.terminationStarted,
                      self.statusEpoch == requestEpoch else { return }
                // Preserve last known permissions when background timer polls with permissions=0.
                let mergedPermissions = fresh.permissions ?? self.observedStatus?.permissions
                self.observedStatus = ObservedStatus(
                    state: fresh.state,
                    reason: fresh.reason,
                    storageInitProgress: fresh.storageInitProgress,
                    permissions: mergedPermissions
                )
                self.applyProjection()
            } catch {
                // Keep prior projection during transient startup/reload gaps.
            }
        }
    }

    private func runAdminAction(_ name: String, _ work: @escaping @Sendable (LoopbackAdminClient) async throws -> ObservedStatus) {
        guard !actionInFlight, !terminationStarted else { return }
        actionInFlight = true
        applyProjection()

        let client = self.client
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.actionInFlight = false
                self.applyProjection()
            }
            do {
                let updated = try await work(client)
                guard !self.terminationStarted, self.workerState == .running else { return }
                self.statusEpoch &+= 1
                let mergedPermissions = updated.permissions ?? self.observedStatus?.permissions
                self.observedStatus = ObservedStatus(
                    state: updated.state,
                    reason: updated.reason,
                    storageInitProgress: updated.storageInitProgress,
                    permissions: mergedPermissions
                )
                self.applyProjection()
                self.refreshStatus(includePermissions: true)
            } catch {
                self.logWriter.append(rawText: "[host] action '\(name)' failed: \(error)\n")
                self.refreshStatus(includePermissions: true)
            }
        }
    }

    @objc private func authorizeKeychainClicked() {
        runAdminAction("authorize-keychain") { client in
            try await client.authorizeKeychain()
        }
    }

    @objc private func initializeStorageClicked() {
        runAdminAction("initialize-storage") { client in
            try await client.initializeKey()
        }
    }

    @objc private func restartServerClicked() {
        observedStatus = nil
        supervisor?.manualRestart()
        applyProjection()
    }

    @objc private func primaryCaptureClicked() {
        guard let action = currentProjection.primaryCaptureAction else { return }
        switch action {
        case .start:
            runAdminAction("start-capture") { client in
                try await client.startCapture()
            }
        case .pause:
            runAdminAction("pause-capture") { client in
                try await client.pauseCapture()
            }
        case .resume:
            runAdminAction("resume-capture") { client in
                try await client.resumeCapture()
            }
        }
    }

    @objc private func stopCaptureClicked() {
        runAdminAction("stop-capture") { client in
            try await client.stopCapture()
        }
    }

    @objc private func openControlPanelClicked() {
        let token = AdminTokenReader.readToken(dataDir: options.dataDir)
        let url = AdminTokenReader.controlPanelURL(port: options.port, adminToken: token)
        NSWorkspace.shared.open(url)
    }

    @objc private func copyMcpEndpointClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentProjection.mcpEndpointURL, forType: .string)
    }

    @objc private func reloadCollectorClicked() {
        runAdminAction("reload-collector") { client in
            try await client.reloadCollector()
        }
    }

    @objc private func toggleLaunchAtLoginClicked() {
        guard !terminationStarted else { return }
        let currentlyEnabled = launchAgentManager.isEnabled(expectedHostExecutablePath: paths.hostExecutablePath)
        do {
            try launchAgentManager.setEnabled(
                !currentlyEnabled,
                hostExecutablePath: paths.hostExecutablePath,
                options: options
            )
        } catch {
            logWriter.append(rawText: "[host] failed to update launch-at-login setting: \(error)\n")
        }
        syncLaunchAtLoginState()
    }

    @objc private func openRepositoryClicked() {
        guard !terminationStarted else { return }
        NSWorkspace.shared.open(currentProjection.repositoryURL)
    }

    @objc private func checkForUpdatesClicked() {
        guard !terminationStarted else { return }
        updaterController.checkForUpdates()
    }

    @objc private func selectStableChannelClicked() {
        guard !terminationStarted else { return }
        updaterController.setUpdateChannel(.stable)
    }

    @objc private func selectCanaryChannelClicked() {
        guard !terminationStarted else { return }
        updaterController.setUpdateChannel(.canary)
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }

    private func initiateSignalShutdown(signal sig: Int32) {
        guard !terminationStarted else { return }
        terminationStarted = true
        logWriter.append(rawText: "[host] received signal \(sig); shutting down\n")
        Task { @MainActor [weak self] in
            if let self {
                await self.performGracefulShutdown()
            }
            Darwin.exit(0)
        }
    }

    private func installSignalHandlers() {
        // Ignore default disposition BEFORE activating DispatchSourceSignal so handlers run reliably.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    // Bypass NSApp.terminate(nil), which can stall in an idle accessory event loop
                    // until launchd hits its 5s ExitTimeOut and sends SIGKILL.
                    self?.initiateSignalShutdown(signal: sig)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func performGracefulShutdown() async {
        updaterController.stop()
        startupPollTask?.cancel()
        startupPollTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()

        if let supervisor {
            await supervisor.shutdown(graceTimeoutSeconds: 3.0)
        }
        instanceLock.release()
    }
}
