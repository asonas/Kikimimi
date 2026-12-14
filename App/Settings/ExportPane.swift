import AppKit
import RecorderCore
import SwiftUI

struct ExportPane: View {
    let env: AppEnvironment
    @AppStorage("settings.selectedPane") private var selectedPane = SettingsPane.recording.rawValue
    @State private var confirmingAuto = false
    var body: some View {
        SettingsPage("書き出し", description: "録音ごとに、文字起こしや要約、チャットを1つのノートにまとめます。") {
            SettingsSection("ノートの保存先") {
                SettingsRow("フォルダ", description: env.settings.settings.exportFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "未設定") {
                    Button(env.settings.settings.exportFolder == nil ? "フォルダを選択" : "フォルダを変更") { chooseFolder() }
                }
                SettingsDivider()
                SettingsRow("選択したフォルダを確認") {
                    Button("Finderで表示") {
                        if let path = env.settings.settings.exportFolder { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)]) }
                    }.disabled(env.settings.settings.exportFolder == nil)
                }
            }
            SettingsSection("自動で処理", accessory: {
                HelpPopover(label: "自動で処理の説明", lines: autoHelpLines)
            }) {
                SettingsRow("文字起こしが終わったら、要約してノートを書き出す", description: autoDescription) {
                    Toggle(isOn: Binding(get: { autoEnabled }, set: { on in
                        if on { confirmingAuto = true } else {
                            env.settings.settings.autoSummarizeAndExport = false
                            env.autoFollowUp.switchTurnedOff()
                        }
                    })) { Text(autoEnabled ? "オン" : "オフ") }
                    .labelsHidden().toggleStyle(.switch).tint(KikimimiColor.ink).frame(minHeight: 40).fixedSize()
                    // Turning it off stays possible after a setting was undone; only turning it on needs every setting.
                    .disabled(!autoEnabled && !missing.isEmpty)
                    .accessibilityLabel("文字起こしが終わったら、要約してノートを書き出す")
                }
            }
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(missing, id: \.self) { requirement in
                        if requirement.settingsPane == .export {
                            Text(requirement.instruction)
                        } else {
                            HStack {
                                Text(requirement.instruction)
                                Spacer()
                                Button("設定を開く") { selectedPane = requirement.settingsPane.rawValue }
                                    .buttonStyle(KikimimiButtonStyle.text).fixedSize()
                                    .accessibilityLabel(requirement.settingsPane.title + "の設定を開く")
                            }
                        }
                    }
                }
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            VStack(alignment: .leading, spacing: 24) {
                Text("書き出す内容").kikimimiText(.heading)
                VStack(alignment: .leading, spacing: 0) {
                    Text("録音名・日時、予定の情報（会議URLや予定IDなど）").kikimimiText(.body)
                    Text("文字起こし（話者・時刻付き）").kikimimiText(.body)
                    Text("要約、チャット、参照URL（ある場合）").kikimimiText(.body)
                    Text("論点マップ（ある場合）。ノートの隣の.canvasファイルに書き、ノートに埋め込みます").kikimimiText(.body)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("同じ録音のノートを更新します。外部の変更が疑われる場合は、別名で保存できます。").kikimimiText(.small)
                    Text("メモ本文の一覧と音声ファイルは書き出しません。").kikimimiText(.small)
                }.foregroundStyle(KikimimiColor.secondary)
            }
            if env.settings.settings.exportFolder != nil {
                Button("保存先の設定を解除") { env.settings.settings.exportFolder = nil }.buttonStyle(KikimimiButtonStyle.text)
            }
        }
        .sheet(isPresented: $confirmingAuto) {
            MainSheet {
                Text("文字起こしが終わるたびに送信します").kikimimiText(.heading)
                VStack(alignment: .leading, spacing: 4) {
                    Text("新しい録音の文字起こしが終わると、要約してノートに書き出します。")
                    Text("送るのは\(sendContents)です。")
                    if let note = SendContents.readerNote(.summary, env.settings.settings) { Text(note) }
                    Text("音声ファイルは送信しません。")
                    Text("同じ同意で、チャットの質問も送信できるようになります。")
                }
                .kikimimiText(.body)
                Text("自動での送信は、あとから設定でオフにできます。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                HStack {
                    Button("キャンセル") { confirmingAuto = false }.buttonStyle(KikimimiButtonStyle.secondary)
                    Spacer()
                    Button("オンにする") {
                        confirmingAuto = false
                        // A folder moved in Finder while the sheet was open does not redraw it, so check again here.
                        // The description then names what is missing.
                        guard missing.isEmpty else { return }
                        env.settings.settings.summaryConsent = true
                        env.settings.settings.autoSummarizeAndExport = true
                    }
                    .buttonStyle(KikimimiButtonStyle.primary).keyboardShortcut(.defaultAction).disabled(!missing.isEmpty)
                }
            }
        }
    }
    private var sendContents: String { SendContents.phrase(.summary, env.settings.settings) }
    private var autoHelpLines: [String] {
        ["オンにした後の、新しい録音が対象です。", "送るのは\(sendContents)です。", "送り先は「要約とチャット」で選んだOpenAIの接続です。"]
            + [SendContents.readerNote(.summary, env.settings.settings)].compactMap { $0 } + ["音声ファイルは送信しません。"]
    }
    private var autoEnabled: Bool { env.settings.settings.autoSummarizeAndExport }
    private var missing: [AutoFollowUpRequirement] { env.autoFollowUp.missingRequirements }
    private var autoDescription: String {
        guard !missing.isEmpty else {
            return autoEnabled ? "新しい録音の内容を、要約のために自動で送信します。" : "オンにすると、新しい録音の内容を自動で送信します。"
        }
        // What to do about each missing setting follows below the section, one line each.
        let panes = AutoFollowUpRequirement.paneNames(missing)
        return autoEnabled ? "\(panes)の設定がまだのため、自動では行いません。" : "\(panes)の設定がまだのため使えません。"
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true; panel.prompt = "選択"
        if let path = env.settings.settings.exportFolder { panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true) }
        panel.begin { response in
            if response == .OK, let url = panel.url { env.settings.settings.exportFolder = url.path }
        }
    }
}
