import AppKit
import SwiftUI
import RecorderCore

struct PrepareRecordingView: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.scenePhase) private var scenePhase
    @State private var title: String
    @State private var candidates: [RemoteSource] = []
    @State private var selection = ""
    @State private var devices: [InputDeviceInfo] = []
    @State private var level: MeterSample?
    @State private var previewing = false
    @State private var previewFailed = false
    @State private var error: String?
    @State private var previewError: String?
    @State private var visible = false
    @State private var starting = false
    @State private var previewTask: Task<Void, Never>?

    init(env: AppEnvironment, event: CalendarEvent?) {
        self.env = env; self.event = event
        _title = State(initialValue: event?.title ?? "")
    }

    var body: some View {
        MainPage {
            if env.readiness.readiness.screen == .grantedNeedsRelaunch { PermissionRelaunchNotice(env: env) }
            VStack(alignment: .leading, spacing: 4) {
                Text("録音の準備").kikimimiText(.title)
                if let event {
                    Text("\(SessionDate.upcoming(start: event.start, end: event.end).replacingOccurrences(of: "  ", with: " "))  /  \(event.calendarTitle)")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("録音名").kikimimiText(.label)
                TextField("空欄なら開始の日時（\(FolderNamer.untitled(startedAt: Date(), timeZone: .current))）", text: $title)
                    .labelsHidden().kikimimiField().disabled(starting)
                    .accessibilityLabel("録音名")
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 16) {
                Text("録音する音声").kikimimiText(.heading)
                // Side by side only where each card keeps room for the meter's scale.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 24) { microphoneCard; remoteCard }.frame(minWidth: 640)
                    VStack(alignment: .leading, spacing: 16) { microphoneCard; remoteCard }
                }
                HStack(spacing: 12) {
                    StatusIndicator(text: env.readiness.readiness.mic == .authorized ? "マイクの許可済み" : "マイクの許可が必要です",
                                    tone: env.readiness.readiness.mic == .authorized ? .ready : .attention)
                    Text("・").foregroundStyle(KikimimiColor.secondary)
                    StatusIndicator(text: env.readiness.readiness.screen == .ready ? "画面収録の許可済み" : "画面収録の準備が必要です",
                                    tone: env.readiness.readiness.screen == .ready ? .ready : .attention)
                }
            }
            if !env.readiness.readiness.canRecord {
                Notice(tone: .warning, title: "録音の準備が終わっていません",
                       action: .init(label: "設定を開く", perform: showRecordingSettings))
            }
            if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            HStack(spacing: 16) {
                Spacer()
                Button("キャンセル") { env.navigation.cancelPrepare() }.buttonStyle(KikimimiButtonStyle.secondary).disabled(starting)
                Button(starting ? "録音を準備しています" : "録音を開始", action: start)
                    .buttonStyle(KikimimiButtonStyle.primary).keyboardShortcut(.defaultAction).disabled(startDisabled)
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; previewTask?.cancel() }
        .task {
            await env.launched.value
            do {
                candidates = try await env.remoteCandidates()
                guard !Task.isCancelled else { return }
                selection = EventRemoteApp.select(meetingURL: event?.meetingURL, candidateBundleIDs: candidates.map(\.selectionID),
                                                  savedID: env.settings.settings.remote?.selectionID) ?? ""
            } catch { if !Task.isCancelled { self.error = "音声アプリを取得できませんでした: \(error.localizedDescription)" } }
            while !Task.isCancelled {
                do { devices = try env.inputDevices() }
                catch { previewError = "入力デバイスを取得できませんでした: \(error.localizedDescription)" }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .task(id: previewKey) {
            let task = Task { await preview() }
            previewTask = task
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await env.readiness.refresh() } }
        }
    }

    private var microphoneCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自分").kikimimiText(.heading)
            VStack(alignment: .leading, spacing: 8) {
                Text("マイク").kikimimiText(.label)
                MicrophoneDevicePicker(env: env, devices: devices, changed: { previewError = nil }).kikimimiField()
                if let device = selectedDevice,
                   device.inputChannels > 1 || (env.settings.settings.mic?.channel ?? 0) > device.inputChannels {
                    MicrophoneChannelPicker(env: env, device: device, changed: { previewError = nil }).kikimimiField()
                }
            }
            .disabled(starting)
            LiveLevelMeter(channel: "マイクの入力", sample: level, expectedLive: previewing, failed: previewFailed)
            if let previewError { Text(previewError).kikimimiText(.small).foregroundStyle(KikimimiColor.warning) }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }
    private var remoteCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("相手").kikimimiText(.heading)
            VStack(alignment: .leading, spacing: 8) {
                Text("音声を録音するアプリ").kikimimiText(.label)
                Picker("音声を録音するアプリ", selection: $selection) {
                    Text("選択してください").tag("")
                    ForEach(candidates, id: \.selectionID) { source in Text(source.label).tag(source.selectionID) }
                }
                .pickerStyle(.menu).labelsHidden().kikimimiField().disabled(starting)
            }
            if selectedSource == .allSystemAudio {
                Text("通知など、他のアプリの音も録音されます").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
            }
            Text("相手の入力確認は録音開始後に行います。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }
    private var selectedDevice: InputDeviceInfo? {
        devices.first { $0.uid == env.settings.settings.mic?.deviceUID }
    }
    private var selectedSource: RemoteSource? { candidates.first { $0.selectionID == selection } }
    private var startDisabled: Bool {
        starting || selectedSource == nil ||
            !env.readiness.readiness.canRecord || env.recorder.phase.isCapturing || env.termination.requested
    }
    private var previewKey: String {
        let mic = env.settings.settings.mic
        let device = devices.first { $0.uid == mic?.deviceUID }
        return "\(visible)/\(scenePhase)/\(starting)/\(env.recorder.phase.isCapturing)/\(env.readiness.readiness.mic)/\(mic?.deviceUID ?? "")/\(mic?.channel ?? 0)/\(device?.inputChannels ?? 0)"
    }
    private func preview() async {
        level = nil
        previewFailed = false
        previewing = false
        guard visible, scenePhase == .active, !starting, !env.recorder.phase.isCapturing,
              env.readiness.readiness.mic == .authorized, let choice = env.settings.settings.mic,
              let device = devices.first(where: { $0.uid == choice.deviceUID }) else { return }
        previewError = nil
        previewing = true
        // A cancelled preview ends after its successor started; only the current one may clear this
        defer { if !Task.isCancelled { previewing = false } }
        do {
            let values = try await env.microphoneLevels(device: device, channel: choice.channel)
            for try await value in values {
                guard !Task.isCancelled else { break }
                level = value
            }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { previewFailed = true; previewError = "入力の確認に失敗しました: \(error.localizedDescription)" }
        }
    }
    private func showRecordingSettings() {
        UserDefaults.standard.set(SettingsPane.recording.rawValue, forKey: "settings.selectedPane")
        openSettings()
    }
    private func start() {
        guard !startDisabled, let source = selectedSource else { return }
        let task = previewTask
        starting = true; error = nil
        task?.cancel()
        Task {
            await task?.value
            defer { starting = false }
            let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if env.settings.settings.liveSummary, env.settings.settings.summaryProvider == .chatGPT { await env.chatGPT.refresh() }
            do {
                try await env.recorder.start(.init(title: label,
                                                   remote: source, event: event.map(SessionEvent.init)))
                env.settings.settings.remote = source
                if !AppDelegate.isHeadless, case .recording(let recording) = env.recorder.phase {
                    env.navigation.showSession(recording.ref)
                    env.recorderWindows.showMini()
                }
                // MainWindowView observes the new ref and replaces the prepare route after listing refresh.
            } catch { self.error = "録音を開始できませんでした: \(error)" }
        }
    }
}

private extension RemoteSource {
    var selectionID: String {
        switch self { case .app(let id, _): id; case .allSystemAudio: "all-system-audio" }
    }
    var label: String {
        switch self { case .app(_, let name): name; case .allSystemAudio: "全システム音" }
    }
}
