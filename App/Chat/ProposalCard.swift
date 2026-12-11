import RecorderCore
import SwiftUI

/// A vocabulary proposal under the answer that made it. The user can correct every value first, and nothing reaches the
/// vocabulary before 追加. Whether it was added is read from the vocabulary, never saved with the chat.
struct ProposalCard: View {
    let chat: SessionChat
    let vocabulary: VocabularyStore
    let proposal: VocabularyProposal
    @State private var term: String
    @State private var heard: String
    @State private var note: String
    /// What this card added. Still read through the vocabulary, so removing it in Settings offers the card again.
    @State private var addedHere: VocabularyProposal?
    /// What adding did to this recording, while this card is on screen.
    @State private var approval: Approval?
    @State private var adding = false
    @State private var count: Int?
    @State private var error: String?

    init(chat: SessionChat, vocabulary: VocabularyStore, proposal: VocabularyProposal) {
        self.chat = chat; self.vocabulary = vocabulary; self.proposal = proposal
        _term = State(initialValue: proposal.term)
        _heard = State(initialValue: HeardFormsField.text(proposal.heard))
        _note = State(initialValue: proposal.note ?? "")
    }

    private var edited: VocabularyProposal {
        VocabularyProposal(term: term.trimmingCharacters(in: .whitespacesAndNewlines), heard: HeardFormsField.forms(heard), note: note)
    }

    private var added: VocabularyProposal? {
        if let addedHere, vocabulary.vocabulary.contains(addedHere) { return addedHere }
        return vocabulary.vocabulary.contains(proposal) ? proposal : nil
    }

    var body: some View {
        Group {
            if let added { summary(added) } else { form }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(KikimimiColor.line, lineWidth: 1) }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            field("正しい表記", text: $term, placeholder: "例: Kikimimi")
            field("誤認識の表記", text: $heard, placeholder: "なし（「、」で区切ります）")
            field("メモ", text: $note, placeholder: "任意")
            VStack(alignment: .leading, spacing: 2) {
                if edited.heard.isEmpty {
                    caption("誤認識の表記が無いため、文字起こしは置き換えません。")
                } else if let count {
                    caption(count == 0 ? "この録音の文字起こしには当てはまる箇所がありません。" : "この録音の文字起こしで\(count)か所が当てはまります。")
                }
                if let kept = vocabulary.vocabulary.keptNote(for: edited) {
                    caption("「\(edited.term)」は登録済みのため、メモは「\(kept)」のままです。変えるときは設定の用語集で編集してください。")
                }
                if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger) }
            }
            HStack {
                Spacer()
                Button("追加", action: add).buttonStyle(KikimimiButtonStyle.compactSecondary).disabled(edited.term.isEmpty || adding)
                    .accessibilityLabel("「\(edited.term)」を用語集に追加")
            }
        }
        .task(id: edited) {
            error = nil
            // Counted again once typing pauses, not on every keystroke: each count reads the transcript
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            count = await chat.occurrences(of: edited)
        }
    }

    /// What the vocabulary holds for these values, which is not always the card's own: a heard form the model proposed
    /// for a new term may already belong to another one.
    private func summary(_ added: VocabularyProposal) -> some View {
        let owners = vocabulary.vocabulary.entries.filter { entry in
            added.heard.isEmpty ? entry.term == added.term : added.heard.contains(where: entry.heard.contains)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(owners) { entry in
                    let heard = entry.heard.filter(added.heard.contains)
                    Text(heard.map { "「\($0)」" }.joined() + (heard.isEmpty ? "" : " → ") + "「\(entry.term)」").kikimimiText(.body)
                    if let note = entry.note { caption(note) }
                }
                if let outcome { caption(outcome) }
            }
            Spacer()
            Label("追加済み", systemImage: "checkmark").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 12) {
            Text(label).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).frame(width: 96, alignment: .leading)
            TextField(placeholder, text: text).labelsHidden().kikimimiField().accessibilityLabel(label)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
    }

    /// Nothing to say when the values change nothing in this recording: applied or not, it reads the same.
    private var outcome: String? {
        guard count != 0 else { return nil }
        switch approval {
        case .applied: return "この録音の文字起こしに反映しました。"
        case .notApplied(.transcriptInUse): return "要約の作成中のため、この録音にはまだ反映していません。文字起こしのタブから反映できます。"
        case .notApplied(.handEdited):
            return "transcript.md が手で編集されているため、この録音には反映していません。文字起こしのタブから反映できます。"
        case .notApplied(.failed(let reason)): return "この録音には反映できませんでした: \(reason)"
        case .refused, nil: return nil
        }
    }

    private func add() {
        let values = edited
        adding = true
        Task {
            let result = await chat.approve(values)
            adding = false
            if case .refused(let reason) = result { error = reason } else { addedHere = values; approval = result }
        }
    }
}
