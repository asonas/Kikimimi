import Foundation
import Testing
@testable import RecorderSummary

private struct TestToken: BearerTokenSource {
    func bearerToken() async throws -> String { "test-token-never-sent" }
}

private func body(_ chunks: [Data]) -> AsyncThrowingStream<Data, any Error> {
    AsyncThrowingStream { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
    }
}

private func client(_ text: String, status: Int = 200, byteByByte: Bool = false) -> ResponsesClient {
    let chunks = byteByByte ? Array(text.utf8).map { Data([$0]) } : [Data(text.utf8)]
    return ResponsesClient { _ in SummaryHTTPResponse(status: status, body: body(chunks)) }
}

private let delta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"日本語の要約\"}\n\n"
private let completed = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"error\":null}}\n\n"

@Test func summaryRequestHasOnlyAllowedFieldsAndUserTranscript() throws {
    let client = client("")
    let request = try client.request(transcript: "面接の原文", model: "gpt-6.1-sol", token: "fake-token")
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let data = try #require(request.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(json.keys) == ["model", "instructions", "input", "store", "stream"])
    #expect(json["model"] as? String == "gpt-6.1-sol")
    #expect(json["instructions"] as? String == SummaryPrompt.instructions)
    #expect(json["store"] as? Bool == false)
    #expect(json["stream"] as? Bool == true)
    for key in ["temperature", "top_p", "max_output_tokens", "metadata", "user", "previous_response_id",
                "truncation", "background", "conversation", "prompt", "safety_identifier"] { #expect(json[key] == nil) }
    let input = try #require(json["input"] as? [[String: Any]])
    #expect(input.count == 1)
    #expect(input.first?["role"] as? String == "user")
    let content = try #require(input.first?["content"] as? [[String: String]])
    #expect(content == [["type": "input_text", "text": "面接の原文"]])
}

@Test func summaryJoinsDeltasAndRequiresCompletedAcrossEveryUTF8ChunkBoundary() async throws {
    let stream = ": heartbeat\r\n\r\n" + delta
        + "event: response.output_text.delta\r\ndata: {\"delta\":\"です。\"}\r\n\r\n" + completed
    for split in [false, true] {
        let result = try await client(stream, byteByByte: split).summarize(transcript: "input", model: "test", tokenSource: TestToken())
        #expect(result == "日本語の要約です。")
    }
}

@Test func summaryFailedAndErrorEventsRejectPartialText() async throws {
    for terminal in [
        "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"failed\",\"code\":\"server_error\"}}}\n\n",
        "event: error\ndata: {\"type\":\"error\",\"message\":\"failed\",\"code\":\"server_error\"}\n\n"
    ] {
        await #expect(throws: SummaryError.responseFailed("failed")) {
            try await client(delta + terminal, byteByByte: true).summarize(transcript: "input", model: "test", tokenSource: TestToken())
        }
    }
}

@Test func summaryRejectsMissingCompletedIncompleteAndMalformedStreams() async throws {
    for text in ["", delta, delta + "data: [DONE]\n\n", delta + "data: {\"type\":\"response.completed\"}",
                 delta + "data: {\"type\":\"response.incomplete\"}\n\n"] {
        await #expect(throws: SummaryError.incompleteStream) {
            try await client(text).summarize(transcript: "input", model: "test", tokenSource: TestToken())
        }
    }
    await #expect(throws: SummaryError.invalidStream) {
        try await client(delta + "data: invalid json\n\n").summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
}

