import Foundation

public enum ChatURLs {
    /// The most links one question can bring along, the same limit `ReferenceFetcher` keeps.
    public static let limit = 10

    /// The http and https links the user wrote out in full, distinct, in the order they appear, at most `limit`: the
    /// type's own for links to read, more for links to keep.
    ///
    /// A match counts only when the text itself begins with the scheme: the detector also turns a domain mentioned in
    /// passing ("example.com") into `https://example.com`, and that would fetch a page nobody pasted.
    public static func extract(_ text: String, limit: Int = ChatURLs.limit) -> [URL] {
        let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        var seen = Set<URL>()
        var urls: [URL] = []
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let url = match.url else { continue }
            let written = text[range].lowercased()
            guard written.hasPrefix("http://") || written.hasPrefix("https://"), seen.insert(url).inserted else { continue }
            urls.append(url)
            if urls.count == limit { break }
        }
        return urls
    }
}
