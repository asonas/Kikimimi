import AppKit
import SwiftUI
import RecorderCore

/// A small window to keep beside the call: whether each side is heard, what is being said, and a place to write notes.
struct MiniRecorderView: View {
    let env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var meta: SessionMeta?
    @State private var summaryOpen = true

    var body: some View {
        Group {
            if case .recording(let recording) = env.recorder.phase {
                VStack(alignment: .leading, spacing: 12) {
                    header(recording)
                    HStack(spacing: 8) {
                        ForEach([Track.remote, .me], id: \.self) { track in
                            InputGlow(track: track, sample: env.recorder.meterLevels?[track],
                                      health: recording.health[track])
                        }
                    }
                    ForEach([Track.remote, .me], id: \.self) { track in
                        let health = recording.health[track]
                        if health.isProblem {
                            Text("\(track == .me ? "自分" : "相手")の音声　\(health.label)")
                                .kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
                        }
                    }
                    // The points are what is read back during the call, so they take the larger share as the window grows
                    GeometryReader { geometry in
                        VStack(alignment: .leading, spacing: 12) {
                            if env.liveSummary.state != .off {
                                LiveSummaryCard(summary: env.liveSummary, open: $summaryOpen)
                                    .frame(height: summaryShowsPoints ? Self.pointsHeight(sharing: geometry.size.height - 12) : nil)
                            } else {
                                LiveSummaryOff(env: env)
                            }
                            MiniTimeline(env: env, ref: recording.ref, startedAt: recording.startedAt, meta: meta)
                                .frame(maxHeight: .infinity)
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                    }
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
        HStack(spacing: 6) {
            StatusIndicator(text: "録音中", tone: .recording)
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
            Button { Task { await env.recorder.stop() } } label: {
                ViewThatFits(in: .horizontal) {
                    Text("録音を停止").fixedSize()
                    Text("停止").fixedSize()
                }
            }
            .buttonStyle(KikimimiButtonStyle.danger).accessibilityLabel("録音を停止")
        }
    }

    /// The transcript keeps 40% of the shared height up to `transcriptCap`; the points take the rest.
    private static let transcriptCap: CGFloat = 240
    private static func pointsHeight(sharing height: CGFloat) -> CGFloat {
        max(0, height - min(height * 0.4, transcriptCap))
    }
    private var summaryShowsPoints: Bool {
        env.liveSummary.state != .off && summaryOpen && env.liveSummary.markdown != nil
    }
    private var isIdle: Bool { if case .idle = env.recorder.phase { true } else { false } }
}

/// In place of the summary while it is not running, so it is clear why there is none and where to set it.
private struct LiveSummaryOff: View {
    let env: AppEnvironment

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("ここまでの要点").kikimimiText(.label)
                // The summary starts with a recording; settings made now apply from the next one
                Text(env.liveSummaryBlocker.map { "\($0.reason)。次の録音から反映します。" }
                     ?? "この録音では要約していません。次の録音から要約します。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if env.liveSummaryBlocker != nil { settingsButton }
        }
        .padding(12)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }

    private var settingsButton: some View {
            Button("設定を開く") {
                // Keeps the mini window open beside the call
                env.navigation.showSettings(env.liveSummaryBlocker?.pane ?? .summary)
                AppDelegate.showMainWindow?()
            }
            .buttonStyle(KikimimiButtonStyle.text)
    }
}

/// The points of the conversation so far. Folds away to give the conversation the room.
private struct LiveSummaryCard: View {
    let summary: LiveSummary
    @Binding var open: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                    Text("ここまでの要点").kikimimiText(.label)
                    Spacer(minLength: 0)
                    status
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "ここまでの要点を閉じる" : "ここまでの要点を開く")
            if open {
                if let earlier = summary.earlier { EarlierMeetingNote(meeting: earlier) }
                if let markdown = summary.markdown {
                    ScrollView { points(markdown).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                        .frame(maxHeight: .infinity)
                } else if notice == nil {
                    Text("発言がたまると、ここに要点をまとめます").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
                if let notice {
                    Text(notice).kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
                }
            }
        }
        .padding(12)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }

    private var notice: String? {
        switch summary.state {
        case .interrupted(let reason): "その場の要約を一時停止しています。つながると自動で再開します。録音と文字起こしは続いています。（\(reason)）"
        case .failed(let reason): "その場の要約を止めました。録音と文字起こしは続いています。（\(reason)）"
        default: nil
        }
    }

    @ViewBuilder private var status: some View {
        if summary.state == .updating {
            Text("更新しています").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        } else if let updatedAt = summary.updatedAt {
            Text(updatedAt, format: .dateTime.hour().minute()).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
    }

    // The prompt asks for "## " headings and "- " items only
    private func points(_ markdown: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(markdown.split(separator: "\n").enumerated()), id: \.offset) { _, raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") {
                    Text(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces))
                        .kikimimiText(.label).fontWeight(.semibold).foregroundStyle(KikimimiColor.secondary).padding(.top, 6)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("・")
                        Text((try? AttributedString(markdown: String(line.dropFirst(2)))) ?? AttributedString(String(line.dropFirst(2))))
                    }
                    .kikimimiText(.body)
                } else if !line.isEmpty {
                    Text(line).kikimimiText(.body)
                }
            }
        }
    }
}

