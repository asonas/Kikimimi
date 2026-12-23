import SwiftUI
import RecorderCore

struct RecordingSessionView: View {
    let env: AppEnvironment
    let recording: RecordingPhase.Recording
    let meta: SessionMeta?
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                StatusIndicator(text: "録音中", tone: .recording)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(KikimimiColor.dangerBg, in: Capsule())
                TimelineView(.periodic(from: recording.startedAt, by: 1)) { context in
                    let elapsed = RecordingElapsed.string(startedAt: recording.startedAt, now: context.date)
                    Text(elapsed)
                        .font(.system(size: 32, weight: .medium).monospacedDigit())
                        .lineLimit(1).fixedSize().accessibilityLabel("経過時間").accessibilityValue(elapsed)
                }
                Spacer()
                Button { env.recorderWindows.showMini() } label: {
                    Label("小さく表示", systemImage: "pip.enter")
                }.buttonStyle(AgendaButtonStyle())
            }
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) { meter(.me); meter(.remote) }
                        .frame(minWidth: 650)
                    VStack(spacing: 12) { meter(.me); meter(.remote) }
                }
                trackStatus(.me)
                trackStatus(.remote)
            }
            LiveTranscriptPane(live: env.live, meta: meta, health: recording.health, offReason: env.settings.settings.liveModel == .off
                ? "録音中のモデルが「使わない」になっています。" : "録音を始めた時、モデルの準備ができていませんでした。")
            VStack(alignment: .leading, spacing: 12) {
                SessionNoteField(env: env, ref: recording.ref)
                RecordingNotesList(env: env, ref: recording.ref, startedAt: recording.startedAt,
                                   meta: meta, maxHeight: 180)
                if !hasFailure {
                    Text("ウィンドウを閉じても録音は続きます。")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
        }
    }

    private func meter(_ track: Track) -> some View {
        let label = track == .me ? "自分" : "相手"
        let source = meta?.tracks[track]?.source
        let name = if case let .mic(_, device, _, 1) = source {
            device
        } else {
            source?.displayName ?? (track == .me ? "マイク" : "音声アプリ")
        }
        return LiveLevelMeter(channel: "\(label)  ·  \(name)", sample: env.recorder.meterLevels?[track],
                              failed: isFailed(recording.health[track]))
    }

    @ViewBuilder private func trackStatus(_ track: Track) -> some View {
        let health = recording.health[track]
        let other = recording.health[track == .me ? .remote : .me]
        let label = track == .me ? "自分" : "相手"
        if isFailed(health) {
            Notice(tone: .warning, title: "\(label)の音声が途切れました",
                   message: (track == .me
                       ? "この録音では再開できません。録音を止めて、マイクの接続を確認してください。"
                       : "この録音では再開できません。録音を止めて、録音するアプリを確認してください。")
                       + (health.failureReason.map { "（理由: \($0)）" } ?? ""))
        } else if health == .reconnecting {
            Notice(tone: .warning, title: "\(label)の音声が届いていません",
                   message: "マイクに接続し直しています。つながると、録音を自動で再開します。続く時は、マイクの接続を確認してください。")
        } else if isFailed(other), health == .live {
            StatusIndicator(text: "\(label)の音声は録音を続けています", tone: .ready)
        } else if health != .live {
            StatusIndicator(text: health.label, tone: health.isProblem ? .attention : .idle, subject: "\(label)の音声")
        }
    }
    private var hasFailure: Bool { isFailed(recording.health.me) || isFailed(recording.health.remote) }
    private func isFailed(_ health: TrackHealth) -> Bool { if case .failed = health { true } else { false } }
}
