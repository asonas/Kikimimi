import Foundation

public enum JevError: Error, Sendable, Equatable, LocalizedError {
    case invalidKey
    case rateLimited
    case http(status: Int, message: String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "JevのAPIキーが無効です。設定で確認してください"
        case .rateLimited: "Jevのリクエスト回数の上限に達しました"
        case .http(let status, let message): "Jev APIエラー（\(status)）: \(message)"
        case .invalidResponse: "Jevの応答を読み取れませんでした"
        }
    }
}

/// Asks TypeSafe's Jev a yes/no question (a noul) about whether new lines of a conversation change its summary.
public struct JevClient: Sendable {
    static let url = URL(string: "https://api.typesafe.ai/v1/systemone")!
    private let transport: @Sendable (URLRequest) async throws -> (status: Int, body: Data)

    public init(transport: @escaping @Sendable (URLRequest) async throws -> (status: Int, body: Data)) {
        self.transport = transport
    }

    public init(session: URLSession = .shared) {
        self.init { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw JevError.invalidResponse }
            return (response.statusCode, data)
        }
    }

    func request(previousSummary: String, newLines: String, token: String) throws -> URLRequest {
        var request = URLRequest(url: Self.url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "jev-latest",
            "state": ["previous_summary": previousSummary, "new_lines": newLines],
            "questions": ["changed": [
                "type": "noul",
                "instructions": "new_lines は、previous_summary を書いた後に続いた会議の発言である。previous_summary は、話された事を、時刻と話題の見出しごとに、話された順に並べた要点である。new_lines を反映するには、previous_summary に要点を書き足すか、書き直す必要がある。",
                "criteria": [
                    "true": "新しい話題、決定、結論、未決の論点、次の作業、その取り消しや変更が new_lines に含まれる",
                    "false": "相づち、繰り返し、雑談、既に要約にある内容の言い換えだけである",
                ],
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
        case 401: throw JevError.invalidKey
        case 429: throw JevError.rateLimited
        default:
            let message = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]).flatMap { $0["detail"] as? String }
            throw JevError.http(status: status, message: message ?? "応答を確認できませんでした")
        }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let answers = object["answers"] as? [String: Any], let changed = answers["changed"] as? [String: Any],
              let number = changed["noul"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              case let noul = number.doubleValue, (0...1).contains(noul) else { throw JevError.invalidResponse }
        return noul
    }
}
