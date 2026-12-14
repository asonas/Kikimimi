import Foundation
import RecorderCore

public protocol BearerTokenSource: Sendable {
    func bearerToken() async throws -> String
}

public enum SummaryError: Error, Sendable, Equatable, LocalizedError {
    case invalidKey
    case signInAgain
    case rateLimited(code: String?)
    case http(status: Int, message: String)
    case responseFailed(String)
    case incompleteStream
    case tooLong
    case invalidStream
    case chatGPT(code: String, param: String?)

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "APIキーが無効です。設定で確認してください"
        case .signInAgain: "再度サインインしてください"
        case .rateLimited(let code): "リクエスト回数または利用量の上限に達しました" + (code.map { "（\($0)）" } ?? "")
        case .http(let status, let message): "APIエラー（\(status)）: \(message)"
        case .responseFailed(let message): "生成に失敗しました: \(message)"
        case .incompleteStream: "応答の受信が完了する前に接続が終了しました"
        case .tooLong: "送る内容が、選んでいるモデルに一度に送れる長さを超えています"
        case .invalidStream: "応答を読み取れませんでした"
        case .chatGPT(let code, let param):
            switch code {
            case "subscription_sharing_usage_limit_exceeded": "ChatGPT プランの利用上限に達しました。chatgpt.com/settings/usage で確認できます。"
            case "subscription_sharing_user_not_eligible": "このアカウントのプランでは使えません（Plus / Pro が対象）。"
            case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": "一時的に使えません。しばらくしてからお試しください。"
            case "subscription_sharing_invalid_user": "再度サインインしてください"
            case "subscription_sharing_unsupported_capability": "未対応の機能が指定されました（\(param ?? "不明なパラメータ")）"
            default: "ChatGPT での生成に失敗しました"
            }
        }
    }

    static func knownError(code: String?, param: String?) -> SummaryError? {
        if code == "context_length_exceeded" { return .tooLong }
        guard let code, ["subscription_sharing_usage_limit_exceeded", "subscription_sharing_user_not_eligible",
                         "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable",
                         "subscription_sharing_invalid_user", "subscription_sharing_unsupported_capability"].contains(code) else { return nil }
        return .chatGPT(code: code, param: param)
    }

    static func httpFailure(status: Int, data: Data, unauthorized: SummaryError = .invalidKey) -> SummaryError {
        let error = try? JSONDecoder().decode(ErrorBody.self, from: data).error
        if let mapped = knownError(code: error?.code, param: error?.param) { return mapped }
        if status == 401 { return unauthorized }
        if status == 429 { return .rateLimited(code: error?.code) }
        return .http(status: status, message: error?.message ?? "応答を確認できませんでした")
    }
}

public struct SummaryHTTPResponse: Sendable {
    public let status: Int
    public let body: AsyncThrowingStream<Data, any Error>
    public let cancel: @Sendable () -> Void

    public init(status: Int, body: AsyncThrowingStream<Data, any Error>, cancel: @escaping @Sendable () -> Void = {}) {
        self.status = status; self.body = body; self.cancel = cancel
    }
}

/// One input item of a Responses request. The request resends the whole conversation on every call (`store: false`), and the
/// API names the content type by who spoke: the user's text is `input_text`, the model's earlier answer is `output_text`.
/// Internal: callers outside RecorderSummary never see how a conversation is encoded.
enum ResponsesMessage: Sendable, Equatable {
    case user(String)
    case assistant(String)

    var item: [String: Any] {
        switch self {
        case .user(let text): ["role": "user", "content": [["type": "input_text", "text": text]]]
        case .assistant(let text): ["role": "assistant", "content": [["type": "output_text", "text": text]]]
        }
    }
}

public struct ResponsesClient: Sendable {
    private let transport: @Sendable (URLRequest) async throws -> SummaryHTTPResponse

    public init(transport: @escaping @Sendable (URLRequest) async throws -> SummaryHTTPResponse) {
        self.transport = transport
    }

