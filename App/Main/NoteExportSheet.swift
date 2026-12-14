import SwiftUI
import RecorderCore

enum NoteExportStep {
    case confirming(URL)
    case conflict(URL, path: String)
    case exporting(URL)
    case done(SessionExport)
}

struct NoteExportSheet: View {
    let step: NoteExportStep
    let target: String
    let hasSummary: Bool
    var hasIssueMap = false
    let hasChat: Bool
    let hasURLs: Bool
    var hasEvent = false
    let cancel: () -> Void
    let confirm: (URL, Bool) -> Void
    let close: () -> Void

    var body: some View {
        MainSheet {
            switch step {
            case .confirming(let destination), .exporting(let destination):
                Text("ノートを書き出す").kikimimiText(.heading)
                Text(target).kikimimiText(.label)
                VStack(alignment: .leading, spacing: 12) {
                    Text("保存先").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    Text(destinationLabel(destination)).kikimimiText(.label).help(destination.path)
                    Text("含める内容").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    Text("録音名・日時・" + NoteExportLabels.contents(hasSummary: hasSummary, hasIssueMap: hasIssueMap, hasChat: hasChat, hasURLs: hasURLs)).kikimimiText(.label)
                    if hasEvent {
                        Text("予定の件名・開始日時、会議URLと予定ID（ある場合）").kikimimiText(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
                Text("メモ本文の一覧と音声は含みません。同じ録音のノートは更新します。外部の変更が疑われる場合は、別名で保存できます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                HStack {
                    Button("キャンセル", action: cancel).buttonStyle(KikimimiButtonStyle.secondary).disabled(isExporting)
                    Spacer()
                    Button("書き出す") { confirm(destination, false) }.buttonStyle(KikimimiButtonStyle.primary)
                        .keyboardShortcut(.defaultAction).disabled(isExporting)
                }
            case .conflict(let destination, let path):
                Text("元のノートを残して別名で書き出しますか").kikimimiText(.heading)
                Text(SessionExportError.noteChanged(path: path).localizedDescription).kikimimiText(.body)
                Text(path).kikimimiText(.small).textSelection(.enabled)
                Text("次回からは新しいノートを更新します。元のノートに残ったチャットや追記は変わりません。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                HStack {
                    Button("キャンセル", action: cancel).buttonStyle(KikimimiButtonStyle.secondary)
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("別名で書き出す") { confirm(destination, true) }.buttonStyle(KikimimiButtonStyle.primary)
                }
            case .done(let exported):
                StatusIndicator(text: "ノートを書き出しました", tone: .ready)
                Text(target).kikimimiText(.heading)
                Text("\(destinationLabel(URL(fileURLWithPath: exported.path).deletingLastPathComponent())) に保存しました。")
                    .kikimimiText(.body).foregroundStyle(KikimimiColor.secondary).help(exported.path)
                Text(exported.path).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).textSelection(.enabled)
                CopyPathButton(path: exported.path)
                Button("閉じる", action: close).buttonStyle(KikimimiButtonStyle.primary)
            }
        }
        .interactiveDismissDisabled(isExporting)
    }
    private var isExporting: Bool { if case .exporting = step { true } else { false } }
    private func destinationLabel(_ folder: URL) -> String {
        NoteExportLabels.destination(folder: folder, home: FileManager.default.homeDirectoryForCurrentUser)
    }
}
