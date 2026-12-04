import AppKit
import SwiftUI
import RecorderCore

/// A small window to keep beside the call: whether each side is heard, what is being said, and a place to write notes.
struct MiniRecorderView: View {
    let env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var meta: SessionMeta?

    var body: some View {
        Group {
            if case .recording(let recording) = env.recorder.phase {
                VStack(alignment: .leading, spacing: 12) {
                    header(recording)
                    HStack(spacing: 8) {
                        ForEach([Track.remote, .me], id: \.self) { track in
                            InputGlow(track: track, sample: env.recorder.meterLevels?[track],
                                      failed: isFailed(recording.health[track]))
                        }
                    }
                    ForEach([Track.remote, .me], id: \.self) { track in
                        if isFailed(recording.health[track]) {
                            Text("\(track == .me ? "自分" : "相手")の音声が途切れました")
                                .kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
                        }
                    }
                    MiniTimeline(env: env, ref: recording.ref, startedAt: recording.startedAt, meta: meta)
                        .frame(maxHeight: .infinity)
                    SessionNoteField(env: env, ref: recording.ref)
                }
                .task(id: recording.ref) {
                    meta = nil
                    while !Task.isCancelled {
                        let value = try? await env.store.meta(of: recording.ref)
                        guard !Task.isCancelled else { return }
                        if let value { meta = value }
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                }
            } else {
                Text("録音を保存しています").kikimimiText(.label)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 360, idealWidth: 420, maxWidth: .infinity, minHeight: 480, idealHeight: 680, maxHeight: .infinity)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
        .background(RecorderWindowCapture { env.recorderWindows.captureMini($0) }.frame(width: 0, height: 0))
        .task(id: isIdle) {
            // A window restored at launch has no recording to show.
            if isIdle { dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow { env.recorderWindows.miniClosed(window) }
        }
    }

    private func header(_ recording: RecordingPhase.Recording) -> some View {
        HStack(spacing: 8) {
            SettingsStatus(text: "録音中", ready: false, showsDot: true)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(RecordingElapsed.string(startedAt: recording.startedAt, now: context.date))
                    .kikimimiText(.heading).monospacedDigit()
            }
            Spacer(minLength: 0)
            Button {
                env.navigation.showSession(recording.ref)
                env.recorderWindows.expand()
            } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
            .buttonStyle(KikimimiButtonStyle.text)
            .help("録音画面を開く").accessibilityLabel("録音画面を開く")
            Button("録音を停止") { Task { await env.recorder.stop() } }
                .buttonStyle(KikimimiButtonStyle.danger)
        }
    }

    private var isIdle: Bool { if case .idle = env.recorder.phase { true } else { false } }
    private func isFailed(_ health: TrackHealth) -> Bool { if case .failed = health { true } else { false } }
}

/// Lights up in the speaker's colour while that side's input is heard. Not a meter: only whether there is sound.
private struct InputGlow: View {
    let track: Track
    let sample: MeterSample?
    let failed: Bool
    /// Below this the input counts as silence.
    private static let floor: Float = -50

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let level = intensity(now: ProcessInfo.processInfo.systemUptime, tick: context.date)
            HStack(spacing: 6) {
                Circle().fill(failed ? KikimimiColor.warning : KikimimiColor.speaker(track).opacity(0.35 + 0.65 * level))
                    .frame(width: 8, height: 8)
                Text(track == .me ? "自分" : "相手").kikimimiText(.small)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background {
                Capsule().fill(LinearGradient(colors: [KikimimiColor.speaker(track).opacity(0.45 * level),
                                                       KikimimiColor.speaker(track).opacity(0.08 * level)],
                                              startPoint: .leading, endPoint: .trailing))
            }
            .overlay { Capsule().strokeBorder(KikimimiColor.line) }
            .animation(.easeOut(duration: 0.25), value: level)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(track == .me ? "自分の音声" : "相手の音声")
        .accessibilityValue(failed ? "途切れました" : "")
    }

    /// 0 for silence or a stale sample, rising to 1 at about -20 dBFS.
    private func intensity(now: TimeInterval, tick _: Date) -> Double {
        guard !failed, let sample, now - sample.at < 0.5, sample.dbFS > Self.floor else { return 0 }
        return Double(min(1, (sample.dbFS - Self.floor) / 30))
    }
}

/// What was said and noted, in time order, in one column. Follows the newest entry while scrolled to the end.
private struct MiniTimeline: View {
    let env: AppEnvironment
    let ref: SessionRef
    let startedAt: Date
    let meta: SessionMeta?
    @State private var reveal = StreamingReveal()
    @State private var atEnd = true

    private enum Entry: Identifiable {
        case line(LiveLine, speaking: Bool)
        case note(SessionNote)
        var id: UUID { switch self { case .line(let line, _): line.id; case .note(let note): note.id } }
    }

    private var live: LiveTranscription { env.live }

    private var entries: [(seconds: Double, entry: Entry)] {
        let lines = live.lines.map { (seconds(of: $0), Entry.line($0, speaking: false)) }
        let speaking = [Track.remote, .me].compactMap { live.provisional[$0] }.map { (seconds(of: $0), Entry.line($0, speaking: true)) }
        let notes = (env.sessionNotes.entries[ref] ?? []).map { note in
            (meta.map { note.timelineSeconds(in: $0) } ?? max(0, note.at.timeIntervalSince(startedAt)), Entry.note(note))
        }
        return (lines + speaking + notes).sorted { $0.0 < $1.0 }.map { (seconds: $0.0, entry: $0.1) }
    }

    var body: some View {
        let entries = entries
        VStack(alignment: .leading, spacing: 8) {
            status
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if entries.isEmpty {
                            Text(live.state == .off ? "メモを入力すると、ここに時刻の順に並びます" : "話し始めると、ここに文字が出ます")
                                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        }
                        ForEach(entries, id: \.entry.id) { item in row(item.seconds, item.entry).id(item.entry.id) }
                        Color.clear.frame(height: 1).id(Self.end)
                            .onAppear { atEnd = true }.onDisappear { atEnd = false }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .textSelection(.enabled)
                }
                .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: entries.last.map { "\($0.entry.id)\(text(of: $0.entry).count)" }) { _, _ in
                    if atEnd { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(Self.end, anchor: .bottom) } }
                }
            }
        }
    }

    private static let end = "end"

    @ViewBuilder private var status: some View {
        switch live.state {
        case .loading:
            Text("文字起こしのモデルを読み込んでいます").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        case .running where live.dropped > 0:
            Text("追いつかないため、一部の発言を表示できませんでした").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
        case .failed(let reason):
            Notice(tone: .warning, title: "その場の文字起こしを止めました",
                   message: "録音は続いています。録音を止めた後の文字起こしは、いつも通り行います。（\(reason)）")
        case .running, .off:
            EmptyView()
        }
    }

    @ViewBuilder private func row(_ seconds: Double, _ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                switch entry {
                case .line(let line, _):
                    Text(line.track == .me ? "自分" : "相手").fontWeight(.semibold).foregroundStyle(KikimimiColor.speaker(line.track))
                case .note(let note):
                    if case .url = note.kind { Text("URL") } else { Text("メモ") }
                }
                Text(TranscriptTimestamp.format(seconds)).monospacedDigit()
            }
            .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            switch entry {
            case .line(let line, let speaking):
                StreamingText(id: line.id, text: line.text, reveal: reveal,
                              color: speaking ? KikimimiColor.secondary : KikimimiColor.ink)
                    .kikimimiText(.body)
            case .note(let note):
                switch note.kind {
                case .url(let url): Link(url.absoluteString, destination: url).kikimimiText(.body)
                case .memo(let text): Text(text).kikimimiText(.body)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func seconds(of line: LiveLine) -> Double { meta.map { line.timelineSeconds(in: $0) } ?? line.start }

    private func text(of entry: Entry) -> String {
        switch entry {
        case .line(let line, _): line.text
        case .note: ""
        }
    }
}