@Test func summaryMapsHTTPAuthenticationLimitsAndGenericErrors() async throws {
    await #expect(throws: SummaryError.invalidKey) {
        try await client("{}", status: 401).summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
    await #expect(throws: SummaryError.chatGPT(code: "subscription_sharing_usage_limit_exceeded", param: nil)) {
        try await client(#"{"error":{"message":"limit","code":"subscription_sharing_usage_limit_exceeded"}}"#, status: 429)
            .summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
    await #expect(throws: SummaryError.http(status: 503, message: "unavailable")) {
        try await client(#"{"error":{"message":"unavailable","code":"server_error"}}"#, status: 503)
            .summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
}

@Test func summaryMapsChatGPTSubscriptionCodesForHTTPAndFailedStream() async throws {
    for (code, status) in [("subscription_sharing_usage_limit_exceeded", 429), ("subscription_sharing_user_not_eligible", 403),
                           ("subscription_sharing_usage_unavailable", 503), ("subscription_sharing_user_unavailable", 503),
                           ("subscription_sharing_invalid_user", 401), ("subscription_sharing_unsupported_capability", 400)] {
        let error = ["code": code, "message": "failure", "param": "tools"]
        let data = try JSONSerialization.data(withJSONObject: ["error": error])
        let http = ResponsesClient { _ in SummaryHTTPResponse(status: status, body: body([data])) }
        let expected = SummaryError.chatGPT(code: code, param: "tools")
        await #expect(throws: expected) { try await http.summarize(transcript: "input", model: "test", tokenSource: TestToken()) }
        let event = try JSONSerialization.data(withJSONObject: ["type": "response.failed", "response": ["error": error]])
        let stream = client(delta + "data: " + String(decoding: event, as: UTF8.self) + "\n\n")
        await #expect(throws: expected) { try await stream.summarize(transcript: "input", model: "test", tokenSource: TestToken()) }
        if code == "subscription_sharing_unsupported_capability" { #expect(expected.localizedDescription.contains("tools")) }
    }
}

@Test func summaryTransportReceivesBearerFromSourceAndCancellationRejectsResult() async throws {
    let client = ResponsesClient { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token-never-sent")
        return SummaryHTTPResponse(status: 200, body: body([Data((delta + completed).utf8)]))
    }
    #expect(try await client.summarize(transcript: "input", model: "test", tokenSource: TestToken()) == "日本語の要約")
    let started = StreamStarted()
    let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
    continuation.yield(Data(delta.utf8))
    let stalled = ResponsesClient { _ in
        await started.signal()
        return SummaryHTTPResponse(status: 200, body: stream, cancel: {
            continuation.finish(throwing: CancellationError())
        })
    }
    let task = Task {
        try await stalled.summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
    await started.wait()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

private actor StreamStarted {
    private var signalled = false
    private var continuation: CheckedContinuation<Void, Never>?
    func signal() { signalled = true; continuation?.resume(); continuation = nil }
    func wait() async {
        if signalled { return }
        await withCheckedContinuation { continuation = $0 }
    }
}

private func requestJSON(_ request: URLRequest) throws -> [String: Any] {
    let data = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func requestWithSeveralInputItemsKeepsTheFiveTopLevelKeys() throws {
    let request = try client("").request(
        instructions: "指示", input: [.user("質問1"), .assistant("回答1"), .user("質問2")], model: "gpt-6.1-sol", token: "fake-token")
    let json = try requestJSON(request)
    #expect(Set(json.keys) == ["model", "instructions", "input", "store", "stream"])
    #expect(json["instructions"] as? String == "指示")
    #expect(json["store"] as? Bool == false)
    #expect(json["stream"] as? Bool == true)
    let input = try #require(json["input"] as? [[String: Any]])
    #expect(input.map { $0["role"] as? String } == ["user", "assistant", "user"])
}

@Test func assistantItemEncodesAsOutputTextAndUserItemAsInputText() throws {
    let request = try client("").request(
        instructions: "指示", input: [.user("質問"), .assistant("回答")], model: "test", token: "fake-token")
    let json = try requestJSON(request)
    let input = try #require(json["input"] as? [[String: Any]])
    #expect(input.count == 2)
    #expect(input[0]["content"] as? [[String: String]] == [["type": "input_text", "text": "質問"]])
    #expect(input[1]["role"] as? String == "assistant")
    #expect(input[1]["content"] as? [[String: String]] == [["type": "output_text", "text": "回答"]])
}

private final class Recorded<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func append(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

private func respondOnce(_ client: ResponsesClient, onText: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
    try await client.respond(instructions: "指示", input: [.user("質問")], model: "test", tokenSource: TestToken(), onText: onText)
}

@Test func respondSendsEveryInputItemInOneRequestWithTheFiveKeys() async throws {
    let requests = Recorded<URLRequest>()
    let client = ResponsesClient { request in
        requests.append(request)
        return SummaryHTTPResponse(status: 200, body: body([Data((delta + completed).utf8)]))
    }
    let text = try await client.respond(
        instructions: "指示", input: [.user("質問1"), .assistant("回答1"), .user("質問2")],
        model: "test", tokenSource: TestToken(), onText: { _ in })
    #expect(text == "日本語の要約")
    let sent = try #require(requests.all.first)
    #expect(requests.all.count == 1)
    let json = try requestJSON(sent)
    #expect(Set(json.keys) == ["model", "instructions", "input", "store", "stream"])
    let input = try #require(json["input"] as? [[String: Any]])
    #expect(input.map { $0["role"] as? String } == ["user", "assistant", "user"])
}

@Test func respondReportsCumulativeTextInOrderWhateverTheChunking() async throws {
    let stream = ": heartbeat\r\n\r\n" + delta
        + "event: response.output_text.delta\r\ndata: {\"delta\":\"です。\"}\r\n\r\n"
        + "data: {\"type\":\"response.output_text.delta\",\"delta\":\"𠮷野家\"}\n\n" + completed
    let expected = ["日本語の要約", "日本語の要約です。", "日本語の要約です。𠮷野家"]
    let bytes = Array(stream.utf8)
    for size in [1, 2, 3, 5, 7, bytes.count] {
        let chunks = stride(from: 0, to: bytes.count, by: size).map { Data(bytes[$0..<min($0 + size, bytes.count)]) }
        if size <= 2 { #expect(chunks.contains { String(data: $0, encoding: .utf8) == nil }, "size \(size) splits inside a character") }
        let snapshots = Recorded<String>()
        let result = try await respondOnce(ResponsesClient { _ in SummaryHTTPResponse(status: 200, body: body(chunks)) },
                                       onText: { snapshots.append($0) })
        #expect(snapshots.all == expected, "chunk size \(size)")
        #expect(result == expected.last)
    }
}

@Test func respondDeliversTextBeforeAFailureSurfaces() async throws {
    let failed = "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"failed\",\"code\":\"server_error\"}}}\n\n"
    let snapshots = Recorded<String>()
    await #expect(throws: SummaryError.responseFailed("failed")) {
        try await respondOnce(client(delta + failed, byteByByte: true), onText: { snapshots.append($0) })
    }
    #expect(snapshots.all == ["日本語の要約"])
}

@Test func contextLengthExceededMapsToTooLongForTheHTTPBodyAndForFailedAndErrorEvents() async throws {
    let error = #"{"message":"too long","type":"invalid_request_error","code":"context_length_exceeded","param":"input"}"#
    await #expect(throws: SummaryError.tooLong) {
        try await respondOnce(client(#"{"error":\#(error)}"#, status: 400))
    }
    for terminal in [
        #"data: {"type":"response.failed","response":{"error":\#(error)}}"# + "\n\n",
        #"event: error"# + "\n" + #"data: {"type":"error","code":"context_length_exceeded","message":"too long"}"# + "\n\n"
    ] {
        await #expect(throws: SummaryError.tooLong) {
            try await respondOnce(client(delta + terminal, byteByByte: true))
        }
    }
    await #expect(throws: SummaryError.tooLong) {
        try await client(#"{"error":\#(error)}"#, status: 400).summarize(transcript: "input", model: "test", tokenSource: TestToken())
    }
}

@Test func otherInvalidRequestsStayGenericHTTPErrors() async throws {
    await #expect(throws: SummaryError.http(status: 400, message: "bad")) {
        try await respondOnce(client(#"{"error":{"message":"bad","code":"invalid_value"}}"#, status: 400))
    }
}

@Test func errorDescriptionsDoNotNameASummary() {
    let errors: [SummaryError] = [
        .invalidKey, .signInAgain, .rateLimited(code: nil), .rateLimited(code: "rate_limit_exceeded"),
        .http(status: 503, message: "unavailable"), .responseFailed("failed"), .incompleteStream, .tooLong, .invalidStream,
        .chatGPT(code: "subscription_sharing_usage_limit_exceeded", param: nil),
        .chatGPT(code: "subscription_sharing_user_not_eligible", param: nil),
        .chatGPT(code: "subscription_sharing_usage_unavailable", param: nil),
        .chatGPT(code: "subscription_sharing_invalid_user", param: nil),
        .chatGPT(code: "subscription_sharing_unsupported_capability", param: "tools"),
        .chatGPT(code: "subscription_sharing_unknown", param: nil)
    ]
    for error in errors {
        let description = error.errorDescription ?? ""
        #expect(!description.isEmpty)
        #expect(!description.contains("要約"), "\(error)")
    }
}

@Test func respondIgnoresWhatFollowsCompleted() async throws {
    let snapshots = Recorded<String>()
    let result = try await respondOnce(client(delta + completed + "data: invalid json\n\n"), onText: { snapshots.append($0) })
    #expect(result == "日本語の要約")
    #expect(snapshots.all == ["日本語の要約"])
}
