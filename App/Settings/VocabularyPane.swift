import RecorderCore
import SwiftUI

struct VocabularyPane: View {
    let env: AppEnvironment
    @State private var editing: VocabularyEditTarget?
    @State private var removing: VocabularyEntry?
    @State private var removeError: String?
    private var store: VocabularyStore { env.vocabulary }

    var body: some View {
        SettingsPage("用語集", description: "人名や製品名、専門用語の正しい表記と、文字起こしで誤って書かれた表記を登録します。") {
            if let problem = store.problem {
                Notice(tone: .danger, title: "用語集を変更できません", message: message(problem))
            }
            SettingsSection("用語", accessory: {
                Spacer()
                Button("用語を追加") { editing = .new }.buttonStyle(KikimimiButtonStyle.compactSecondary)
                    .disabled(store.problem != nil)
            }) {
                let entries = store.vocabulary.entries
                if entries.isEmpty {
                    SettingsRow("まだ用語はありません", description: "「用語を追加」から登録できます。") { EmptyView() }
                }
                ForEach(entries) { entry in
                    if entry.id != entries.first?.id { SettingsDivider() }
                    row(entry)
                }
            }
            if let removeError { Notice(tone: .danger, title: "削除できませんでした", message: removeError) }
        }
        .sheet(item: $editing) { VocabularyEntrySheet(store: store, target: $0) }
        .confirmationDialog("「\(removing?.term ?? "")」を削除しますか？",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { entry in
            Button("削除", role: .destructive) { remove(entry) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("これまでの録音の文字起こしは変わりません。")
        }
    }

    private func row(_ entry: VocabularyEntry) -> some View {
        SettingsRow(entry.term, description: description(entry)) {
            HStack(spacing: 8) {
                Button("編集") { editing = .entry(entry) }.accessibilityLabel("「\(entry.term)」を編集")
                Button("削除") { removing = entry }.buttonStyle(KikimimiButtonStyle.dangerText)
                    .accessibilityLabel("「\(entry.term)」を削除")
            }
            .disabled(store.problem != nil)
        }
    }

    private func description(_ entry: VocabularyEntry) -> String {
        let heard = entry.heard.isEmpty ? "誤認識の表記なし" : "誤認識: " + entry.heard.joined(separator: "、")
        return ([heard] + [entry.note].compactMap { $0 }).joined(separator: "\n")
    }

    private func message(_ problem: VocabularyFileProblem) -> String {
        switch problem {
        case .newerSchema: "新しいバージョンのKikimimiで保存された用語集です。ファイルはそのままにしています。"
        case .unreadable: "vocabulary.jsonを読み取れませんでした。ファイルはそのままにしています。"
        }
    }

    private func remove(_ entry: VocabularyEntry) {
        do {
            try store.remove(entry.id)
            removeError = nil
        } catch {
            removeError = error.localizedDescription
        }
    }
}

enum VocabularyEditTarget: Identifiable {
    case new
    case entry(VocabularyEntry)
    var id: String {
        switch self {
        case .new: "new"
        case .entry(let entry): entry.id.uuidString
        }
    }
}

struct VocabularyEntrySheet: View {
    let store: VocabularyStore
    let target: VocabularyEditTarget
    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var heard: String
    @State private var note: String
    @State private var error: String?

    init(store: VocabularyStore, target: VocabularyEditTarget) {
        self.store = store; self.target = target
        let entry: VocabularyEntry? = if case .entry(let entry) = target { entry } else { nil }
        _term = State(initialValue: entry?.term ?? "")
        _heard = State(initialValue: HeardFormsField.text(entry?.heard ?? []))
        _note = State(initialValue: entry?.note ?? "")
    }

    private var isNew: Bool { if case .new = target { true } else { false } }

    var body: some View {
        MainSheet {
            Text(isNew ? "用語を追加" : "用語を編集").kikimimiText(.heading)
            VStack(alignment: .leading, spacing: 16) {
                field("正しい表記", text: $term, placeholder: "例: Kikimimi")
                field("誤認識の表記", text: $heard, placeholder: "例: ききみみ、キキミミ",
                      help: "文字起こしに出た通りに、2文字以上で入力します。複数あるときは「、」で区切ります。")
                field("メモ", text: $note, placeholder: "任意")
                if isNew, let kept = store.vocabulary.keptNote(for: VocabularyProposal(term: term, heard: [], note: note)) {
                    Text("「\(term.trimmingCharacters(in: .whitespaces))」は登録済みのため、メモは「\(kept)」のままです。変えるときは一覧の「編集」から変更してください。")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger) }
            HStack {
                Button("キャンセル") { dismiss() }.buttonStyle(KikimimiButtonStyle.secondary)
                Spacer()
                Button(isNew ? "追加" : "保存") { save() }
                    .buttonStyle(KikimimiButtonStyle.primary).keyboardShortcut(.defaultAction)
                    .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).kikimimiText(.label)
            TextField(placeholder, text: text).labelsHidden().kikimimiField().accessibilityLabel(label)
            if let help { Text(help).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
        }
    }

    private func save() {
        let forms = HeardFormsField.forms(heard)
        do {
            switch target {
            case .new: try store.add(VocabularyProposal(term: term, heard: forms, note: note), session: nil)
            case .entry(let entry): try store.update(entry.id, term: term, heard: forms, note: note)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Heard forms are typed in one field, separated by 、 or a comma, in Settings and on a chat's proposal card alike.
enum HeardFormsField {
    static func forms(_ text: String) -> [String] {
        text.split(whereSeparator: { "、,，\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func text(_ forms: [String]) -> String { forms.joined(separator: "、") }
}
