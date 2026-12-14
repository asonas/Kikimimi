import Foundation

public enum SessionNoteRenderer {
    /// `issueMap` is the file name of the canvas written beside the note; the note embeds it after the summary.
    public static func render(meta: SessionMeta, segments: SegmentsFile, overlay: TranscriptOverlay = .none, summary: String?,
                              issueMap: String? = nil, chat: [ChatExchange] = [], now: Date,
                              references: [NoteReferenceLine] = []) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: meta.timeZone) ?? TimeZone(secondsFromGMT: 0)!
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: meta.startedAt)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        var lines = ["---", "type: interview-log", "source: kikimimi", "session: \(meta.id.uuidString)"]
        if let company = meta.company { lines.append("company: \(YAMLScalar.quoted(company))") }
        if let title = meta.title { lines.append("title: \(YAMLScalar.quoted(title))") }
        lines += ["date: \(YAMLScalar.quoted(date))", "started: \(YAMLScalar.quoted(formatter.string(from: meta.startedAt)))",
                  "duration: \(YAMLScalar.quoted(TranscriptTimestamp.format(SessionTimeline.duration(of: meta))))"]
        if let event = meta.event {
            lines += ["event: \(YAMLScalar.quoted(event.title))", "event_start: \(YAMLScalar.quoted(formatter.string(from: event.start)))"]
            if let url = event.meetingURL { lines.append("meeting_url: \(YAMLScalar.quoted(url.absoluteString))") }
            if let eventIdentifier = event.eventIdentifier, !eventIdentifier.isEmpty {
                lines.append("calendar_event_id: \(YAMLScalar.quoted(eventIdentifier))")
            }
            if let externalIdentifier = event.externalIdentifier, !externalIdentifier.isEmpty {
                lines.append("calendar_event_external_id: \(YAMLScalar.quoted(externalIdentifier))")
            }
        }
        lines += ["exported: \(YAMLScalar.quoted(formatter.string(from: now)))", "---", "",
                  "# \(TranscriptRenderer.sessionHeading(meta))（\(date)）", ""]
        if let summary {
            lines += ["## 要約", "", demoteHeadings(summary).trimmingCharacters(in: .newlines), ""]
        }
        if let issueMap { lines += ["## 論点マップ", "", "![[\(issueMap)]]", ""] }
        if !chat.isEmpty {
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            lines += ["## チャット", ""]
            for exchange in chat {
                lines += ["**質問**（\(formatter.string(from: exchange.askedAt))）", ""]
                lines += quoted(exchange.question)
                lines.append("")
                if let answer = answer(of: exchange) {
                    lines += ["**回答**（\(formatter.string(from: exchange.answeredAt))）", "", answer, ""]
                }
            }
        }
        lines += ["## 書き起こし", ""]
        lines += TranscriptReader.lines(from: segments, overlay: overlay).map {
            "[\($0.timestamp) \($0.speaker == .me ? "自分" : "相手")] \($0.text)"
        }
        if !references.isEmpty {
            lines += ["", "## 参照URL", ""]
            lines += references.map {
                let title = ($0.title ?? $0.url.absoluteString).replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
                return "- [\(title)](\($0.url.absoluteString))" + ($0.oneLine.map { " — \($0)" } ?? "")
                    + " (\(TranscriptTimestamp.format($0.timelineSeconds)))"
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The question is the user's own text and can hold anything, including a fence that never closes. A quote ends where
    /// the quote lines end, so nothing in it can reach the sections after it.
    private static func quoted(_ text: String) -> [String] {
        text.trimmingCharacters(in: .newlines).split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> \($0)" }
    }

    /// What the note shows under 回答. An answer that was only proposals has no text, so its proposals stand in for it, as
    /// one line each; an exchange with neither has no answer to show. A proposal is the model's text, so each piece of it
    /// stays on its line and no line can start a heading.
    private static func answer(of exchange: ChatExchange) -> String? {
        if !exchange.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return closingOpenFence(demoteHeadings(demoteHeadings(exchange.answer))).trimmingCharacters(in: .newlines)
        }
        guard !exchange.proposals.isEmpty else { return nil }
        return exchange.proposals.map {
            VocabularyLine.text(term: $0.term, heard: $0.heard, note: $0.note) {
                $0.split(whereSeparator: \.isNewline).joined(separator: " ")
            }
        }.joined(separator: "\n")
    }

    /// An answer cut inside a code block would otherwise turn every section after it into code.
    private static func closingOpenFence(_ markdown: String) -> String {
        var fence: (character: Character, length: Int)?
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let content = line.trimmingCharacters(in: .whitespaces)
            guard let first = content.first, first == "`" || first == "~" else { continue }
            let count = content.prefix(while: { $0 == first }).count
            if let current = fence {
                if first == current.character, count >= current.length,
                   content.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
            } else if count >= 3 { fence = (first, count) }
        }
        guard let fence else { return markdown }
        return markdown + "\n" + String(repeating: fence.character, count: fence.length)
    }

    static func demoteHeadings(_ markdown: String) -> String {
        var fence: (character: Character, length: Int)?
        return markdown.split(separator: "\n", omittingEmptySubsequences: false).map { value -> String in
            let line = String(value)
            let content = line.trimmingCharacters(in: .whitespaces)
            if let first = content.first, first == "`" || first == "~" {
                let count = content.prefix(while: { $0 == first }).count
                if let current = fence {
                    if first == current.character, count >= current.length,
                       content.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
                } else if count >= 3 { fence = (first, count) }
                return line
            }
            guard fence == nil else { return line }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).first == " " { return "#" + line }
            return line
        }.joined(separator: "\n")
    }
}

public enum SessionExportFreshness {
    /// meta.json dates have second precision; changes in the export's own second were already read.
    public static func isOutdated(exportedAt: Date, modifiedAt: [Date]) -> Bool {
        modifiedAt.contains { floor($0.timeIntervalSince1970) > floor(exportedAt.timeIntervalSince1970) }
    }
}
