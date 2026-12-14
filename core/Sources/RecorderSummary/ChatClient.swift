import Foundation
import RecorderCore

/// Chat over the Responses API, signed in the way summaries are. The model and `fetchesPages` are the ones the caller read
/// from the settings when it made this client, so a turn keeps what it started with.
public struct ChatClient: ChatResponder {
    private let model: String
    private let tokenSource: any BearerTokenSource
    private let fetchesPages: Bool
    private let responses: ResponsesClient
    private let fetcher: any ReferenceReading

    /// `fetchesPages` has no default: forgetting it would read pages the user switched off.
    public init(model: String, tokenSource: any BearerTokenSource, fetchesPages: Bool,
                responses: ResponsesClient = ResponsesClient(), fetcher: any ReferenceReading = ReferenceFetcher()) {
        self.model = model; self.tokenSource = tokenSource; self.fetchesPages = fetchesPages
        self.responses = responses; self.fetcher = fetcher
    }

    /// With `fetchesPages` off the pages come back bare, and nothing is requested.
    public func fetch(_ urls: [URL]) async throws -> [ChatPage] {
        guard fetchesPages else { return urls.map { ChatPage(url: $0) } }
        return try await fetcher.fetch(urls).map { ChatPage(url: $0.url, title: $0.title, text: $0.text) }
    }

    public func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatProgress, any Error> {
        let request = fetchesPages ? request : Self.withoutPageContents(request)
        // Every text is the whole answer so far, so a reader that falls behind loses nothing by skipping to the newest
        let (stream, continuation) = AsyncThrowingStream<ChatProgress, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let text = try await responses.respond(
                    instructions: ChatPrompt.instructions, input: ChatPrompt.input(for: request), model: model,
                    tokenSource: tokenSource, onText: { continuation.yield(.text(ChatReplyParser.visible(streaming: $0))) })
                let (answer, proposals) = ChatReplyParser.split(text)
                continuation.yield(.finished(ChatReply(text: answer, model: model, proposals: proposals)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Pages read while fetching was on are still in the saved exchanges, and in a question kept for a retry. Once it is
    /// off, none of what a page held goes out: its URL does, as the question's own text does.
    private static func withoutPageContents(_ request: ChatRequest) -> ChatRequest {
        func bare(_ pages: [ChatPage]) -> [ChatPage] { pages.map { ChatPage(url: $0.url) } }
        let history = request.history.map {
            ChatExchange(id: $0.id, askedAt: $0.askedAt, answeredAt: $0.answeredAt, question: $0.question, pages: bare($0.pages),
                         answer: $0.answer, model: $0.model, proposals: $0.proposals)
        }
        return ChatRequest(materials: request.materials, vocabulary: request.vocabulary, history: history,
                           question: request.question, pages: bare(request.pages))
    }
}
