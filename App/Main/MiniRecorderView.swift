import AppKit
import SwiftUI
import RecorderCore
import RecorderSummary

/// A small window to keep beside the call: whether each side is heard, what is being said, and a place to write notes.
/// The chat opens as a column on its right and widens the window by its width.
struct MiniRecorderView: View {
    let env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var meta: SessionMeta?
    @State private var summaryOpen = true
    /// Kept between recordings, like the window's size.
    @AppStorage("miniRecorder.chatOpen") private var chatOpen = false
    /// Where `claude` is. Looked up when the window opens and when the app comes to the front, so one installed during a
    /// call is found without searching the disk each time the meters redraw the window.
    @State private var claude: URL?
    /// The window's width once the chat button's change is laid out.
    @State private var chatWidthTarget: CGFloat?

    static let chatWidth: CGFloat = 420
    private static let minimumWidth: CGFloat = 360

    var body: some View {
        Group {
            if case .recording(let recording) = env.recorder.phase {
                HStack(spacing: 0) {
                    recordingColumn(recording)
                        .padding(16)
                        .frame(minWidth: Self.minimumWidth, idealWidth: 420, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    if chatShown {
                        MiniChat(env: env, recording: recording, meta: meta, state: columnState) { setChat(open: false) }
                            .frame(width: Self.chatWidth)
                    }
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
                // The chat keeps notes too, and the memo field that loads them may be hidden
                .task(id: recording.ref) { await env.sessionNotes.load(recording.ref, store: env.store) }
                .onChange(of: chatTakesInput, initial: true) { _, takes in carryDraft(of: recording.ref, toChat: takes) }
                // The recording is stopping: what was typed in the chat waits in the memo field's draft, as it would
                .onDisappear { carryDraft(of: recording.ref, toChat: false) }
            } else {
                Text("録音を保存しています").kikimimiText(.label)
                    .frame(minWidth: Self.minimumWidth, idealWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
            }
        }
        .frame(minHeight: 480, idealHeight: 680, maxHeight: .infinity)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
        .background(RecorderWindowCapture { env.recorderWindows.captureMini($0) }.frame(width: 0, height: 0))
        .task(id: isIdle) {
            // A window restored at launch has no recording to show.
            if isIdle { dismiss() }
        }
        .task {
            // A window that opens with the chat leaves the recording its width
            guard chatShown, let width = env.recorderWindows.miniWidth, width < 420 + Self.chatWidth else { return }
            env.recorderWindows.resizeMini(toWidth: 420 + Self.chatWidth)
        }
        .onChange(of: chatShown) { _, shown in
            // The button worked its width out before the change; a switch in the settings takes the column's width
            let width = env.recorderWindows.miniWidth
            let target = chatWidthTarget ?? width.map {
                shown ? max($0, 420 + Self.chatWidth) : max(Self.minimumWidth, $0 - Self.chatWidth)
            }
            chatWidthTarget = nil
            if let target { env.recorderWindows.resizeMini(toWidth: target) }
        }
        .onAppear { claude = ClaudeCodeLocator.find() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            claude = ClaudeCodeLocator.find()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow { env.recorderWindows.miniClosed(window) }
        }
    }

    private func recordingColumn(_ recording: RecordingPhase.Recording) -> some View {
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
            // One input at a time: while the chat takes memos and URLs, this field steps aside
            if !chatTakesInput { SessionNoteField(env: env, ref: recording.ref) }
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
            if availability != .off {
                Button { setChat(open: !chatOpen) } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("チャット").fixedSize()
                        Image(systemName: "bubble.left.and.text.bubble.right")
                    }
                }
                .buttonStyle(KikimimiButtonStyle.text)
                .help(chatOpen ? "チャットを閉じる" : "チャットを開く")
                .accessibilityLabel("チャット").accessibilityValue(chatOpen ? "開いています" : "閉じています")
            }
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
        env.liveSummary.state != .off && summaryOpen && env.liveSummary.graph != nil
    }
    private var isIdle: Bool { if case .idle = env.recorder.phase { true } else { false } }

    private var availability: LiveChatAvailability { env.liveChatAvailability(claude: claude) }
    private var chatShown: Bool { chatOpen && availability != .off }
    /// The chat answers, so the one input is the chat's. Before consent, or without `claude`, the memo field stays.
    private var chatTakesInput: Bool { if chatShown, case .ready = availability { true } else { false } }
    private var columnState: LiveChatColumnState {
        switch availability {
        case .off, .ready: .ready
        case .needsConsent: .needsConsent(sends: SendContents.liveChatPhrase(env.settings.settings))
        case .missingClaude: .unavailable(reason: "claudeコマンドが見つかりません", action: "設定を開く")
        }
    }

    /// Widths, not changes: opening adds the column to the window as it is, closing takes it away again.
    private func setChat(open: Bool) {
        guard open != chatOpen else { return }
        chatWidthTarget = env.recorderWindows.miniWidth.map { width in
            open ? max(width, 420) + Self.chatWidth : max(Self.minimumWidth, width - Self.chatWidth)
        }
        chatOpen = open
    }

    /// What was typed goes with the input that is shown. Into the chat only when it is empty; back to the memo field
    /// after what it holds, since the memo field may be showing in the main window meanwhile.
    private func carryDraft(of ref: SessionRef, toChat: Bool) {
        let notes = env.sessionNotes, chat = env.liveChat
        if toChat {
            guard chat.ref == ref, chat.draft.isEmpty, let text = notes.drafts[ref], !text.isEmpty else { return }
            chat.draft = text
            notes.drafts[ref] = nil
        } else {
            guard chat.ref == ref, !chat.draft.isEmpty else { return }
            notes.drafts[ref] = SessionNotes.joined(notes.drafts[ref], chat.draft)
            chat.draft = ""
        }
    }
}

/// The chat column for this recording, drawn by `LiveChatColumn` from the app's `LiveChat`.
private struct MiniChat: View {
    let env: AppEnvironment
    let recording: RecordingPhase.Recording
    let meta: SessionMeta?
    let state: LiveChatColumnState
    let close: () -> Void

