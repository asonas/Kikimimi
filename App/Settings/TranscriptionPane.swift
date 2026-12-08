import SwiftUI
import RecorderCore

struct TranscriptionPane: View {
    let env: AppEnvironment
    var body: some View {
        SettingsPage("文字起こし", description: "音声を外部に送らず、このMacで文字にします。") {
            SettingsSection("文字起こしモデル") {
                ForEach(TranscriptionModel.allCases, id: \.self) { model in
                    if model != TranscriptionModel.allCases.first { SettingsDivider() }
                    SettingsRow(model.title, description: model.summary) { modelStatus(model) }
                    if model == .whisperTurbo, env.modelVariantOverridden {
                        SettingsDivider()
                        SettingsRow("検証用のモデル", description: "\(env.modelVariant)（IR_MODEL_VARIANT）。通常のモデル設定は変更していません") { EmptyView() }
                    }
                }
            }
            SettingsSection("録音中") {
                SettingsRow("録音中のモデル",
                            description: "録音しながら、相手と自分の発言を文字で表示します。表示した文は録音のフォルダに保存しますが、録音を止めた後の文字起こし・要約・書き出しには使いません。"
                                + "このMacの負荷が上がり、通話が重くなる事があります。相手の声がマイクに入らないよう、ヘッドホンを使ってください。") {
                    Picker("録音中のモデル", selection: Binding(
                        get: { env.settings.settings.liveModel },
                        set: { env.settings.settings.liveModel = $0 })) {
                        ForEach(LiveModelChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(minHeight: 40)
                    .disabled(env.recorder.phase.isCapturing)
                }
                if case .model(let model) = env.settings.settings.liveModel { languageNotice(model) }
            }
            SettingsSection("録音後") {
                SettingsRow("録音後のモデル", description: "録音を止めた後の文字起こしに使います。") {
                    Picker("録音後のモデル", selection: Binding(
                        get: { env.settings.settings.afterModel },
                        set: { env.settings.settings.afterModel = $0 })) {
                        ForEach(TranscriptionModel.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(minHeight: 40)
                }
                languageNotice(env.settings.settings.afterModel)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("録音を止めると、保存に続いて文字起こしが始まります。").kikimimiText(.body)
                Text("ほかの録音中は待機し、録音が終わると再開します。").kikimimiText(.body)
            }.foregroundStyle(KikimimiColor.secondary)
        }
    }
    /// The language setting has no screen, so this only shows for a value written by hand.
    @ViewBuilder private func languageNotice(_ model: TranscriptionModel) -> some View {
        let language = env.settings.settings.language
        if !model.transcribes(language: language) {
            SettingsDivider()
            Text("言語「\(language)」は\(model.title)に未対応です。Whisperを選んでください。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.danger).padding(16)
        }
    }
    @ViewBuilder private func modelStatus(_ model: TranscriptionModel) -> some View {
        switch env.transcription.status(of: model) {
        case .ready: SettingsStatus(text: "準備完了")
        case .notInstalled:
            VStack(alignment: .trailing, spacing: 8) {
                Text("未ダウンロード").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                installButton("ダウンロード", model)
            }
        case .downloading(let fraction): ProgressView("モデルをダウンロード中 \(Int(fraction * 100))%", value: fraction).frame(maxWidth: 240)
        case .optimizing: ProgressView("モデルを最適化しています。しばらくお待ちください")
        case .failed(let message):
            VStack(alignment: .trailing, spacing: 8) {
                Text("ダウンロードできませんでした: \(message)").kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
                installButton("再試行", model)
            }
        }
    }
    private func installButton(_ title: String, _ model: TranscriptionModel) -> some View {
        Button(title) { Task { await env.transcription.installModel(model) } }
            .disabled(env.recorder.phase.isCapturing || env.termination.requested)
    }
}

private extension TranscriptionModel {
    var title: String {
        switch self {
        case .whisperTurbo: "Whisper large-v3-turbo"
        case .cohereNano: "Cohere Transcribe 2 Nano"
        case .cohere2B: "Cohere Transcribe 2（2B）"
        }
    }
    var summary: String {
        switch self {
        case .whisperTurbo: "日本語の会話に使用するモデルです。"
        case .cohereNano: "小さく速いモデルです。録音中に向きます。"
        case .cohere2B: "大きいモデルです。ダウンロードも大きくなります。"
        }
    }
}

private extension LiveModelChoice {
    var title: String {
        switch self {
        case .off: "使わない"
        case .model(let model): model.title
        }
    }
}
