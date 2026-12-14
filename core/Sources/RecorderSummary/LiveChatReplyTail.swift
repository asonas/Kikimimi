import Foundation

/// Every live-chat reply ends with a hidden section that says whether the app keeps the user's input as a memo of the
/// recording. The model only judges: the memo is the input word for word, so a model's paraphrase never becomes a note.
/// `--json-schema` would carry the judgement in a field, but then the answer does not stream at all.
enum LiveChatReplyTail {
    static let heading = "## 入力の扱い"
    static let keep = "メモとして残す"
    static let skip = "残さない"
    private static let section = HiddenSection(heading: heading)

    /// For display while streaming. See `HiddenSection.visible(streaming:)`.
    static func visible(streaming text: String) -> String { section.visible(streaming: text) }

    /// The answer the user reads: the text before the first heading line, so a section written twice never shows.
    /// What `visible(streaming:)` showed of the same text is always its start.
    static func answer(_ final: String) -> String {
        let lines = final.components(separatedBy: "\n")
        let end = lines.firstIndex(where: section.isHeading) ?? lines.endIndex
        return HiddenSection.withoutTrailingNewlines(lines[..<end].joined(separator: "\n"))
    }

    /// True only when the first line that says something after the last heading line is `keep`, with or without a list
    /// marker, bold or a closing full stop. Anything else, a missing section included, keeps nothing beyond the input's
    /// links.
    static func keepsInput(_ final: String) -> Bool {
        let lines = final.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: section.isHeading),
              let first = lines[(index + 1)...].lazy.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) else { return false }
        let item = first.hasPrefix("- ") ? first.dropFirst(2).trimmingCharacters(in: .whitespaces) : first
        return item.trimmingCharacters(in: CharacterSet(charactersIn: "*。．.")) == keep
    }
}