    var body: some View {
        let chat = env.liveChat, ref = recording.ref, startedAt = recording.startedAt, meta = meta
        LiveChatColumn(
            // No model: Claude Code keeps the one it started with, which a change in the settings does not touch. Each
            // answer names the model that wrote it.
            state: state, subtitle: "Claude Code",
            turns: chat.ref == ref ? chat.turns : [],
            seconds: { LiveChatSnapshot(startedAt: startedAt, meta: meta).seconds(of: $0) },
            draft: Binding(get: { chat.draft }, set: { chat.draft = $0 }),
            send: { chat.send() }, stop: { chat.stop() }, close: close,
            consent: { env.settings.settings.liveChatConsent = true },
            openSettings: {
                // Keeps this window open beside the call
                env.navigation.showSettings(.summary)
                AppDelegate.showMainWindow?()
            },
            openHerdr: Self.openHerdr
        ) {
            NoteProblems(env: env, ref: ref)
        }
    }

    private static func openHerdr() async -> Bool {
        guard let hc = HerdrLocator.find(), let window = HerdrLocator.findWindow(),
              await HerdrCLI(executable: hc, window: window).focusPendingChat(), !Task.isCancelled,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.herdr.app").first
        else { return false }
        return app.isActive || app.activate(options: [])
    }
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

/// The conversation so far, as points or as the 論点マップ. Folds away to give the conversation the room.
private struct LiveSummaryCard: View {
    let summary: LiveSummary
    @Binding var open: Bool
    @AppStorage("liveSummary.view") private var display = LiveSummaryDisplay.outline
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                    Text("ここまでの要点").kikimimiText(.label)
                    Spacer(minLength: 0)
                    LiveSummaryStatus(state: summary.state, updatedAt: summary.updatedAt)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "ここまでの要点を閉じる" : "ここまでの要点を開く")
            if open {
                if let earlier = summary.earlier { EarlierMeetingNote(meeting: earlier) }
                if let graph = summary.graph {
                    LiveSummaryContent(graph: graph, display: $display) { openWindow(id: "live-issue-map") }
                        .frame(maxHeight: .infinity)
                } else if LiveSummaryNotice.text(summary.state) == nil {
                    Text("発言がたまると、ここに要点をまとめます").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
                LiveSummaryNotice(state: summary.state)
            }
        }
        .padding(12)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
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
