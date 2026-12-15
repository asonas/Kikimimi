import SwiftUI
import RecorderCore

struct RecordingSessionView: View {
    let env: AppEnvironment
    let recording: RecordingPhase.Recording
    let meta: SessionMeta?
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            // At the window's default width the detail column is too narrow for one row, and the time would wrap.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { elapsed; Spacer(minLength: 0); actions }
                VStack(alignment: .leading, spacing: 16) { elapsed; actions }
            }
            VStack(alignment: .leading, spacing: 16) {
                track(.me)
                track(.remote)
            }
            LiveTranscriptPane(live: env.live, meta: meta, offReason: env.settings.settings.liveModel == .off
                ? "録音中のモデルが「使わない」になっています。" : "録音を始めた時、モデルの準備ができていませんでした。")
            SessionNoteField(env: env, ref: recording.ref)
            RecordingNotesList(env: env, ref: recording.ref, startedAt: recording.startedAt,
                               meta: meta, maxHeight: 180)
            if recording.health.me == .live, recording.health.remote == .live {
                StatusIndicator(text: "両方の音声を受信しています", tone: .ready)
            }
            if !hasFailure {
                MainDivider()
                Text("ウィンドウを閉じても録音は続きます")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
    }
    private var elapsed: some View {
        HStack(spacing: 24) {
            StatusIndicator(text: "録音中", tone: .recording)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(RecordingElapsed.string(startedAt: recording.startedAt, now: context.date)).kikimimiText(.time)
                    .lineLimit(1).fixedSize()
            }
        }
    }
    private var actions: some View {
        HStack(spacing: 12) {
            Button("小さく表示") { env.recorderWindows.showMini() }.buttonStyle(KikimimiButtonStyle.secondary)
            Button("録音を停止") { Task { await env.recorder.stop() } }.buttonStyle(KikimimiButtonStyle.danger)
        }
        .fixedSize()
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
                   message: (track == .me
                       ? "この録音では再開できません。録音を止めて、マイクの接続を確認してください。"
                       : "この録音では再開できません。録音を止めて、録音するアプリを確認してください。")
                       + (health.failureReason.map { "（理由: \($0)）" } ?? ""))
        } else if isFailed(other), health == .live {
            StatusIndicator(text: "\(label)の音声は録音を続けています", tone: .ready)
        } else if health != .live {
            StatusIndicator(text: health.label, tone: health.isProblem ? .attention : .idle, subject: "\(label)の音声")
        }
    }
    private var hasFailure: Bool { isFailed(recording.health.me) || isFailed(recording.health.remote) }
    private func isFailed(_ health: TrackHealth) -> Bool { if case .failed = health { true } else { false } }
}
