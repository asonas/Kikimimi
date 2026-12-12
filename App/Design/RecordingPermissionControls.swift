import AppKit
import SwiftUI

/// The action that fits the microphone permission's current state. Shared by the recording settings and the first-run page.
struct MicrophonePermissionControl: View {
    let env: AppEnvironment
    var requestLabel = "許可する"

    var body: some View {
        switch env.readiness.readiness.mic {
        case .notDetermined: Button(requestLabel) { Task { await env.readiness.requestMicrophone() } }
        case .denied, .restricted: Button("システム設定を開く") { RecordingPrivacy.open("Microphone") }
        case .authorized: StatusIndicator(text: "許可済み", tone: .ready, subject: "マイク")
        }
    }
}

struct ScreenPermissionControl: View {
    let env: AppEnvironment
    var requestLabel = "許可する"

    var body: some View {
        switch env.readiness.readiness.screen {
        case .notGranted(let requested):
            if requested { Button("システム設定を開く") { RecordingPrivacy.open("ScreenCapture") } }
            else {
                Button(requestLabel) {
                    env.settings.settings.screenCaptureRequested = true
                    env.readiness.requestScreenCapture()
                }
            }
        case .grantedNeedsRelaunch: Button("再起動") { env.readiness.relaunchApp() }
        case .grantedButFailing: Button("システム設定を開く") { RecordingPrivacy.open("ScreenCapture") }
        case .ready: StatusIndicator(text: "許可済み", tone: .ready, subject: "画面収録")
        }
    }
}

private enum RecordingPrivacy {
    static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