/// Lights up in the speaker's colour while that side's input is heard. Not a meter: only whether there is sound.
private struct InputGlow: View {
    let track: Track
    let sample: MeterSample?
    let health: TrackHealth
    /// Below this the input counts as silence.
    private static let floor: Float = -50

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let level = intensity(now: ProcessInfo.processInfo.systemUptime, tick: context.date)
            HStack(spacing: 6) {
                Circle().fill(health.isProblem ? KikimimiColor.warning : KikimimiColor.speaker(track).opacity(0.35 + 0.65 * level))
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
        .accessibilityValue(health.isProblem || !heard ? health.label : "音声あり")
        .onChange(of: health) { _, value in
            guard value.isProblem, NSWorkspace.shared.isVoiceOverEnabled else { return }
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: "\(track == .me ? "自分" : "相手")の音声、\(value.label)",
                                            .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
    }

    private var heard: Bool { intensity(now: ProcessInfo.processInfo.systemUptime, tick: .now) > 0 }

    /// 0 for silence or a stale sample, rising to 1 at about -20 dBFS.
    private func intensity(now: TimeInterval, tick _: Date) -> Double {
        guard !health.isProblem, let sample, now - sample.at < 0.5, sample.dbFS > Self.floor else { return 0 }
        return Double(min(1, (sample.dbFS - Self.floor) / 30))
    }
}

/// What was said and noted, in time order, in one column. Always follows the newest entry.
private struct MiniTimeline: View {
    let env: AppEnvironment
    let ref: SessionRef
    let startedAt: Date
    let meta: SessionMeta?
    @State private var reveal = StreamingReveal()

    private enum Entry: Identifiable {
        case line(LiveLine, speaking: Bool)
        case note(SessionNote)
        var id: UUID { switch self { case .line(let line, _): line.id; case .note(let note): note.id } }
    }

    private var live: LiveTranscription { env.live }

    private var entries: [(seconds: Double, entry: Entry)] {
        let ours = live.session == ref
        let lines = (ours ? live.lines : []).map { (seconds(of: $0), Entry.line($0, speaking: false)) }
        let speaking = (ours ? [Track.remote, .me].compactMap { live.provisional[$0] } : [])
            .map { (seconds(of: $0), Entry.line($0, speaking: true)) }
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
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .textSelection(.enabled)
                }
                .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
                // Keeps the newest line in view when the window or the points above change the height
                .defaultScrollAnchor(.bottom)
                .onAppear { proxy.scrollTo(Self.end, anchor: .bottom) }
                // A line can land before a still-spoken one, so the count changes even when the last entry does not
                .onChange(of: "\(entries.count)" + (entries.last.map { "\($0.entry.id)\(text(of: $0.entry).count)" } ?? "")) { _, _ in
                    // An open editor stays where it is
                    guard live.editing == nil else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(Self.end, anchor: .bottom) }
                }
            }
        }
    }

    private static let end = "end"

    @ViewBuilder private var status: some View {
        switch live.state {
        case .off: StatusIndicator(text: "その場の文字起こしは使っていません", tone: .idle)
        case .loading: StatusIndicator(text: "文字起こしのモデルを読み込み中", tone: .progress)
        case .running where live.dropped > 0:
            StatusIndicator(text: "追いつかず一部の発言を省略", tone: .attention)
        case .failed(let reason):
            Notice(tone: .warning, title: "その場の文字起こしを止めました",
                   message: "録音は続いています。録音を止めた後の文字起こしは、いつも通り行います。（\(reason)）")
        case .running:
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
                LiveLineText(live: live, line: line, speaking: speaking, reveal: reveal)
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
