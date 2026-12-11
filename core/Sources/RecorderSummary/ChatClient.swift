import Foundation
import RecorderCore

/// Chat over the Responses API, signed in the way summaries are. The model is the one the caller read from the settings
/// when it made this client, so a turn keeps the model it started with.
public struct ChatClient: ChatResponder {
    private let model: String
    private let tokenSource: any BearerTokenSource
    private let responses: ResponsesClient

    public init(model: String, tokenSource: any BearerTokenSource, responses: ResponsesClient = ResponsesClient()) {
        self.model = model; self.tokenSource = tokenSource; self.responses = responses
    }

    public func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatProgress, any Error> {
        // Every text is the whole answer so far, so a reader that falls behind loses nothing by skipping to the newest
        let (stream, continuation) = AsyncThrowingStream<ChatProgress, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let text = try await responses.respond(
                    instructions: ChatPrompt.instructions, input: ChatPrompt.input(for: request), model: model,
                    tokenSource: tokenSource, onText: { continuation.yield(.text($0)) })
                continuation.yield(.finished(ChatReply(text: text, model: model)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
