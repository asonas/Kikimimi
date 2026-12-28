import SwiftUI
import RecorderCore

struct PrepareRecordingView: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @State private var inputsVisible = false
    @State private var checking = false

    var body: some View {
        ScrollViewReader { proxy in
            preparation(proxy)
        }
    }

    private func preparation(_ proxy: ScrollViewProxy) -> some View {
        let draft = env.inputs.draft(for: event)
        let readiness = draft.readiness(in: env)
        return MainPage(spacing: event == nil ? 10 : 8) {
            if let event {
                EventDetailView(event: event)
                AgendaDivider()
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("録音の準備").font(.system(size: 23, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text("予定なしの録音です。録音名が空欄の場合は開始日時を使います。")
                        .font(.system(size: 13)).foregroundStyle(KikimimiColor.agendaSecondary)
                }
            }
            if readiness.screen == .grantedNeedsRelaunch { PermissionRelaunchNotice(env: env) }
            VStack(alignment: .leading, spacing: event == nil ? 11 : 8) {
                if event != nil {
                    AgendaFlow(spacing: 8, trailingLast: true) {
                        Text("録音の準備").kikimimiText(.heading).accessibilityAddTraits(.isHeader)
                        previewButton(readiness)
                    }
                }
                RecordingInputControls(env: env, event: event, draft: draft)
                    .id("recording-inputs")
                    .onScrollVisibilityChange(threshold: 0.85) { inputsVisible = $0 }
                if event == nil {
                    AgendaFlow(spacing: 8) {
                        previewButton(readiness)
                        Text("相手の音声は録音開始後に確認できます。")
                            .kikimimiText(.small).foregroundStyle(KikimimiColor.agendaSecondary)
                    }
                }
                if checking && enabled {
                    MicrophonePreview(env: env, microphone: readiness.micDevice)
                }
                permissions(readiness)
                if !readiness.canRecord {
                    Notice(tone: .warning, title: readiness.setupMessage,
                           action: .init(label: "設定を開く") { openSettings(.recording) })
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                AgendaDivider().opacity(event == nil || !inputsVisible ? 1 : 0)
                if let error = draft.error {
                    Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
                }
                AgendaFlow(spacing: 8, trailingLast: true) {
                    if !inputsVisible, event != nil {
                        Button {
                            proxy.scrollTo("recording-inputs", anchor: .center)
                        } label: {
                            AgendaFlow(spacing: 6) {
                                Label(draft.mic(in: env)?.deviceName ?? "マイクを選択", systemImage: "mic")
                                Label(draft.source(for: event, in: env)?.label ?? "相手の音声を選択", systemImage: "display")
                                Text("変更").underline()
                            }
                        }.buttonStyle(.plain)
                    } else if let event {
                        Text(event.meetingURL == nil ? "この予定に録音を保存します。" : "この予定に録音を保存します。会議に参加しても録音は始まりません。")
                            .foregroundStyle(KikimimiColor.agendaSecondary)
                    } else {
                        Button("キャンセル") {
                            checking = false
                            env.cancelPreparation()
                        }.buttonStyle(AgendaButtonStyle(height: 34, fontSize: 14)).keyboardShortcut(.cancelAction)
                            .disabled(env.inputs.starting)
                    }
                    StartRecordingButton(env: env, event: event, origin: .main)
                }.font(.system(size: 12))
            }
            .frame(maxWidth: 992, alignment: .leading)
            .padding(.horizontal, 16).padding(.bottom, 12)
            .frame(maxWidth: .infinity).background(KikimimiColor.surface)
        }
        .onChange(of: active) { _, active in if !active { checking = false } }
        .onChange(of: enabled) { _, enabled in if !enabled { checking = false } }
        .onChange(of: env.recordingUnavailable) { _, busy in if busy { checking = false } }
        .onChange(of: readiness.micDevice) { _, _ in checking = false }
        .onChange(of: readiness.mic) { _, _ in checking = false }
        .onChange(of: draft.source(for: event, in: env)) { _, _ in checking = false }
        .onAppear { env.inputs.observe(env) }
        .onDisappear { checking = false; env.inputs.stopObserving() }
    }

    private func previewButton(_ readiness: Readiness) -> some View {
        let connected = if case .use = readiness.micDevice { true } else { false }
        return Button { checking.toggle() } label: {
            Label(checking ? "確認を終了" : "マイクの入力を確認", systemImage: "mic")
        }
        .buttonStyle(AgendaButtonStyle(height: event == nil ? 30 : 28, strongBorder: event == nil))
        .disabled(env.recordingUnavailable || readiness.mic != .authorized || !connected)
    }

    private func permissions(_ readiness: Readiness) -> some View {
        AgendaFlow(spacing: 12) {
            if readiness.mic == .authorized {
                StatusIndicator(text: "マイク：許可済み", tone: .ready)
            } else {
                HStack { Text("マイク"); MicrophonePermissionControl(env: env) }
            }
            if readiness.screen == .ready {
                StatusIndicator(text: "画面収録：許可済み", tone: .ready)
            } else {
                HStack { Text("画面収録"); ScreenPermissionControl(env: env) }
            }
        }.kikimimiText(.small)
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
        .buttonStyle(RecordButtonStyle(menu: origin == .menu, manual: event == nil && origin == .main))
        .disabled(env.recordingUnavailable || draft.source(for: event, in: env) == nil || !draft.readiness(in: env).canRecord)
    }
}

struct RecordingInputControls: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    let draft: RecordingPreparation
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : event == nil ? 11 : 8) {
            if !compact || event == nil || draft.title != nil {
                titleField
            }
            if compact {
                VStack(spacing: 8) {
                    sourceLine("自分") { microphone }
                    sourceLine("相手") { remote }
                }.buttonStyle(.borderless).tint(AgendaMenuColor.ink).font(.system(size: 13))
            } else {
                AgendaColumns(minimumWidth: 480) { micCard; remoteCard }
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

    private var titleField: some View {
        let inline = compact || event != nil
        let border = compact ? AgendaMenuColor.titleBorder : KikimimiColor.agendaBorder
        let focus = compact ? AgendaMenuColor.accent : KikimimiColor.focus
        return VStack(alignment: .leading, spacing: 5) {
            if !inline { Text("録音名").font(.system(size: 14, weight: .bold)).accessibilityHidden(true) }
            HStack(spacing: compact ? 12 : 18) {
                if inline {
                    Text("録音名").kikimimiText(compact ? .small : .label)
                        .foregroundStyle(compact ? AgendaMenuColor.secondary : KikimimiColor.agendaSecondary)
                        .fixedSize().accessibilityHidden(true)
                }
                TextField("空欄なら開始日時", text: Binding(
                    get: { draft.title ?? event?.title ?? "" }, set: { draft.title = $0 }))
                    .labelsHidden().textFieldStyle(.plain).accessibilityLabel("録音名")
                    .font(.system(size: compact ? 14 : inline ? 15 : 16))
                    .focused($titleFocused)
                    .onAppear { if event == nil, enabled, !env.recordingUnavailable { titleFocused = true } }
            }
            .padding(.horizontal, compact ? 8 : 10)
            .frame(height: compact ? 36 : inline ? 37 : 36)
            .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(titleFocused ? focus : border, lineWidth: titleFocused ? 2 : 1)
            }
            .contentShape(Rectangle()).onTapGesture { titleFocused = true }
        }
    }

    private func sourceLine(_ label: String, @ViewBuilder picker: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(AgendaMenuColor.secondary).fixedSize()
            Spacer(minLength: 0)
            picker().lineLimit(1)
        }.frame(minHeight: 24)
    }

    private var micCard: some View {
        sourceCard("自分のマイク", icon: "mic") { microphone }
    }

    private var remoteCard: some View {
        sourceCard("相手の音声を録音するアプリ", icon: "display") { remote }
    }

    private func sourceCard(_ title: String, icon: String, @ViewBuilder picker: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if event == nil { Text(title).font(.system(size: 14, weight: .bold)) }
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16)).frame(width: 20)
                    .foregroundStyle(KikimimiColor.agendaSourceIcon).accessibilityHidden(true)
                picker().lineLimit(1).buttonStyle(.borderless).font(.system(size: 14, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10).padding(.vertical, 5).frame(minHeight: 35)
            .background(KikimimiColor.agendaSource, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.agendaSourceBorder) }
            .help(title)
        }
    }

    private var microphone: some View {
        VStack(alignment: compact ? .trailing : .leading, spacing: 6) {
            MicrophoneDevicePicker(env: env, devices: env.inputs.devices, preparation: draft) { draft.error = nil }
            if let mic = draft.mic(in: env), let device = env.inputs.devices.first(where: { $0.uid == mic.deviceUID }),
               device.inputChannels > 1 || (mic.channel ?? 0) > device.inputChannels {
                MicrophoneChannelPicker(env: env, device: device, preparation: draft) { draft.error = nil }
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
struct MicrophonePreview: View {
    let env: AppEnvironment
    let microphone: MicResolution
    var compact = false
    @Environment(\.appearsActive) private var active
    @State private var level: MeterSample?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LiveLevelMeter(channel: "マイクの入力", sample: level, failed: failure != nil, compact: compact)
                .task {
                    guard !Task.isCancelled else { return }
                    let previous = env.inputs.preview
                    previous?.cancel()
                    let task = Task {
                        await previous?.value
                        if !Task.isCancelled { await preview() }
                    }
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
              case let .use(device, channel) = microphone else {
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
