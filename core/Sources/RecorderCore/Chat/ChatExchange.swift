import Foundation

/// Only the live chat uses the reason, to explain what the person can do about an unread link.
public enum PageReadFailure: String, Sendable, Codable {
    case loginRequired, accessDenied, notFound, timedOut, unsupportedFormat, tooLarge, unavailable, disabled, unknown
}

/// A URL the user pasted in a question. `text` nil: the page was not fetched (setting off, failure, not html or plain
/// text); the URL itself was still sent.
public struct ChatPage: Sendable, Equatable, Codable {
    public let url: URL
    public let title: String?
    public let text: String?
    /// For the current turn only. Keep the existing page format on disk.
    public private(set) var failure: PageReadFailure? = nil
    private enum CodingKeys: CodingKey { case url, title, text }

    public init(url: URL, title: String? = nil, text: String? = nil, failure: PageReadFailure? = nil) {
        self.url = url; self.title = title; self.text = text
        self.failure = text == nil ? failure : nil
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
    /// What the user saw. Never holds the proposal section, so the history sent back to the model does not either.
    public let answer: String
    public let model: String
    /// As the model proposed them. Values edited on the card go to the vocabulary only, and whether one was added is
    /// read from the vocabulary.
    public let proposals: [VocabularyProposal]

    /// The dates are cut to whole seconds, which is all the file keeps, so an exchange equals itself read back.
    public init(id: UUID, askedAt: Date, answeredAt: Date, question: String, pages: [ChatPage], answer: String, model: String,
                proposals: [VocabularyProposal] = []) {
        self.id = id
        self.askedAt = Date(timeIntervalSince1970: askedAt.timeIntervalSince1970.rounded(.down))
        self.answeredAt = Date(timeIntervalSince1970: answeredAt.timeIntervalSince1970.rounded(.down))
        self.question = question; self.pages = pages; self.answer = answer; self.model = model; self.proposals = proposals
    }

    private enum CodingKeys: String, CodingKey { case id, askedAt, answeredAt, question, pages, answer, model, proposals }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try container.decode(UUID.self, forKey: .id),
                  askedAt: try container.decode(Date.self, forKey: .askedAt),
                  answeredAt: try container.decode(Date.self, forKey: .answeredAt),
                  question: try container.decode(String.self, forKey: .question),
                  pages: try container.decode([ChatPage].self, forKey: .pages),
                  answer: try container.decode(String.self, forKey: .answer),
                  model: try container.decode(String.self, forKey: .model),
                  // Losing the cards is better than skipping the question and answer with them
                  proposals: (try? container.decodeIfPresent([VocabularyProposal].self, forKey: .proposals)) ?? [])
    }
}
