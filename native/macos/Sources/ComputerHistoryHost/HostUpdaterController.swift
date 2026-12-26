import AppKit
import Foundation
import HostCore
@preconcurrency import Sparkle

@MainActor
final class HostUpdaterController: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let dataDir: String
    private let logWriter: BoundedLogWriter
    private let availability: HostUpdaterAvailability
    private var currentChannel: HostUpdateChannel
    private var reminderState = GentleUpdateReminderState()
    private var sparkleController: SPUStandardUpdaterController?
    private var canCheckObservation: NSKeyValueObservation?
    private var canCheckForUpdatesState = false
    private var startAttempted = false
    private var startErrorMessage: String?

    var onStateChange: (@MainActor (HostUpdateMenuState) -> Void)?

    init(executablePath: String, dataDir: String, logWriter: BoundedLogWriter) {
        self.dataDir = dataDir
        self.logWriter = logWriter
        let infoDictionary = Bundle.main.infoDictionary ?? [:]
        let environment = ProcessInfo.processInfo.environment
        let teamId = HostUpdatePolicy.detectTeamIdentifier(executablePath: executablePath)
        self.availability = HostUpdatePolicy.evaluate(
            infoDictionary: infoDictionary,
            teamIdentifier: teamId,
            environment: environment
        )
        self.currentChannel = UpdateChannelStore.resolveChannel(
            dataDir: dataDir,
            infoDictionary: infoDictionary,
            environment: environment
        )
        super.init()
    }

    /// Starts Sparkle after `applicationDidFinishLaunching` and status-bar callback wiring so
    /// no early delegate or KVO state transitions are missed.
    func start() {
        guard !startAttempted else { return }
        startAttempted = true

        switch availability {
        case .enabled:
            // Rely on Info.plist keys (`SUEnableAutomaticChecks`, `SUScheduledCheckInterval`,
            // `SUAutomaticallyUpdate`, `SUAllowsAutomaticUpdates`) rather than mutating
            // Sparkle's UserDefaults-backed setters on every launch.
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: self,
                userDriverDelegate: self
            )
            do {
                try controller.updater.start()
                _ = controller.updater.clearFeedURLFromUserDefaults()
                self.sparkleController = controller
                self.canCheckForUpdatesState = controller.updater.canCheckForUpdates
                self.canCheckObservation = controller.updater.observe(
                    \.canCheckForUpdates,
                    options: [.initial, .new]
                ) { [weak self] _, change in
                    let observedValue = change.newValue
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            let nextValue = observedValue ?? self.sparkleController?.updater.canCheckForUpdates ?? false
                            self.updateCanCheckForUpdates(nextValue)
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let nextValue = observedValue ?? self.sparkleController?.updater.canCheckForUpdates ?? false
                            self.updateCanCheckForUpdates(nextValue)
                        }
                    }
                }
            } catch {
                self.startErrorMessage = "Updater failed to initialize."
                logWriter.append(rawText: "[host] Sparkle updater failed to start: \(error)\n")
            }

        case .disabled(let reason):
            logWriter.append(rawText: "[host] Sparkle updater disabled (\(reason.rawValue))\n")
        }

        onStateChange?(menuState)
    }

    func stop() {
        canCheckObservation?.invalidate()
        canCheckObservation = nil
    }

    var menuState: HostUpdateMenuState {
        if sparkleController != nil {
            return HostUpdateMenuState(
                canCheckForUpdates: canCheckForUpdatesState,
                pendingVersion: reminderState.pendingVersion,
                disabledReason: nil,
                updateChannel: currentChannel
            )
        }
        if let startErrorMessage {
            return HostUpdateMenuState(
                canCheckForUpdates: false,
                pendingVersion: nil,
                disabledReason: startErrorMessage,
                updateChannel: currentChannel
            )
        }
        if case .disabled(let reason) = availability {
            return HostUpdateMenuState(
                canCheckForUpdates: false,
                pendingVersion: nil,
                disabledReason: reason.menuTooltip,
                updateChannel: currentChannel
            )
        }
        return HostUpdateMenuState(
            canCheckForUpdates: false,
            pendingVersion: nil,
            disabledReason: HostUpdaterDisableReason.unsignedOrAdHocBuild.menuTooltip,
            updateChannel: currentChannel
        )
    }

    func checkForUpdates() {
        guard let sparkleController, sparkleController.updater.canCheckForUpdates else { return }
        // Activate our LSUIElement accessory app so Sparkle's update confirmation window
        // appears in front of other applications.
        NSApp.activate()
        sparkleController.checkForUpdates(nil)
    }

    func setUpdateChannel(_ nextChannel: HostUpdateChannel) {
        guard nextChannel != currentChannel else { return }
        do {
            try UpdateChannelStore.saveChannel(nextChannel, dataDir: dataDir)
        } catch {
            logWriter.append(rawText: "[host] failed to save update channel \(nextChannel.rawValue): \(error)\n")
            return
        }
        currentChannel = nextChannel
        reminderState.clearPendingReminder()
        logWriter.append(rawText: "[host] update channel set to \(nextChannel.rawValue)\n")
        onStateChange?(menuState)
        sparkleController?.updater.resetUpdateCycle()
    }

    func reloadChannelFromDiskIfNeeded() {
        let resolved = UpdateChannelStore.resolveChannel(
            dataDir: dataDir,
            infoDictionary: Bundle.main.infoDictionary ?? [:],
            environment: ProcessInfo.processInfo.environment
        )
        guard resolved != currentChannel else { return }
        currentChannel = resolved
        reminderState.clearPendingReminder()
        logWriter.append(rawText: "[host] update channel reloaded from disk: \(resolved.rawValue)\n")
        onStateChange?(menuState)
        sparkleController?.updater.resetUpdateCycle()
    }

    private func updateCanCheckForUpdates(_ nextValue: Bool) {
        guard canCheckForUpdatesState != nextValue else { return }
        canCheckForUpdatesState = nextValue
        onStateChange?(menuState)
    }

    private func recordScheduledUpdate(version: String) {
        let previous = reminderState.pendingVersion
        reminderState.recordScheduledUpdateFound(version: version, userInitiated: false)
        if reminderState.pendingVersion != previous {
            logWriter.append(rawText: "[host] update available: \(version)\n")
            onStateChange?(menuState)
        }
    }

    private func clearReminderAndNotify() {
        guard reminderState.pendingVersion != nil else { return }
        reminderState.clearPendingReminder()
        onStateChange?(menuState)
    }

    // MARK: - SPUStandardUserDriverDelegate

    nonisolated var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Always surface scheduled updates gently via the menu bar icon dot rather than
        // popping modal dialogs during background or login launches.
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate, !state.userInitiated else { return }
        let version = update.displayVersionString
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.recordScheduledUpdate(version: version)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.recordScheduledUpdate(version: version)
            }
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.clearReminderAndNotify()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.clearReminderAndNotify()
            }
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.clearReminderAndNotify()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.clearReminderAndNotify()
            }
        }
    }

    // MARK: - SPUUpdaterDelegate

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        currentChannel == .canary ? Set(["canary"]) : Set()
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        guard case .enabled(let stableFeedURL, let canaryFeedURL) = availability else {
            return nil
        }
        return (currentChannel == .canary ? canaryFeedURL : stableFeedURL).absoluteString
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.clearReminderAndNotify()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.clearReminderAndNotify()
            }
        }
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        let writer = self.logWriter
        writer.append(rawText: "[host] Sparkle installing update and relaunching application\n")
    }
}
