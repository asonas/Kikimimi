import Foundation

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
    public init(transcript: String, memos: [(time: String, text: String)] = [],
                references: [(id: String, url: URL, title: String?, text: String?)] = []) {
        self.transcript = transcript; self.memos = memos; self.references = references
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
