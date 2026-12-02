import SwiftUI
import RecorderCore

enum SessionDocumentTab: String, CaseIterable {
    case transcript = "文字起こし"
    case summary = "要約"
    case notes = "メモ・URL"
}

struct SessionTranscriptView: View {
    let display: SessionTranscriptDisplay
    var body: some View {
        switch display {
        case .loading: ProgressView("文字起こしを読み込んでいます")
        case .absent: Text("文字起こしはまだありません").foregroundStyle(KikimimiColor.secondary)
        case .failed(let message):
            Text("文字起こしを読み込めませんでした: \(message)")
                .foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
        case .loaded(let lines):
            if lines.isEmpty { Text("表示する発話はありません").foregroundStyle(KikimimiColor.secondary) }
            LazyVStack(alignment: .leading, spacing: 24) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.timestamp).kikimimiText(.number).foregroundStyle(KikimimiColor.secondary)
                            Text(line.speaker == .me ? "自分" : "相手").kikimimiText(.label)
                        }
                        .frame(width: 88, alignment: .leading)
                        Text(line.text).kikimimiText(.body).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .textSelection(.enabled).frame(maxWidth: 920, alignment: .leading)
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
