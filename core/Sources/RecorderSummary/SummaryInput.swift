import Foundation
import RecorderCore

enum PromptText {
    /// For text that sits inside a tag or an attribute of the prompt: it cannot close the tag or open another.
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

public struct SummaryInput: Sendable {
    public let transcript: String
    public let memos: [(time: String, text: String)]
    public let references: [(id: String, url: URL, title: String?, text: String?)]
    /// Already narrowed to this recording (`Vocabulary.relevant(to:)`); every entry here is sent.
    public let vocabulary: [VocabularyEntry]
    public init(transcript: String, memos: [(time: String, text: String)] = [],
                references: [(id: String, url: URL, title: String?, text: String?)] = [],
                vocabulary: [VocabularyEntry] = []) {
        self.transcript = transcript; self.memos = memos; self.references = references; self.vocabulary = vocabulary
    }

    /// Reference ids follow the order of `pages`, which is the order of `materials.links`.
    public init(materials: SessionMaterials, pages: [ReferencePage], vocabulary: Vocabulary) {
        self.init(transcript: materials.transcript, memos: materials.memos.map { (time: $0.time, text: $0.text) },
                  references: pages.enumerated().map { (id: "R\($0.offset + 1)", url: $0.element.url, title: $0.element.title, text: $0.element.text) },
                  vocabulary: vocabulary.relevant(to: materials))
    }

    /// The vocabulary line is added only when there is a vocabulary block for it to talk about, so a request without
    /// relevant terms is byte-identical to one made before the vocabulary existed.
    public var instructions: String {
        vocabulary.isEmpty ? SummaryPrompt.instructions : SummaryPrompt.instructions + "\n" + SummaryPrompt.vocabularyLine
    }

    public var userContent: String {
        let escape = PromptText.escape
        var parts = [transcript]
        if !memos.isEmpty { parts.append("# 収録中のメモ\n" + memos.map { "[\($0.time)] \($0.text)" }.joined(separator: "\n")) }
        for reference in references {
            parts.append("<reference id=\"\(escape(reference.id))\" url=\"\(escape(reference.url.absoluteString))\">\n"
                + (reference.title.map { "title: \(escape($0))\n" } ?? "")
                + (reference.text.map(escape) ?? "取得できませんでした") + "\n</reference>")
        }
        if !vocabulary.isEmpty {
            parts.append("<vocabulary>\n" + vocabulary.map { entry in
                escape(entry.term) + (entry.heard.isEmpty ? "" : " (誤認識: " + entry.heard.map(escape).joined(separator: "、") + ")")
            }.joined(separator: "\n") + "\n</vocabulary>")
        }
        return parts.joined(separator: "\n\n")
    }
}

public enum SummaryOutput {
    public static func split(_ output: String) -> (summary: String, oneLines: [String: String]) {
        let heading = "## 参照資料の1行要約"
        let lines = output.components(separatedBy: "\n")
        guard let index = lines.lastIndex(of: heading) else { return (output, [:]) }
        let tail = lines[(index + 1)...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !tail.contains(where: { $0.range(of: #"^#{1,6}(?:[ \t]|$)"#, options: .regularExpression) != nil }) else { return (output, [:]) }
        var result: [String: String] = [:]
        let regex = try! NSRegularExpression(pattern: #"^- \[(R[1-9][0-9]*)\] (\S.*)$"#)
        for line in tail {
            guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let idRange = Range(match.range(at: 1), in: line), let textRange = Range(match.range(at: 2), in: line) else { continue }
            let id = String(line[idRange])
            guard result[id] == nil else { continue }
            result[id] = String(line[textRange])
        }
        return (lines[..<index].joined(separator: "\n").replacingOccurrences(of: #"\n+$"#, with: "", options: .regularExpression), result)
    }
}
