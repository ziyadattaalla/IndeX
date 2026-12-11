
import AppKit
import AVFoundation
import CoreGraphics
import Speech

@MainActor
final class PermissionManager {
    private let state: AgentState

    init(state: AgentState) {
        self.state = state
        refreshStatuses()
    }

    func refreshStatuses() {
        state.hasAccessibility = AXIsProcessTrusted()
        state.hasMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        state.hasSpeechRecognition = SFSpeechRecognizer.authorizationStatus() == .authorized
        state.screenRecordingGranted = CGPreflightScreenCaptureAccess()
    }

    func requestAllPermissions() async {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            state.hasMicrophone = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            state.hasMicrophone = (micStatus == .authorized)
        }

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        if speechStatus == .notDetermined {
            let resolvedStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { authStatus in
                    continuation.resume(returning: authStatus)
                }
            }
            state.hasSpeechRecognition = (resolvedStatus == .authorized)
        } else {
            state.hasSpeechRecognition = (speechStatus == .authorized)
        }

        let isTrusted = AXIsProcessTrusted()
        if isTrusted {
            state.hasAccessibility = true
        } else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            state.hasAccessibility = AXIsProcessTrustedWithOptions(options)
        }

        refreshStatuses()
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        refreshStatuses()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}
