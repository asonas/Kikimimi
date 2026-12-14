import AppKit
import SwiftUI
import RecorderCore

struct MenuView: View {
    let env: AppEnvironment
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Kikimimi").font(.headline)
                Spacer(minLength: 0)
                backgroundStatus
            }
            switch env.recorder.phase {
            case .idle:
                if !env.readiness.readiness.canRecord {
                    Text(env.readiness.readiness.setupMessage).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Button(env.readiness.readiness.canRecord ? "新しい録音" : "準備を続ける") {
                    if env.readiness.readiness.canRecord { env.navigation.prepare() }
                    else { env.navigation.showSetup() }
                    AppDelegate.showMainWindow?()
                }
                .disabled(env.termination.requested)
                Button("ウィンドウを開く") { show("main") }
            case .preparing: StatusIndicator(text: "録音を準備しています", tone: .progress)
            case .recording(let recording):
                HStack {
                    if case .recording(_, trackProblem: true) = env.status {
                        StatusIndicator(text: "録音中・入力を確認", tone: .attention)
                    } else {
                        StatusIndicator(text: "録音中", tone: .recording)
                    }
                    Text(recording.startedAt, style: .timer).monospacedDigit()
                }
                Button("録音を停止") { Task { await env.recorder.stop() } }
            case .stopping: StatusIndicator(text: "録音を保存しています", tone: .progress)
            }
            Divider()
            Button("終了") { NSApp.terminate(nil) }
        }
        .padding()
        .frame(width: 260)
    }

    /// What runs or needs a look while no recording is going on. The icon alone does not say it.
    @ViewBuilder private var backgroundStatus: some View {
        switch env.status {
        case .transcribing(let fraction, _):
            StatusIndicator(text: "文字起こし中 \(Int(min(1, max(0, fraction.isFinite ? fraction : 0)) * 100))%", tone: .progress)
        case .needsAttention(let message): StatusIndicator(text: message, tone: .attention)
        case .recording, .preparing, .saving, .idle: EmptyView()
        }
    }

    private func show(_ id: String) {
        if id == "main" { AppDelegate.showMainWindow?(); return }
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }
}
