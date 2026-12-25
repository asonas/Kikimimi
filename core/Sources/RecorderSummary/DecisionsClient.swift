import Foundation

public enum DecisionsError: Error, Sendable, Equatable, LocalizedError {
    case invalidKey
    case rateLimited
    case http(status: Int, message: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "OpenAIのAPIキーが無効です。設定で確認してください"
        case .rateLimited: "OpenAI Decisions APIのリクエスト回数の上限に達しました"
        case .http(let status, let message): "OpenAI Decisions APIエラー（\(status)）: \(message)"
        case .invalidResponse: "OpenAI Decisions APIの応答を読み取れませんでした"
        }
    }
}

/// Asks OpenAI's Decisions API the same question as `JevClient`, as a predicate, with an OpenAI API key.
public struct DecisionsClient: Sendable {
    static let url = URL(string: "https://api.openai.com/v1/decisions")!
    /// The only model the Decisions API accepts.
    static let model = "gpt-6-luna"
    private let transport: @Sendable (URLRequest) async throws -> (status: Int, body: Data)

    public init(transport: @escaping @Sendable (URLRequest) async throws -> (status: Int, body: Data)) {
        self.transport = transport
    }

    public init(session: URLSession = .shared) {
        self.init { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw DecisionsError.invalidResponse }
            return (response.statusCode, data)
        }
    }

    func request(previousSummary: String, newLines: String, token: String) throws -> URLRequest {
        var request = URLRequest(url: Self.url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": Self.model,
            "input": "<previous_summary>\n\(previousSummary)\n</previous_summary>\n\n<new_lines>\n\(newLines)\n</new_lines>",
            "questions": [[
                "type": "predicate",
                "name": "changed",
                "instructions": "new_lines は、previous_summary を書いた後に続いた会議の発言である。previous_summary は、話された事を、時刻と話題の見出しごとに、話された順に並べた要点である。new_lines を反映するには、previous_summary に要点を書き足すか、書き直す必要がある。新しい話題、決定、結論、未決の論点、次の作業、その取り消しや変更が new_lines に含まれる時は真。相づち、繰り返し、雑談、既に要約にある内容の言い換えだけの時は偽。",
            ]],
        ])
        return request
    }

    /// Probability, 0 to 1, that `newLines` change `previousSummary` enough to write it again.
    public func changed(previousSummary: String, newLines: String, tokenSource: any BearerTokenSource) async throws -> Double {
        let token = try await tokenSource.bearerToken()
        try Task.checkCancellation()
        let (status, body) = try await transport(request(previousSummary: previousSummary, newLines: newLines, token: token))
        switch status {
        case 200..<300: break
        case 401: throw DecisionsError.invalidKey
        case 429: throw DecisionsError.rateLimited
        default:
            let message = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])
                .flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
            throw DecisionsError.http(status: status, message: message ?? "応答を確認できませんでした")
        }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let answer = (object["answers"] as? [[String: Any]])?.first else { throw DecisionsError.invalidResponse }
        // A refused check counts as no change: the pending lines are offered again with the next ones,
        // and the size limit still forces a rewrite, so one refusal does not stop the summary for the call.
        if answer["type"] as? String == "refusal" { return 0 }
        guard answer["type"] as? String == "predicate",
              let number = answer["probability"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              case let probability = number.doubleValue, (0...1).contains(probability) else { throw DecisionsError.invalidResponse }
        return probability
    }
}
