import AppKit
import SwiftUI
import RecorderCore

struct MenuView: View {
    let env: AppEnvironment
    @State private var promptError: String?
    @State private var starting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Kikimimi").font(.headline)
                Spacer(minLength: 0)
                backgroundStatus
            }
            switch env.recorder.phase {
            case .idle:
                if let promptError {
                    Text(promptError).font(.callout).foregroundStyle(KikimimiColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !env.recordingPrompts.isEmpty {
                    EventPromptView(env: env, events: env.recordingPrompts, start: start)
                        .disabled(starting)
                    Divider()
                }
                if !env.readiness.readiness.canRecord, env.recordingPrompts.isEmpty {
                    Text(env.readiness.readiness.setupMessage).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if env.readiness.readiness.canRecord {
                    Button(env.recordingPrompts.isEmpty ? "新しい録音" : "予定なしで録音を準備") {
                        env.navigation.prepare()
                        AppDelegate.showMainWindow?()
                    }
                    .disabled(env.termination.requested || starting)
                } else if env.recordingPrompts.isEmpty {
                    Button("準備を続ける") {
                        env.navigation.showSetup()
                        AppDelegate.showMainWindow?()
                    }.disabled(env.termination.requested)
                }
                Button("ウィンドウを開く") { AppDelegate.showMainWindow?() }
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
            SettingsLink { Text("設定…") }
            Button("終了") { NSApp.terminate(nil) }
        }
        .padding()
        .frame(width: env.recordingPrompts.isEmpty ? 260 : 350)
        .onDisappear { promptError = nil }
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

    private func start(_ event: CalendarEvent, _ source: RemoteSource) {
        guard !starting, env.recordingPrompts.contains(event) else { return }
        starting = true
        promptError = nil
        Task {
            defer { starting = false }
            do {
                let title = env.navigation.recordingTitle(for: event)
                try await env.startRecording(title: title, source: source, event: event, fromPrompt: true)
            } catch is CancellationError {
                promptError = "予定が変わりました。録音は開始していません。"
            } catch StartError.remoteAppNotRunning(let name) {
                promptError = "\(name)が終了しました。相手の音声を選び直してください。"
            } catch StartError.insufficientDisk {
                promptError = "録音には5 GB以上の空き容量が必要です。"
            } catch {
                promptError = "録音を開始できませんでした。音声の設定を確認してください。"
            }
        }
    }
}

/// Keep event names inside the menu, including when multiple calendars have meetings at the same time.
private struct EventPromptView: View {
    let env: AppEnvironment
    let events: [CalendarEvent]
    let start: (CalendarEvent, RemoteSource) -> Void
    @State private var selectedID: String?
    @State private var manualID: String?
    @State private var candidates: [RemoteSource] = []
    @State private var failed = false

    var body: some View {
        if let event = events.first(where: { $0.id == selectedID }) ?? events.first {
            VStack(alignment: .leading, spacing: 12) {
                Label("録音しますか？", systemImage: "calendar").font(.headline)
                VStack(alignment: .leading, spacing: 4) {
                    if events.count > 1 {
                        Picker("予定", selection: Binding(get: { event.id }, set: { selectedID = $0 })) {
                            ForEach(events) { item in
                                Text("\(item.title)（\(item.calendarTitle)）").tag(item.id)
                            }
                        }.labelsHidden()
                    } else {
                        Text(event.title).font(.title3.weight(.semibold)).lineLimit(2).help(event.title)
                    }
                    Text("\(SessionDate.upcoming(start: event.start, end: event.end))  /  \(event.calendarTitle)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                let title = env.navigation.recordingTitle(for: event)
                if title != event.title {
                    Text(title.isEmpty ? "録音名には開始日時を使います。" : "録音名　\(title)")
                        .font(.callout).lineLimit(2)
                }
                if env.readiness.readiness.canRecord {
                    sourceControls(event)
                } else {
                    Text(env.readiness.readiness.setupMessage).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("今回はしない") { env.calendar.dismissPrompt(event) }
                        .buttonStyle(KikimimiButtonStyle.secondary)
                    Spacer()
                    if env.readiness.readiness.canRecord {
                        let source = selectedSource(event)
                        Button("録音を開始") {
                            if let source { start(event, source) }
                        }
                        .buttonStyle(KikimimiButtonStyle.primary)
                        .disabled(source == nil)
                    } else {
                        Button("録音を準備") { prepare(event) }
                            .buttonStyle(KikimimiButtonStyle.primary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: event.id) { _, _ in manualID = nil }
            .task {
                await env.readiness.refresh()
                while !Task.isCancelled {
                    do {
                        candidates = try await env.remoteCandidates()
                        failed = false
                    } catch {
                        candidates = []
                        failed = true
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private func sourceID(_ event: CalendarEvent) -> String? {
        manualID ?? (env.navigation.isPreparing(event) ? env.navigation.preparationSource : nil)
    }

    private func selectedSource(_ event: CalendarEvent) -> RemoteSource? {
        RemoteSource.selected(for: event, from: candidates, saved: env.settings.settings.remote, manualID: sourceID(event))
    }

    private func sourceControls(_ event: CalendarEvent) -> some View {
        let source = selectedSource(event)
        return VStack(alignment: .leading, spacing: 6) {
            if case .use(let device, _) = env.readiness.readiness.micDevice {
                Label(device.name, systemImage: "mic").font(.callout).lineLimit(1).help(device.name)
            }
            Picker("相手の音声", selection: Binding(get: { source?.selectionID ?? "" }, set: { manualID = $0 })) {
                Text("選択してください").tag("").disabled(true)
                ForEach(candidates, id: \.selectionID) { Text($0.label).tag($0.selectionID) }
            }
            if failed {
                Text("アプリを取得できません。再試行しています。").font(.callout)
            } else if source == .allSystemAudio {
                Text("通知など、他のアプリの音も録音されます。").font(.callout).foregroundStyle(KikimimiColor.warning)
            } else if source == nil {
                if sourceID(event) != nil {
                    Text("選んだアプリが終了しました。").font(.callout)
                } else if let app = EventRemoteApp.expected(for: event.meetingURL) {
                    Text("\(app.rawValue)を起動するか、参加するブラウザを選んでください。").font(.callout)
                }
            }
            Button("音声を確認・変更") { prepare(event) }.buttonStyle(.link)
        }
    }

    private func prepare(_ event: CalendarEvent) {
        let source = sourceID(event)
        env.navigation.prepare(event: event)
        env.navigation.preparationSource = source
        AppDelegate.showMainWindow?()
    }
}
