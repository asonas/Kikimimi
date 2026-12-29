import AppKit
import SwiftUI
import RecorderCore

struct SessionInfoSheet: View {
    let env: AppEnvironment
    let session: SessionListing
    let state: SessionDetailState
    let job: TranscriptionJobState?
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingTrash = false
    // nil means untouched in this sheet; closing discards the choice.
    @State private var remoteSpeakers: Int?
    @State private var saving = false
    @State private var error: String?

    private var showsRemoteSpeakers: Bool {
        env.settings.settings.separateVoices && state.meta?.tracks.remote?.audio.map { !$0.isEffectivelySilent } == true
    }
    // A new transcript arriving while the automatic run summarizes the old one would mix the two in one note.
    private var cannotRetranscribe: Bool {
        saving || (session.state != .readyToTranscribe && session.state != .transcribed) || job?.isBusy == true
            || env.termination.requested || env.autoFollowUp.isRunning(session.ref)
    }
    var body: some View {
        MainSheet {
            Text("録音の情報").kikimimiText(.heading)
            VStack(spacing: 0) {
                row("録音名", session.displayName)
                row("日時", SessionDate.detail(session.startedAt, timeZone: state.meta.flatMap { TimeZone(identifier: $0.timeZone) }))
                row("録音時間", session.durationSeconds.map(SessionDate.duration) ?? "—")
                row("自分の音声", SessionTrackPresentation.text(.me, meta: state.meta, state: session.state))
                row("相手の音声", SessionTrackPresentation.text(.remote, meta: state.meta, state: session.state))
                if showsRemoteSpeakers {
                    row("相手の人数") {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("相手の人数", selection: Binding(
                                get: { remoteSpeakers ?? state.meta?.remoteSpeakerCount ?? 0 },
                                set: { remoteSpeakers = $0 })) {
                                Text("自動").tag(0)
                                ForEach(SessionMeta.remoteSpeakerRange, id: \.self) { count in
                                    Text("\(count)人").tag(count)
                                }
                            }
                            .pickerStyle(.menu).labelsHidden().fixedSize()
                            .disabled(cannotRetranscribe)
                            if remoteSpeakers != nil {
                                Text("「文字起こしをやり直す」を押すと保存して反映します。")
                                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                            }
                        }
                    }
                }
            }
            if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            HStack(spacing: 12) {
                Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([session.ref.folder.url]) }
                Button("文字起こしをやり直す", action: retranscribe).disabled(cannotRetranscribe)
                Spacer()
                Button("録音を削除…") { confirmingTrash = true }.buttonStyle(KikimimiButtonStyle.dangerText)
                    .disabled(saving || !env.canTrash(session))
            }
            .buttonStyle(KikimimiButtonStyle.secondary)
            Button("閉じる") { dismiss() }.buttonStyle(KikimimiButtonStyle.text)
                .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $confirmingTrash) {
            DeleteRecordingSheet(env: env, session: session, close: { confirmingTrash = false }) {
                confirmingTrash = false
                dismiss()
            }
        }
    }
    private func row(_ label: String, _ value: String) -> some View {
        row(label) {
            Text(value).kikimimiText(.label).textSelection(.enabled)
        }
    }
    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text(label).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).frame(width: 130, alignment: .leading)
                content().frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 20)
            MainDivider()
        }
    }

    private func retranscribe() {
        guard !cannotRetranscribe else { return }
        guard showsRemoteSpeakers, let remoteSpeakers else {
            env.transcription.enqueue(session.ref); dismiss(); return
        }
        saving = true; error = nil
        Task {
            do {
                try await env.store.saveRemoteSpeakers(session.ref, remoteSpeakers)
                env.transcription.enqueue(session.ref)
                dismiss()
            } catch {
                self.error = "相手の人数を保存できませんでした: \(error.localizedDescription)"
                saving = false
            }
        }
    }
}

enum SessionTrackPresentation {
    /// `state` words an unfinished capture: 録音中 only while it is still being recorded, 保存が未完了 after.
    static func text(_ track: Track, meta: SessionMeta?, state: SessionState) -> String {
        guard let meta else { return "録音情報を読み込んでいます" }
        guard let value = meta.tracks[track] else { return "音声なし" }
        let status: String
        if let failure = value.failure { status = "入力の停止: \(failure.message)" }
        else if let audio = value.audio { status = audio.isEffectivelySilent ? "無音のため文字起こしを省略" : "保存済み" }
        else { status = meta.capture == .inProgress ? state.label : "音声は未保存" }
        return "\(value.source.displayName) / \(status)"
    }
}

extension TrackSource {
    var displayName: String {
        switch self {
        case .mic(_, let name, let channel, _): name + (channel.map { " · INPUT \($0)" } ?? " · 全チャンネル")
        case .app(_, let name): name
        case .allSystemAudio: "全システム音"
        }
    }
}
