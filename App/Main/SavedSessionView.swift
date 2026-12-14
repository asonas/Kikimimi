import AppKit
import SwiftUI
import RecorderCore

struct SavedSessionView: View {
    let env: AppEnvironment
    let session: SessionListing
    let job: TranscriptionJobState?
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Notice(tone: .success, title: "録音を保存しました")
            switch job {
            case .waiting(.modelNotReady(let model)):
                Notice(tone: .warning, title: "文字起こしにはモデルのダウンロードが必要です",
                       action: .init(label: "ダウンロード", isEnabled: {
                           switch env.transcription.status(of: model) {
                           case .downloading, .optimizing: false
                           default: env.transcription.removalBlock(of: model) != .removing
                               && !env.recorder.phase.isCapturing && !env.termination.requested
                           }
                       }()) { Task { await env.transcription.installModel(model) } })
            case .waiting(.recordingInProgress):
                Notice(tone: .warning, title: "録音が終わるのを待っています",
                       message: "いまの録音が終わると、文字起こしを始めます。")
            case .failed(let message):
                Notice(tone: .danger, title: "文字起こしができませんでした",
                       message: "録音した音声は残っています。",
                       action: .init(label: "やり直す", isEnabled: !env.termination.requested) { env.transcription.enqueue(session.ref) })
                Text(message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
            default:
                progressPanel
            }
            HStack {
                Text("音声ファイルを確認する").kikimimiText(.label)
                Spacer()
                Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([session.ref.folder.url]) }
                    .buttonStyle(KikimimiButtonStyle.secondary)
            }
            Text("文字起こしが完了すると、要約とチャットを利用できます。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
    }

    private var progressPanel: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack {
                Text(panelTitle).kikimimiText(.heading)
                Spacer()
                if case .running = job { Text("\(Int(fraction * 100))%").kikimimiText(.heading).monospacedDigit() }
            }
            if case .running = job {
                GeometryReader { geometry in
                    Rectangle().fill(KikimimiColor.selected)
                    Rectangle().fill(KikimimiColor.ink).frame(width: geometry.size.width * fraction)
                }
                .frame(height: 6).accessibilityElement(children: .ignore)
                .accessibilityLabel("文字起こし、\(Int(fraction * 100))パーセント")
            }
            if let panelDescription { Text(panelDescription).kikimimiText(.body).foregroundStyle(KikimimiColor.secondary) }
            if job == nil || job == .done {
                Button("文字起こしを開始") { env.transcription.enqueue(session.ref) }
                    .buttonStyle(KikimimiButtonStyle.secondary)
                    // Right after a transcript is saved this page can still show; see SessionInfoSheet for why.
                    .disabled(env.termination.requested || env.autoFollowUp.isRunning(session.ref))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(32)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }
    private var fraction: Double {
        guard case .running(let value) = job, value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
    private var panelTitle: String {
        switch job {
        case .running: "文字起こし中"
        case nil, .done: "文字起こし未実行"
        default: "文字起こしを待っています"
        }
    }
    private var panelDescription: String? {
        switch job {
        case .queued: "順番が来ると始まります。"
        case nil, .done: nil
        default: "ウィンドウを閉じても処理は続きます。"
        }
    }
}