    public init(session: URLSession = .shared) {
        self.init { request in
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw SummaryError.invalidStream }
            let (body, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            let reader = Task {
                do {
                    var buffer = Data()
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        buffer.append(byte)
                        if byte == 10 || buffer.count >= 4096 { continuation.yield(buffer); buffer.removeAll(keepingCapacity: true) }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in reader.cancel() }
            return SummaryHTTPResponse(status: response.statusCode, body: body, cancel: { reader.cancel() })
        }
    }

    func request(transcript: String, model: String, token: String,
                 instructions: String = SummaryPrompt.instructions) throws -> URLRequest {
        try request(instructions: instructions, input: [.user(transcript)], model: model, token: token)
    }

    func request(instructions: String, input: [ResponsesMessage], model: String, token: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "instructions": instructions,
            "input": input.map(\.item),
            "store": false, "stream": true
        ])
        return request
    }

    /// The one path every Responses request takes, streaming or not.
    ///
    /// `onText` receives the whole output so far (cumulative, not only the new delta) after every delta, in order, on the
    /// calling task. A caller replaces what it shows instead of appending. Returns the full text once
    /// `response.completed` arrives; failed, incomplete and error events throw instead.
    func respond(instructions: String, input: [ResponsesMessage], model: String, tokenSource: any BearerTokenSource,
                 onText: @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        let token = try await tokenSource.bearerToken()
        try Task.checkCancellation()
        let response = try await transport(request(instructions: instructions, input: input, model: model, token: token))
        defer { response.cancel() }
        return try await withTaskCancellationHandler {
            guard (200..<300).contains(response.status) else {
                var data = Data()
                for try await chunk in response.body { try Task.checkCancellation(); data.append(chunk) }
                throw SummaryError.httpFailure(status: response.status, data: data)
            }
            var parser = SummarySSEParser()
            var output = ""
            for try await chunk in response.body {
                try Task.checkCancellation()
                for event in try parser.append(chunk) {
                    switch event {
                    case .delta(let delta):
                        output += delta
                        onText(output)
                    case .completed: return output
                    }
                }
            }
            try Task.checkCancellation()
            throw SummaryError.incompleteStream
        } onCancel: { response.cancel() }
    }

    public func summarize(transcript: String, model: String, tokenSource: any BearerTokenSource,
                          instructions: String = SummaryPrompt.instructions) async throws -> String {
        try await respond(instructions: instructions, input: [.user(transcript)], model: model, tokenSource: tokenSource,
                          onText: { _ in })
    }

    public func summarize(input: SummaryInput, model: String, tokenSource: any BearerTokenSource) async throws -> String {
        try await summarize(transcript: input.userContent, model: model, tokenSource: tokenSource, instructions: input.instructions)
    }

    /// The issue map of the same input the summary reads: the same message, other instructions, the same five keys.
    public func issueMap(input: SummaryInput, model: String, tokenSource: any BearerTokenSource) async throws -> IssueGraph {
        let text = try await respond(instructions: input.issueMapInstructions, input: [.user(input.userContent)], model: model,
                                     tokenSource: tokenSource, onText: { _ in })
        return try IssueMapReply.graph(from: text)
    }

    /// Asks for the summary, then for its issue map once the summary's text has begun: sent at once, two copies of a long
    /// transcript can pass a low per-minute token limit, and the request refused could be the summary's. From then on
    /// they stream side by side, and the call takes as long as the slower one. The summary goes to `save` as soon as it
    /// is complete, and a failed map never fails it: the map's outcome is the result. When the summary fails, so does
    /// the whole call, and the map is cancelled or never sent.
    public func summarizeWithIssueMap(input: SummaryInput, model: String, tokenSource: any BearerTokenSource,
                                      save: @Sendable (String) async throws -> Void) async throws -> Result<IssueGraph, any Error> {
        let (begun, signal) = AsyncStream<Void>.makeStream()
        async let summary = { () async throws -> String in
            defer { signal.finish() }
            return try await respond(instructions: input.instructions, input: [.user(input.userContent)], model: model,
                                     tokenSource: tokenSource, onText: { _ in signal.yield(); signal.finish() })
        }()
        let requestIssueMap = { @Sendable in
            await Self.outcome { try await self.issueMap(input: input, model: model, tokenSource: tokenSource) }
        }
        // Without any text, the summary ended before it began: it failed, or came back empty
        guard await begun.first(where: { true }) != nil else {
            try await save(summary)
            return await requestIssueMap()
        }
        async let issueMap = requestIssueMap()
        try await save(summary)
        return await issueMap
    }

    private static func outcome<Value: Sendable>(_ body: @Sendable () async throws -> Value) async -> Result<Value, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }
}

private struct APIError: Decodable {
    let message: String?
    let code: String?
    let param: String?
}
private struct ErrorBody: Decodable { let error: APIError }

private struct SummarySSEParser {
    private var line = Data()
    private var data: [String] = []
    private var eventName = ""

    enum Event: Equatable {
        case delta(String)
        case completed
    }

    /// Events in the order they ended in `chunk`. Stops at `.completed`: whatever follows it is not read.
    mutating func append(_ chunk: Data) throws -> [Event] {
        var events: [Event] = []
        for byte in chunk {
            if byte == 10 {
                guard var text = String(data: line, encoding: .utf8) else { throw SummaryError.invalidStream }
                line.removeAll(keepingCapacity: true)
                if text.hasSuffix("\r") { text.removeLast() }
                if text.isEmpty {
                    if let event = try dispatch() {
                        events.append(event)
                        if event == .completed { return events }
                    }
                } else if text.hasPrefix("data:") {
                    var value = String(text.dropFirst(5))
                    if value.hasPrefix(" ") { value.removeFirst() }
                    data.append(value)
                } else if text.hasPrefix("event:") {
                    eventName = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                }
            } else { line.append(byte) }
        }
        return events
    }

    private mutating func dispatch() throws -> Event? {
        defer { data.removeAll(keepingCapacity: true); eventName = "" }
        guard !data.isEmpty else { return nil }
        let payload = data.joined(separator: "\n")
        if payload == "[DONE]" { return nil }
        struct Event: Decodable {
            struct Response: Decodable { let error: APIError? }
            let type: String?
            let delta: String?
            let message: String?
            let code: String?
            let param: String?
            let error: APIError?
            let response: Response?
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(payload.utf8)) else {
            throw SummaryError.invalidStream
        }
        switch event.type ?? eventName {
        case "response.output_text.delta":
            guard let delta = event.delta else { throw SummaryError.invalidStream }
            return .delta(delta)
        case "response.completed": return .completed
        case "response.failed", "error":
            let error = event.response?.error ?? event.error ?? APIError(message: event.message, code: event.code, param: event.param)
            if let mapped = SummaryError.knownError(code: error.code, param: error.param) { throw mapped }
            throw SummaryError.responseFailed(error.message ?? "生成が完了しませんでした")
        case "response.incomplete": throw SummaryError.incompleteStream
        default: break
        }
        return nil
    }
}
