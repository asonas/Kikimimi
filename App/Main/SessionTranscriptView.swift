import SwiftUI
import RecorderCore

enum SessionDocumentTab: String, CaseIterable {
    case summary = "要約"
    case transcript = "文字起こし"
    case notes = "メモ・URL"
    case chat = "チャット"
}

struct SessionTranscriptView: View {
    let display: SessionTranscriptDisplay
    /// False while something that has read the transcript is still running.
    let editable: Bool
    /// Both return the message to show when the change was not saved.
    let save: (TranscriptLine, String) async -> String?
    let revert: (UUID) async -> String?
    let voices: SessionVoices?
    let assignVoice: (TranscriptLine, Int) async -> String?
    let mergeVoice: (Int, Int) async -> String?
    /// The line as it was when its editor opened. Saving sends this one, so the store can refuse the edit if the row has
    /// come to stand for other speech since, as when two rows merge. It can outlive its row: a reload may drop the row,
    /// and a saved edit gives it a new id. Only `open(in:)` says whether an editor is showing.
    @State private var editing: TranscriptLine?
    @State private var draft = ""
    @State private var failure: (line: TranscriptLine.ID, message: String)?
    @State private var saving = false
    @FocusState private var draftFocused: Bool

    var body: some View {
        switch display {
        case .loading: ProgressView("文字起こしを読み込んでいます")
        case .absent: Text("文字起こしはまだありません").foregroundStyle(KikimimiColor.secondary)
        case .failed(let message):
            Text("文字起こしを読み込めませんでした: \(message)")
                .foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
        case .loaded(let lines):
            if lines.isEmpty { Text("表示する発話はありません").foregroundStyle(KikimimiColor.secondary) }
            // The row a message belongs to can be gone, as when a new transcription replaced the lines.
            if let failure, !lines.contains(where: { $0.id == failure.line }) {
                Text(failure.message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
            }
            LazyVStack(alignment: .leading, spacing: 24) {
                // Keyed by line, not by position: the page reloads every second and the row being edited must keep its place.
                ForEach(lines) { line in
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.timestamp).kikimimiText(.number).foregroundStyle(KikimimiColor.secondary)
                            speaker(line, locked: open(in: lines))
                            if line.editID != nil {
                                Text("手修正").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                            }
                        }
                        .frame(width: 76, alignment: .leading)
                        VStack(alignment: .leading, spacing: 8) {
                            if let editing, editing.id == line.id, editable { editor(editing) } else { reading(line, locked: open(in: lines)) }
                            if let failure, failure.line == line.id {
                                Text(failure.message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .textSelection(.enabled).frame(maxWidth: 920, alignment: .leading)
        }
    }

    private func open(in lines: [TranscriptLine]) -> Bool {
        guard let editing else { return false }
        return lines.contains { $0.id == editing.id }
    }

    @ViewBuilder private func speaker(_ line: TranscriptLine, locked: Bool) -> some View {
        if editable, line.speaker == .remote, let voice = line.voice, let voices {
            Menu {
                Section("この行の話者") {
                    ForEach(voices.voices, id: \.self) { candidate in
                        Button { run(on: line) { await assignVoice(line, candidate) } } label: {
                            if candidate == voice { Label(VoiceLabel.text(candidate), systemImage: "checkmark") }
                            else { Text(VoiceLabel.text(candidate)) }
                        }
                    }
                    Button("新しい話者（\(VoiceLabel.text(voices.next))）") {
                        run(on: line) { await assignVoice(line, voices.next) }
                    }
                }
                if voices.voices.count > 1 {
                    Menu("\(line.speakerLabel) をまとめる") {
                        ForEach(voices.voices.filter { $0 != voice }, id: \.self) { other in
                            Button("\(VoiceLabel.text(other)) に統合") {
                                run(on: line) { await mergeVoice(voice, other) }
                            }
                        }
                    }
                }
                if let last = voices.lastChange {
                    Button("話者の変更を元に戻す") { run(on: line) { await revert(last) } }
                }
            } label: { Text(line.speakerLabel).kikimimiText(.label).lineLimit(1) }
            .menuStyle(.borderlessButton).fixedSize().disabled(saving || locked)
            .accessibilityLabel("\(line.timestamp)の話者、\(line.speakerLabel)")
        } else {
            Text(line.speakerLabel).kikimimiText(.label)
        }
    }

    /// `locked`: an editor is open on another row.
    private func reading(_ line: TranscriptLine, locked: Bool) -> some View {
        HStack(alignment: .top, spacing: 16) {
            if line.text.isEmpty {
                Text("この行は表示しないようにしています").kikimimiText(.body).foregroundStyle(KikimimiColor.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(line.text).kikimimiText(.body).frame(maxWidth: .infinity, alignment: .leading)
            }
            if editable {
                let speaker = line.speakerLabel
                HStack(spacing: 12) {
                    if let edit = line.editID {
                        Button("元に戻す") { run(on: line) { await revert(edit) } }
                            .accessibilityLabel("\(line.timestamp)の\(speaker)の行を文字起こしに戻す")
                    }
                    Button { draft = line.text; failure = nil; editing = line; draftFocused = true } label: {
                        Image(systemName: "pencil").frame(width: 24, height: 24)
                    }
                        .help("修正")
                        .accessibilityLabel("\(line.timestamp)の\(speaker)の行を修正")
                }
                // One row at a time: a change to another row can merge or split the row whose draft is open
                .buttonStyle(KikimimiButtonStyle.text).disabled(saving || locked)
            }
        }
    }

    private func editor(_ line: TranscriptLine) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("空にして保存すると、この行を表示しません", text: $draft, axis: .vertical)
                .kikimimiField().focused($draftFocused).disabled(saving)
                .onSubmit { commit(line) }
                .onExitCommand { editing = nil }
                .accessibilityLabel("\(line.timestamp)の行の文字起こし")
            HStack(spacing: 12) {
                Button("保存") { commit(line) }.buttonStyle(KikimimiButtonStyle.primary)
                Button("キャンセル") { editing = nil }.buttonStyle(KikimimiButtonStyle.secondary)
            }
            .disabled(saving)
        }
    }

    private func commit(_ line: TranscriptLine) {
        guard draft != line.text else { editing = nil; return }
        let text = draft
        run(on: line) { await save(line, text) }
    }

    private func run(on line: TranscriptLine, _ change: @escaping () async -> String?) {
        guard !saving else { return }
        saving = true; failure = nil
        Task {
            if let message = await change() { failure = (line.id, message) }
            // Reverting one row must not close the draft open on another
            else if editing?.id == line.id { editing = nil }
            saving = false
        }
    }
}

/// The URLs and memos entered while recording, laid out like the transcript so their times line up with it.
struct SessionNotesView: View {
    let rows: [SessionNoteRow]
    var body: some View {
        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TranscriptTimestamp.format(row.timelineSeconds)).kikimimiText(.number).foregroundStyle(KikimimiColor.secondary)
                        Text(row.label).kikimimiText(.label)
                    }
                    .frame(width: 88, alignment: .leading)
                    content(row.content).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .textSelection(.enabled).frame(maxWidth: 920, alignment: .leading)
    }

    @ViewBuilder private func content(_ content: SessionNoteRow.Content) -> some View {
        switch content {
        case .memo(let text):
            Text(text).kikimimiText(.body)
        case .url(let url, let title, let oneLine):
            VStack(alignment: .leading, spacing: 4) {
                Link(title ?? url.absoluteString, destination: url).kikimimiText(.body)
                if title != nil {
                    Text(url.absoluteString).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
                if let oneLine { Text(oneLine).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
            }
        }
    }
}

private extension SessionNoteRow {
    var label: String { if case .url = content { "URL" } else { "メモ" } }
}
