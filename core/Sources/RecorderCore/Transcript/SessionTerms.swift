import Foundation

/// Words the recording itself names, which the transcription after recording offers Whisper before the vocabulary's
/// terms (ADR-0013). Plain string rules on the Mac: no model, no network, and no URL is fetched.
enum SessionTerms {
    private static let katakanaStops: Set<String> = [
        "ミーティング", "スケジュール", "アジェンダ", "ドキュメント", "リンク",
        "メンバー", "プロジェクト", "チーム", "レビュー", "テスト"
    ]
    private static let hostStops: Set<String> = [
        "www", "m", "com", "net", "org", "io", "co", "jp", "dev", "app", "ai",
        "edu", "gov", "ac", "uk", "us", "de", "info", "biz"
    ]
    private static let pathStops: Set<String> = [
        "edit", "view", "docs", "document", "d", "u", "issues", "pull", "blob", "tree",
        "index", "html", "watch"
    ]
    private static let mailStops: Set<String> = [
        "gmail", "googlemail", "icloud", "outlook", "hotmail", "yahoo"
    ]

    /// Least important first, because a prompt that is too long keeps its end: the event's description, the URLs
    /// entered, the memos, the attendees, then the event's title. A term found twice keeps its later place.
    static func extract(event: SessionEvent?, notes: [SessionNote]) -> [String] {
        var terms = words(in: event?.notes ?? "")
        for note in notes { if case .url(let url) = note.kind { terms += words(of: url) } }
        for note in notes { if case .memo(let text) = note.kind { terms += words(ofMemo: text) } }
        terms += (event?.attendees ?? []).flatMap(words(ofAttendee:))
        terms += words(in: event?.title ?? "")
        var seen = Set<String>()
        return terms.reversed().filter { seen.insert($0).inserted }.reversed()
    }

    /// Latin tokens of two or more characters with a capital or a digit, and katakana runs of three or more.
    private static func words(in text: String) -> [String] {
        let text = withoutLinks(text)
        // The whole Japanese run, so a word mixing kanji and katakana is not taken in part.
        let regex = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9+#&.'-]*|[\p{Han}゠-ヿ]+"#)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> String? in
            guard let range = Range(match.range, in: text) else { return nil }
            let token = String(text[range])
            if token.unicodeScalars.allSatisfy({ (0x30A0...0x30FF).contains($0.value) }) {
                return token.count >= 3 && !katakanaStops.contains(token) ? token : nil
            }
            guard token.first?.isASCII == true else { return nil }
            let trimmed = String(token.reversed().drop(while: { ".-'".contains($0) }).reversed())
            return trimmed.count >= 2 && trimmed.contains(where: { $0.isUppercase || $0.isNumber }) ? trimmed : nil
        }
    }

    /// A link's query can hold a meeting password, and an address names a person, so free text loses its links and
    /// e-mail addresses whole. Only a URL the user entered gives words, from its host and path.
    private static func withoutLinks(_ text: String) -> String {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return text }
        var result = text
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            if let range = Range(match.range, in: result) { result.replaceSubrange(range, with: " ") }
        }
        return result
    }

    /// Host labels and path words. The query and fragment are never read.
    private static func words(of url: URL) -> [String] {
        let host = (url.host ?? "").split(separator: ".").map(String.init)
            .filter { !hostStops.contains($0.lowercased()) }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let segments = (path.removingPercentEncoding ?? path).components(separatedBy: "/")
            .filter { UUID(uuidString: $0) == nil }
            .flatMap { $0.components(separatedBy: CharacterSet(charactersIn: "-_.+")) }
        return (host + segments).filter { word in
            guard word.count >= 3, !word.allSatisfy(\.isNumber), !pathStops.contains(word.lowercased()) else { return false }
            return !(word.count >= 12 && word.contains(where: \.isNumber))
        }
    }

    /// A display name whole. An address gives only its organisation, and nothing for a common mail service.
    private static func words(ofAttendee attendee: String) -> [String] {
        let text = attendee.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        guard let at = text.lastIndex(of: "@") else { return [text] }
        let domain = text[text.index(after: at)...].trimmingCharacters(in: CharacterSet(charactersIn: "> "))
        let organisation = domain.split(separator: ".").map(String.init).first {
            !mailStops.contains($0.lowercased()) && !hostStops.contains($0.lowercased())
        }
        return organisation.map { [$0] } ?? []
    }

    /// A short line without sentence punctuation is a label the user typed, such as a name, and stays whole.
    private static func words(ofMemo memo: String) -> [String] {
        let text = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if text.count <= 24, !text.contains(where: { $0.isNewline || "。．！？!?".contains($0) }), withoutLinks(text) == text {
            return [text]
        }
        return words(in: text)
    }
}
