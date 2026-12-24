import Foundation
import AppKit
import ApplicationServices
import CollectorCore

private struct OptionalGrantPermission: Encodable {
    let state: String
    let promptRequested: Bool
    let settingsOpened: Bool
}
private struct PermissionResponse: Encodable {
    let version = 1
    let action: PermissionAction
    let accessibility: String
    let desktop: DesktopAssessment
    let screenRecording: OptionalGrantPermission
    let promptRequested: Bool
    let settingsOpened: Bool
    let captured = false
    let inputMonitoring: OptionalGrantPermission
}

/// Only reached by the dedicated owner-initiated Host endpoint. No monitor,
/// owner lock, worker, AX value, screenshot or Keychain operation is created.
func runPermissionAction(_ action: PermissionAction) -> Int32 {
    // Initialize CoreGraphics WindowServer connection in headless CLI runs before TCC preflight.
    _ = CGMainDisplayID()
    let prompt = action == .requestAccessibility
    let trusted: Bool
    if prompt {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        // A request is asynchronous. A false return is NOT a failed request or
        // proof that the user denied; UI must offer an explicit check afterwards.
        trusted = AXIsProcessTrustedWithOptions(options)
    } else {
        trusted = AXIsProcessTrusted()
    }
    var opened = false
    // Registering via AXIsProcessTrustedWithOptions pre-populates the app in TCC, but macOS
    // (including macOS 27 per-app-access under background LaunchAgent helpers) may suppress the
    // legacy alert without opening System Settings. Open the Privacy_Accessibility pane directly
    // whenever a request leaves Accessibility not-granted.
    if action == .openAccessibilitySettings || (prompt && !trusted) {
        opened = NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    let inputPrompt = action == .requestInputMonitoring
    // Independent Input Monitoring grant. No event tap is created by onboarding.
    if inputPrompt { _ = CGRequestListenEventAccess() }
    let inputGranted = CGPreflightListenEventAccess()
    var inputSettingsOpened = false
    if action == .openInputMonitoringSettings || (inputPrompt && !inputGranted) {
        inputSettingsOpened = NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
    let input = OptionalGrantPermission(state: inputGranted ? "granted" : "not-granted",
        promptRequested: inputPrompt, settingsOpened: inputSettingsOpened)
    let screenPrompt = action == .requestScreenRecording
    // Independent Screen Recording grant for opt-in Layer 1 visual OCR. No pixels are captured here.
    if screenPrompt { _ = CGRequestScreenCaptureAccess() }
    var screenSettingsOpened = false
    if action == .openScreenRecordingSettings {
        screenSettingsOpened = NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    let screenRecording = OptionalGrantPermission(
        state: CGPreflightScreenCaptureAccess() ? "granted" : "not-granted",
        promptRequested: screenPrompt,
        settingsOpened: screenSettingsOpened
    )
    let response = PermissionResponse(
        action: action,
        accessibility: trusted ? "granted" : "not-granted",
        desktop: desktopAssessment(),
        screenRecording: screenRecording,
        promptRequested: prompt,
        settingsOpened: opened,
        inputMonitoring: input
    )
    guard var data = try? JSONEncoder().encode(response), data.count < 4096 else { return 70 }
    data.append(10)
    do {
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        return 74
    }
    return 0
}
