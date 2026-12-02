import SwiftUI
import RecorderCore

struct RecordingSessionView: View {
    let env: AppEnvironment
    let recording: RecordingPhase.Recording
    let meta: SessionMeta?
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 24) {
                SettingsStatus(text: "録音中", ready: false, showsDot: true)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RecordingElapsed.string(startedAt: recording.startedAt, now: context.date)).kikimimiText(.time)
                }
                Spacer()
                Button("小さく表示") { env.recorderWindows.showMini() }.buttonStyle(KikimimiButtonStyle.secondary)
                Button("録音を停止") { Task { await env.recorder.stop() } }.buttonStyle(KikimimiButtonStyle.danger)
            }
            VStack(alignment: .leading, spacing: 16) {
                track(.me)
                track(.remote)
            }
            SessionNoteField(env: env, ref: recording.ref)
            if let entries = env.sessionNotes.entries[recording.ref], !entries.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(entries) { note in
                            HStack(alignment: .top, spacing: 12) {
                                Text(TranscriptTimestamp.format(meta.map { note.timelineSeconds(in: $0) }
                                    ?? max(0, note.at.timeIntervalSince(recording.startedAt))))
                                    .monospacedDigit().foregroundStyle(KikimimiColor.secondary)
                                SessionNoteEntry(note: note).textSelection(.enabled)
                            }.kikimimiText(.small)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 180)
            }
            if recording.health.me == .live, recording.health.remote == .live {
                SettingsStatus(text: "両方の音声を受信しています", showsDot: true)
            }
            if !hasFailure {
                MainDivider()
                Text("ウィンドウを閉じても録音は続きます")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
    }
    @ViewBuilder private func track(_ track: Track) -> some View {
        let health = recording.health[track]
        let other = recording.health[track == .me ? .remote : .me]
        let label = track == .me ? "自分" : "相手"
        let name = meta?.tracks[track]?.source.displayName ?? (track == .me ? "マイク" : "音声アプリ")
        let failed = isFailed(health)
        LiveLevelMeter(channel: "\(label)  ·  \(name)", sample: env.recorder.meterLevels?[track], failed: failed)
        if failed {
            Notice(tone: .warning, title: "\(label)の音声が途切れました",
                   message: track == .me
                       ? "この録音では再開できません。録音を止めて、マイクの接続を確認してください。"
                       : "この録音では再開できません。録音を止めて、録音するアプリを確認してください。")
        } else if isFailed(other), health == .live {
            SettingsStatus(text: "\(label)の音声は録音を続けています", showsDot: true)
        } else if health != .live {
            Text(health.label).kikimimiText(.small)
                .foregroundStyle(health.isProblem ? KikimimiColor.warning : KikimimiColor.secondary)
        }
    }
    private var hasFailure: Bool { isFailed(recording.health.me) || isFailed(recording.health.remote) }
    private func isFailed(_ health: TrackHealth) -> Bool { if case .failed = health { true } else { false } }
}
