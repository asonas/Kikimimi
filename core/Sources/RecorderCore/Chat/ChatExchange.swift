import Foundation

/// A URL the user pasted in a question. `text` nil: the page was not fetched (setting off, failure, not html or plain
/// text); the URL itself was still sent.
public struct ChatPage: Sendable, Equatable, Codable {
    public let url: URL
    public let title: String?
    public let text: String?

    public init(url: URL, title: String? = nil, text: String? = nil) {
        self.url = url; self.title = title; self.text = text
    }
}

/// One line of chat.jsonl: a question and the answer that was received to the end. Written once, never rewritten.
///
/// The line carries no schema version, like edits.jsonl: a line this build cannot read is skipped, and that covers a line
/// cut short by a crash as well as one written by a newer build. A key added later must therefore be read with
/// `decodeIfPresent`, or every exchange saved before it is skipped.
public struct ChatExchange: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let askedAt: Date
    public let answeredAt: Date
    public let question: String
    public let pages: [ChatPage]
    public let answer: String
    public let model: String

    /// The dates are cut to whole seconds, which is all the file keeps, so an exchange equals itself read back.
    public init(id: UUID, askedAt: Date, answeredAt: Date, question: String, pages: [ChatPage], answer: String, model: String) {
        self.id = id
        self.askedAt = Date(timeIntervalSince1970: askedAt.timeIntervalSince1970.rounded(.down))
        self.answeredAt = Date(timeIntervalSince1970: answeredAt.timeIntervalSince1970.rounded(.down))
        self.question = question; self.pages = pages; self.answer = answer; self.model = model
    }
}
