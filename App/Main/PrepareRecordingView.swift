import SwiftUI
import RecorderCore

struct PrepareRecordingView: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    @Environment(\.openSettings) private var openSettings

    @State private var inputsVisible = false

    var body: some View {
        ScrollViewReader { proxy in
            preparation(proxy)
        }
    }

    private func preparation(_ proxy: ScrollViewProxy) -> some View {
        let draft = env.inputs.draft(for: event)
        let readiness = draft.readiness(in: env)
        return MainPage {
            if let event {
                EventDetailView(event: event)
                MainDivider()
            }
            if readiness.screen == .grantedNeedsRelaunch { PermissionRelaunchNotice(env: env) }
            VStack(alignment: .leading, spacing: 14) {
                Text("録音の準備").kikimimiText(event == nil ? .title : .heading)
                RecordingInputControls(env: env, event: event, draft: draft)
                    .id("recording-inputs")
                    .onScrollVisibilityChange(threshold: 0.85) { inputsVisible = $0 }
                HStack(spacing: 16) {
                    HStack { Text("マイク"); MicrophonePermissionControl(env: env) }
                    HStack { Text("画面収録"); ScreenPermissionControl(env: env) }
                }.kikimimiText(.small)
                if !readiness.canRecord {
                    Notice(tone: .warning, title: readiness.setupMessage,
                           action: .init(label: "設定を開く") { openSettings(.recording) })
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                MainDivider()
                HStack(spacing: 12) {
                    if let error = draft.error {
                        Text(error).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
                    } else if !inputsVisible, event != nil {
                        Button {
                            proxy.scrollTo("recording-inputs", anchor: .center)
                        } label: {
                            HStack(spacing: 10) {
                                Label(draft.mic(in: env)?.deviceName ?? "マイクを選択", systemImage: "mic")
                                Label(draft.source(for: event, in: env)?.label ?? "相手の音声を選択", systemImage: "display")
                                Text("変更").underline()
                            }.lineLimit(1)
                        }.buttonStyle(.plain)
                    } else if let event {
                        Text(event.meetingURL == nil ? "この予定に録音を保存します。" : "この予定に録音を保存します。会議に参加しても録音は始まりません。")
                    } else {
                        Button("キャンセル") {
                            env.inputs.clear(nil)
                            env.navigation.showList()
                        }.buttonStyle(KikimimiButtonStyle.secondary).keyboardShortcut(.cancelAction)
                            .disabled(env.inputs.starting)
                    }
                    Spacer(minLength: 0)
                    StartRecordingButton(env: env, event: event, origin: .main)
                }.kikimimiText(.small).padding(.horizontal, 40).padding(.bottom, 20)
            }.background(KikimimiColor.surface)
        }
        .onAppear { env.inputs.observe(env) }
        .onDisappear { env.inputs.stopObserving() }
    }
}

struct StartRecordingButton: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    let origin: AppEnvironment.RecordingOrigin
    var fromPrompt = false

    var body: some View {
        let draft = env.inputs.draft(for: event)
        Button {
            env.startRecording(event: event, origin: origin, fromPrompt: fromPrompt)
        } label: {
            Label(env.inputs.starting ? "準備中…" : "録音を開始", systemImage: "record.circle")
        }
        .buttonStyle(RecordButtonStyle(menu: origin == .menu))
        .disabled(env.recordingUnavailable || draft.source(for: event, in: env) == nil || !draft.readiness(in: env).canRecord)
    }
}

