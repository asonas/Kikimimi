import SwiftUI
import RecorderCore

struct TranscriptionPane: View {
    let env: AppEnvironment
    @Environment(\.openWindow) private var openWindow
    @State private var confirming: TranscriptionModel?
    @State private var removalFailure: String?
    private var capturing: Bool { env.recorder.phase.isCapturing }
    private var installBlocked: Bool { capturing || env.termination.requested }

    var body: some View {
        SettingsPage(description: "音声を外部に送らず、このMacで文字にします。") {
            liveSection
            afterSection
            voicesSection
            modelsSection
        }
    }

    // MARK: Roles

    private var voicesSection: some View {
        let enabled = env.settings.settings.separateVoices
        let status = env.voices.status
        return VStack(alignment: .leading, spacing: 12) {
            SettingsSection("話者", accessory: {
                HelpPopover(label: "話者の説明", lines: [
                    "録音を止めた後の文字起こしで、相手側の声に仮の名前を付けます。",
                    "このMacの中で処理し、音声を外部に送りません。",
                    "名前は録音ごとに付け直します。文字起こしの画面で直せます。",
                    "オンにする前の録音にも、「文字起こしをやり直す」と名前が付きます。",
                    "一つの区間に二人の発言が入ると、長く話した方の名前になります。Cohereは区間が長いため、録音後のモデルにはWhisperを勧めます。",
                    "モデル: SpeakerKit（Argmax）、pyannote、WeSpeaker、VBx。CC BY 4.0 などのライセンスです。詳しくは NOTICE をご覧ください。",
                ], action: .init(label: "NOTICE を開く") { openWindow.openLicense("NOTICE") })
            }) {
                SettingsRow("相手側の話者を分ける",
                            description: "相手の声を聞き分けて、「相手A」「相手B」の仮の名前を付けます。初めてオンにすると、モデル（約\(Int((Double(env.voices.size.downloadBytes) / 1_000_000).rounded()))MB）をダウンロードします。") {
                    VStack(alignment: .trailing, spacing: 6) {
                        Toggle("相手側の話者を分ける", isOn: Binding(get: { enabled }, set: { value in
                            guard !value || !installBlocked || status == .ready else { return }
                            env.settings.settings.separateVoices = value
                            if value, env.voices.status != .ready { installVoices() }
                        }))
                        .toggleStyle(.switch).labelsHidden()
                        .disabled(!enabled && installBlocked && status != .ready)
                        if enabled { voiceStatus(status) }
                        if installBlocked && status != .ready {
                            Text("録音中はダウンロードできません。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        }
                    }
                }
            }
            if enabled {
                switch status {
                case .notInstalled:
                    Notice(tone: .warning, title: "話者のモデルが未導入です",
                           message: "ダウンロードできるまで、話者を分けずに文字起こしします。",
                           action: .init(label: "ダウンロード", isEnabled: !installBlocked, perform: installVoices))
                case .failed(let reason):
                    Notice(tone: .danger, title: "ダウンロードできませんでした",
                           message: "ダウンロードできるまで、話者を分けずに文字起こしします。\n\(reason)",
                           action: .init(label: "再試行", isEnabled: !installBlocked, perform: installVoices))
                case .ready, .downloading, .optimizing: EmptyView()
                }
            }
        }
    }

    @ViewBuilder private func voiceStatus(_ status: ModelStatus) -> some View {
        switch status {
        case .ready: StatusIndicator(text: "準備完了", tone: .ready)
        case .notInstalled: StatusIndicator(text: "未導入", tone: .attention)
        case .downloading(let fraction):
            StatusIndicator(text: "ダウンロード中 \(Int(fraction * 100))%", tone: .progress)
            DownloadBar(fraction: fraction)
        case .optimizing: StatusIndicator(text: "最適化中", tone: .progress)
        case .failed: StatusIndicator(text: "エラー", tone: .failed)
        }
    }

    private func installVoices() {
        guard !installBlocked else { return }
        Task { await env.voices.install() }
    }

    private var liveSection: some View {
        let choice = env.settings.settings.liveModel
        return VStack(alignment: .leading, spacing: 12) {
            SettingsSection("録音中", accessory: {
                HelpPopover(label: "録音中のモデルの説明", lines: [
                    "録音しながら、相手と自分の発言を文字にします。",
                    "表示した文は録音のフォルダに保存します。",
                    "録音を止めた後の文字起こしには使いません。",
                    "Macの負荷が上がり、通話が重くなる事があります。",
                    "相手の声がマイクに入らないよう、ヘッドホンを使ってください。",
                ])
            }) {
                choiceRow("録音中のモデル", description: "録音しながら文字にします。ヘッドホンの使用を勧めます。",
                          options: LiveModelChoice.allCases,
                          selection: Binding(get: { env.settings.settings.liveModel }, set: { env.settings.settings.liveModel = $0 }),
                          lockedReason: capturing ? "録音中は変更できません。" : nil)
                if case .model(let model) = choice { languageNotice(model) }
            }
            missingNotice(choice, role: "録音中", waiting: "ダウンロードするまで、録音中の文字は出ません。")
        }
    }

    private var afterSection: some View {
        let model = env.settings.settings.afterModel
        return VStack(alignment: .leading, spacing: 12) {
            SettingsSection("録音後", accessory: {
                HelpPopover(label: "録音後のモデルの説明", lines: [
                    "録音を止めると、保存に続いて文字起こしが始まります。",
                    "ほかの録音中は待機し、録音が終わると再開します。",
                    "始まった文字起こしは、途中でモデルを変えても元のモデルで終わります。",
                ])
            }) {
                choiceRow("録音後のモデル", description: "録音を止めた後の文字起こしに使います。",
                          options: TranscriptionModel.allCases.map(LiveModelChoice.model),
                          selection: Binding(get: { .model(env.settings.settings.afterModel) }, set: {
                              if case .model(let model) = $0 { env.settings.settings.afterModel = model }
                          }),
                          lockedReason: nil)
                languageNotice(model)
            }
            missingNotice(.model(model), role: "録音後", waiting: "ダウンロードするまで、文字起こしは待機します。")
        }
    }

    private func choiceRow(_ label: String, description: String, options: [LiveModelChoice],
                           selection: Binding<LiveModelChoice>, lockedReason: String?) -> some View {
        SettingsRow(label, description: description) {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 12) {
                    Picker(label, selection: selection) {
                        ForEach(options, id: \.self) { choice in
                            switch choice {
                            case .off: Text("使わない").tag(choice)
                            case .model(let model): Text(model.title).tag(choice)
                            }
                        }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(minHeight: 40).fixedSize()
                    .disabled(lockedReason != nil)
                    switch selection.wrappedValue {
                    case .off: EmptyView()
                    case .model(let model):
                        let status = env.transcription.status(of: model)
                        switch status {
                        case .notInstalled, .failed: EmptyView()
                        default:
                            ModelStatusView(model: model, status: status, needed: true, removing: removing(model), showsBar: false)
                        }
                    }
                }
                // Under the row, so the bar does not take the menu's width.
                if case .model(let model) = selection.wrappedValue, !removing(model),
                   case .downloading(let fraction) = env.transcription.status(of: model) {
                    DownloadBar(fraction: fraction)
                }
                if let lockedReason { Text(lockedReason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
            }
        }
    }

    /// The chosen model cannot run yet. Where the choice is made, say so and offer the download.
    @ViewBuilder private func missingNotice(_ choice: LiveModelChoice, role: String, waiting: String) -> some View {
        if case .model(let model) = choice {
            switch env.transcription.status(of: model) {
            case .notInstalled:
                Notice(tone: .warning, title: "\(role)のモデルが未導入です",
                       message: capturing ? "録音中はダウンロードできません。" : waiting,
                       action: .init(label: "ダウンロード", isEnabled: !installDisabled(model)) { install(model) })
            case .failed(let message):
                Notice(tone: .danger, title: "ダウンロードできませんでした", message: message,
                       action: .init(label: "再試行", isEnabled: !installDisabled(model)) { install(model) })
            case .downloading, .optimizing, .ready: EmptyView()
            }
        }
    }

    /// The language setting has no screen, so this only shows for a value written by hand.
    @ViewBuilder private func languageNotice(_ model: TranscriptionModel) -> some View {
        let language = env.settings.settings.language
        if !model.transcribes(language: language) {
            SettingsDivider()
            Text("言語「\(language)」はCohereに未対応です。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.danger).padding(16)
        }
    }

    // MARK: Models

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSection("モデル", accessory: {
                HelpPopover(label: "モデルの説明", lines: [
                    "ダウンロードしたモデルは、このMacに保存します。",
                    "Cohereは14言語に対応します。",
                    "対応しない言語は、Whisperを使ってください。",
                    "録音中か録音後に選んだモデルは、削除できません。",
                ])
            }) {
                ForEach(TranscriptionModel.allCases, id: \.self) { model in
                    if model != TranscriptionModel.allCases.first { SettingsDivider() }
                    modelRow(model)
                    if model == .whisperTurbo, env.modelVariantOverridden {
                        SettingsDivider()
                        SettingsRow("検証用のモデル", description: "IR_MODEL_VARIANTで\(env.modelVariant)を使用中") { EmptyView() }
                    }
                }
            }
            if capturing { Text("録音中はダウンロードできません。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
            if let removalFailure { Notice(tone: .danger, title: "削除できませんでした", message: removalFailure) }
        }
        .confirmationDialog("\(confirming?.title ?? "")を削除しますか？",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { model in
            Button("削除", role: .destructive) { remove(model) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("もう一度使うには、ダウンロードが必要です。")
        }
    }

    private func modelRow(_ model: TranscriptionModel) -> some View {
        let status = env.transcription.status(of: model)
        let settings = env.settings.settings
        let needed = settings.liveModel == .model(model) || settings.afterModel == model
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.title).kikimimiText(.label)
                Text(model.summary).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                Text(env.transcription.size(of: model).text).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 8) {
                ModelStatusView(model: model, status: status, needed: needed, removing: removing(model))
                actions(model, status: status)
            }
        }
        .padding(16)
    }

    @ViewBuilder private func actions(_ model: TranscriptionModel, status: ModelStatus) -> some View {
        if removing(model) {
            deleteControl(model)
        } else {
            switch status {
            case .notInstalled:
                installButton("ダウンロード", model)
                leftoverControl(model)
            case .failed(let message):
                Text(message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
                    .lineLimit(3).frame(maxWidth: 260, alignment: .trailing)
                installButton("再試行", model)
                leftoverControl(model)
            case .ready, .downloading, .optimizing: deleteControl(model)
            }
        }
    }

    /// A model a role chose, or one that is installing, recording or transcribing, cannot go; the reason shows under the
    /// button. A removal under way says so in the status instead.
    @ViewBuilder private func deleteControl(_ model: TranscriptionModel) -> some View {
        let block = env.transcription.removalBlock(of: model)
        // The reason lines up with the label and sits right under it, inside the button's padding. Moving the button out
        // to the column's edge instead would push its focus ring past the card, which clips it.
        VStack(alignment: .trailing, spacing: -8) {
            Button("削除") { confirming = model }
                .buttonStyle(KikimimiButtonStyle.dangerText)
                .disabled(block != nil)
            if let block, block != .removing {
                Text(block.reason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).padding(.trailing, 16)
            }
        }
    }

    /// From the request until the files are gone, which can wait for another model's load or conversion to end.
    private func removing(_ model: TranscriptionModel) -> Bool { env.transcription.removalBlock(of: model) == .removing }

    /// What a removal cut short or a failed install left. A failed install keeps its downloads for a retry.
    @ViewBuilder private func leftoverControl(_ model: TranscriptionModel) -> some View {
        if env.transcription.hasFiles(of: model) { deleteControl(model) }
    }

    private func remove(_ model: TranscriptionModel) {
        removalFailure = nil
        Task {
            do { try await env.transcription.removeModel(model) }
            catch let block as ModelRemovalBlock { removalFailure = block.reason }
            catch { removalFailure = String(describing: error) }
        }
    }

    private func installButton(_ title: String, _ model: TranscriptionModel) -> some View {
        Button(title) { install(model) }.disabled(installDisabled(model))
    }

    private func installDisabled(_ model: TranscriptionModel) -> Bool { installBlocked || removing(model) }

    private func install(_ model: TranscriptionModel) {
        Task { await env.transcription.installModel(model) }
    }
}

/// A model's state as a word. A model a role chose and that is not installed asks for attention.
private struct ModelStatusView: View {
    let model: TranscriptionModel
    let status: ModelStatus
    let needed: Bool
    let removing: Bool
    var showsBar = true

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if removing {
                StatusIndicator(text: "削除中", tone: .progress, subject: model.title)
            } else {
                switch status {
                case .ready: StatusIndicator(text: "準備完了", tone: .ready, subject: model.title)
                case .notInstalled: StatusIndicator(text: "未導入", tone: needed ? .attention : .idle, subject: model.title)
                case .downloading(let fraction):
                    StatusIndicator(text: "ダウンロード中 \(Int(fraction * 100))%", tone: .progress, subject: model.title)
                    if showsBar { DownloadBar(fraction: fraction) }
                case .optimizing: StatusIndicator(text: model.optimizingText, tone: .progress, subject: model.title)
                case .failed: StatusIndicator(text: "エラー", tone: .failed, subject: model.title)
                }
            }
        }
    }
}

/// The status says the percentage, so VoiceOver skips the bar.
private struct DownloadBar: View {
    let fraction: Double
    var body: some View { ProgressView(value: fraction).frame(width: 160).accessibilityHidden(true) }
}

private extension TranscriptionModel {
    var title: String {
        switch self {
        case .whisperTurbo: "Whisper large-v3-turbo"
        case .whisperLargeV3: "Whisper large-v3"
        case .cohereNano: "Cohere Transcribe 2 Nano"
        case .cohere2B: "Cohere Transcribe 2（2B）"
        }
    }
    var summary: String {
        switch self {
        case .whisperTurbo: "日本語の会話に使用するモデルです。"
        case .whisperLargeV3: "turboより大きく、時間がかかります。録音後だけに使えます。"
        case .cohereNano: "小さく速いモデルです。録音中に向きます。"
        case .cohere2B: "大きいモデルです。ダウンロードも大きくなります。"
        }
    }
    /// Whisper's Core ML models are specialized for this Mac once; Cohere's weights are converted.
    var optimizingText: String {
        switch self {
        case .whisperTurbo, .whisperLargeV3: "最適化中"
        case .cohereNano, .cohere2B: "変換中"
        }
    }
}

private extension ModelRemovalBlock {
    var reason: String {
        switch self {
        case .removing: "削除しています。"
        case .installing: "準備中は削除できません。"
        case .chosen(let live, let after):
            switch (live, after) {
            case (true, true): "録音中と録音後のモデルとして使用中です。"
            case (true, false): "録音中のモデルとして使用中です。"
            default: "録音後のモデルとして使用中です。"
            }
        case .recording: "録音中は削除できません。"
        case .transcribing: "文字起こし中は削除できません。"
        }
    }
}

private extension ModelSize {
    /// One figure when the download and the disk take the same.
    var text: String {
        let gigabytes = { (bytes: Int64) in String(format: "%.2fGB", Double(bytes) / 1_000_000_000) }
        if downloadBytes == diskBytes { return "サイズ 約\(gigabytes(diskBytes))" }
        return "ダウンロード \(gigabytes(downloadBytes))、保存後 約\(gigabytes(diskBytes))"
    }
}
