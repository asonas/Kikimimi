import Foundation

/// A Markdown section a model writes at the end of a streamed answer for the app to read. The user never sees it, not
/// even for a moment while the answer streams.
struct HiddenSection: Sendable {
    let heading: String

    /// For display while streaming: the text before the first heading line. An unfinished last line that could still
    /// become the heading is held back too. Trailing newlines wait for the text after them, so what shows is always the
    /// start of the final answer.
    func visible(streaming text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: isHeading) {
            lines.removeSubrange(index...)
        } else if let last = lines.last, couldBecomeHeading(last) {
            lines.removeLast()
        }
        return Self.withoutTrailingNewlines(lines.joined(separator: "\n"))
    }

    func isHeading(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespacesAndNewlines) == heading }

    private func couldBecomeHeading(_ line: String) -> Bool {
        let start = line.drop(while: \.isWhitespace)
        return !start.isEmpty && heading.hasPrefix(start)
    }

    static func withoutTrailingNewlines(_ text: String) -> String {
        var text = text
        while text.last?.isNewline == true { text.removeLast() }
        return text
    }
}
