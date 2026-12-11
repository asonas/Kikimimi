import Foundation
import RecorderCore

/// Vocabulary proposals come back as a Markdown section at the end of the streamed answer, as the summary's one-line
/// reference summaries do, so the request needs no key beyond the five it has. The user never sees the section itself.
enum ChatReplyParser {
    static let heading = "## 用語集への追加候補"
    static let maxProposals = 5

    /// For display while streaming: the text before the first heading line. An unfinished last line that could still
    /// become the heading is held back too, so the section never shows, not even for a moment.
    /// Trailing newlines wait for the text after them, so what shows is always the start of the final answer.
    static func visible(streaming text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: isHeading) {
            lines.removeSubrange(index...)
        } else if let last = lines.last, couldBecomeHeading(last) {
            lines.removeLast()
        }
        return withoutTrailingNewlines(lines.joined(separator: "\n"))
    }

    /// At completion. The last heading line starts the section, unless another Markdown heading follows it: then the
    /// model was writing something else and the whole text is the answer. Lines of the section that do not follow the
    /// grammar or break a limit are dropped, and so is everything else in it.
    static func split(_ text: String) -> (answer: String, proposals: [VocabularyProposal]) {
        let lines = text.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: isHeading) else { return (text, []) }
        let section = lines[(index + 1)...]
        guard !section.contains(where: isAnyHeading) else { return (text, []) }
        var proposals: [VocabularyProposal] = []
        for line in section where proposals.count < maxProposals {
            guard let proposal = proposal(line) else { continue }
            let taken = Set(proposals.flatMap(\.heard))
            guard !proposals.contains(where: { $0.term == proposal.term }), !proposal.heard.contains(where: taken.contains) else {
                continue
            }
            proposals.append(proposal)
        }
        return (withoutTrailingNewlines(lines[..<index].joined(separator: "\n")), proposals)
    }

    /// `- 「ききみみ」「キキミミ」→「Kikimimi」：製品名`, or `- 「WhisperKit」：ライブラリ名` for a term with nothing misheard.
    /// A heard form the store would refuse drops the whole line: keeping the rest would offer a different proposal.
    private static func proposal(_ line: String) -> VocabularyProposal? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let term: Substring, heard: [String], note: Substring?
        if let match = line.wholeMatch(of: #/- ((?:「[^「」]+」\s*[、,，]?\s*)+)→\s*「([^「」]+)」(?:\s*[:：]\s*(.*))?/#) {
            term = match.2; note = match.3
            heard = match.1.matches(of: #/「([^「」]+)」/#).map { trimmed($0.1) }
        } else if let match = line.wholeMatch(of: #/- 「([^「」]+)」(?:\s*[:：]\s*(.*))?/#) {
            term = match.1; note = match.2; heard = []
        } else {
            return nil
        }
        let checkedTerm = trimmed(term)
        guard (1...64).contains(checkedTerm.count),
              heard.allSatisfy({ (2...64).contains($0.count) && $0 != checkedTerm }) else { return nil }
        var seen = Set<String>()
        return VocabularyProposal(term: checkedTerm, heard: heard.filter { seen.insert($0).inserted },
                                  note: note.map(trimmed).flatMap { $0.isEmpty ? nil : $0 })
    }

    private static func isHeading(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespacesAndNewlines) == heading }

    private static func couldBecomeHeading(_ line: String) -> Bool {
        let start = line.drop(while: \.isWhitespace)
        return !start.isEmpty && heading.hasPrefix(start)
    }

    private static func isAnyHeading(_ line: String) -> Bool {
        line.drop(while: \.isWhitespace).prefixMatch(of: #/#{1,6}(?:[ \t]|$)/#) != nil
    }

    private static func trimmed(_ text: Substring) -> String { text.trimmingCharacters(in: .whitespaces) }

    private static func withoutTrailingNewlines(_ text: String) -> String {
        var text = text
        while text.last?.isNewline == true { text.removeLast() }
        return text
    }
}