struct RecordingInputControls: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    let draft: RecordingPreparation
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            if !compact || event == nil || draft.title != nil {
                LabeledContent("録音名") {
                    TextField("空欄なら開始日時", text: Binding(
                        get: { draft.title ?? event?.title ?? "" }, set: { draft.title = $0 }))
                        .labelsHidden().textFieldStyle(.roundedBorder).accessibilityLabel("録音名")
                }
            }
            if compact {
                VStack(spacing: 8) {
                    sourceLine("自分") { microphone }
                    sourceLine("相手") { remote }
                }.buttonStyle(.borderless).tint(AgendaMenuColor.ink).font(.system(size: 13))
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) { micCard; remoteCard }.frame(minWidth: 640)
                    VStack(spacing: 12) { micCard; remoteCard }
                }
                MicrophonePreview(env: env, draft: draft)
            }
            if let message = warning {
                Text(message).font(.callout).foregroundStyle(KikimimiColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(env.recordingUnavailable)
        .controlSize(compact ? .regular : .large)
        .onChange(of: event) { previous, next in
            if previous?.id == next?.id { draft.error = "予定が更新されました。内容を確認してから開始してください。" }
        }
    }

    private func sourceLine(_ label: String, @ViewBuilder picker: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(AgendaMenuColor.secondary).fixedSize()
            Spacer(minLength: 0)
            picker().lineLimit(1)
        }.frame(minHeight: 29)
    }

    private var micCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("自分のマイク", systemImage: "mic").kikimimiText(.label)
            microphone
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(KikimimiColor.agendaPanel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var remoteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("相手の音声を録音するアプリ", systemImage: "display").kikimimiText(.label)
            remote
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(KikimimiColor.agendaPanel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var microphone: some View {
        VStack(alignment: compact ? .trailing : .leading, spacing: 6) {
            MicrophoneDevicePicker(env: env, devices: env.inputs.devices, preparation: draft)
            if let mic = draft.mic(in: env), let device = env.inputs.devices.first(where: { $0.uid == mic.deviceUID }),
               device.inputChannels > 1 || (mic.channel ?? 0) > device.inputChannels {
                MicrophoneChannelPicker(env: env, device: device, preparation: draft)
            }
        }
    }

    private var remote: some View {
        Picker("相手の音声", selection: Binding(get: { draft.source(for: event, in: env)?.selectionID ?? "" },
                                            set: { draft.sourceID = $0; draft.error = nil })) {
            Text("選択してください").tag("").disabled(true)
            ForEach(env.inputs.candidates, id: \.selectionID) { Text($0.label).tag($0.selectionID) }
        }.pickerStyle(.menu).labelsHidden()
    }

    private var warning: String? {
        if let error = env.inputs.devicesError ?? env.inputs.candidatesError { return error }
        let source = draft.source(for: event, in: env)
        if source == .allSystemAudio { return "通知など、他のアプリの音も録音されます。" }
        if source == nil, env.readiness.readiness.screen == .ready {
            if draft.sourceID != nil { return "選んだアプリが終了しました。別の入力元を選んでください。" }
            if let app = EventRemoteApp.expected(for: event?.meetingURL) {
                return "\(app.rawValue)を起動するか、参加するブラウザを選んでください。"
            }
            return "相手の音声を録音するアプリを選択してください。"
        }
        return nil
    }
}

/// Opening a calendar item must not open the microphone. The meter is an explicit, cancellable check.
private struct MicrophonePreview: View {
    let env: AppEnvironment
    let draft: RecordingPreparation
    @Environment(\.appearsActive) private var active
    @State private var requested = false
    @State private var level: MeterSample?
    @State private var failure: String?

    var body: some View {
        let readiness = draft.readiness(in: env)
        HStack {
            Button(requested ? "確認を終了" : "マイクの入力を確認") { requested.toggle() }
                .disabled(readiness.mic != .authorized || draft.mic(in: env) == nil)
            Text("相手の入力は録音開始後に確認できます。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
        .onChange(of: active) { _, value in if !value { requested = false } }
        .onChange(of: env.recordingUnavailable) { _, busy in if busy { requested = false } }
        .onChange(of: readiness.micDevice) { _, _ in requested = false }
        if requested {
            LiveLevelMeter(channel: "マイクの入力", sample: level, failed: failure != nil)
                .task {
                    let task = Task { await preview() }
                    env.inputs.preview = task
                    await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                }
            if let failure { Text(failure).foregroundStyle(KikimimiColor.warning) }
        }
    }

    private func preview() async {
        level = nil
        failure = nil
        guard active, !env.recordingUnavailable, env.readiness.readiness.mic == .authorized,
              case let .use(device, channel) = draft.readiness(in: env).micDevice else {
            failure = "マイクとアクセス許可を確認してください。"
            return
        }
        do {
            let values = try await env.microphoneLevels(device: device, channel: channel)
            for try await value in values {
                guard !Task.isCancelled else { break }
                level = value
            }
        } catch {
            if !Task.isCancelled { failure = "入力の確認に失敗しました。\(error.localizedDescription)" }
        }
    }
}
