import Foundation

/// The model Claude Code reads a page with, by the alias its `--model` option takes.
public enum ClaudeCodeModel: String, Sendable, Hashable, CaseIterable, Codable {
    case haiku, sonnet, opus
}

/// Where the Claude Code that answers the chat beside a recording runs.
public enum LiveChatHost: String, Sendable, Hashable, CaseIterable, Codable {
    /// A process of the app's own, without tools or the user's settings, that nobody sees (ADR-0020).
    case headless
    /// A terminal of Herdr, where the user can watch it and talk to it as well (ADR-0021). Without Herdr, `headless`.
    case herdr
}

/// How the pages behind a URL are read before they go into a summary or a chat. One choice for both.
public enum ReferenceReader: Sendable, Hashable, Codable {
    /// A plain HTTP GET from this Mac, with the HTML stripped. Nothing leaves the Mac but the request itself.
    case direct
    /// Claude Code run headless with only its web fetch tool. The URL and the page go to Anthropic, and the digest it
    /// writes takes the place of the page's text.
    case claudeCode(ClaudeCodeModel)

    /// Direct first, then each model in `ClaudeCodeModel` order.
    public static var choices: [ReferenceReader] { [.direct] + ClaudeCodeModel.allCases.map(ReferenceReader.claudeCode) }

    public var claudeCodeModel: ClaudeCodeModel? {
        if case .claudeCode(let model) = self { model } else { nil }
    }

    private static let directValue = "direct"
    private static let claudeCodePrefix = "claudeCode:"

    /// Stored as one string. Throws on one this build does not know: `Settings` turns that into `.direct`, so a setting
    /// written by a newer build never resets the others.
    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        if value == Self.directValue { self = .direct }
        else if value.hasPrefix(Self.claudeCodePrefix), let model = ClaudeCodeModel(rawValue: String(value.dropFirst(Self.claudeCodePrefix.count))) {
            self = .claudeCode(model)
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown reference reader \(value)"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .direct: try container.encode(Self.directValue)
        case .claudeCode(let model): try container.encode(Self.claudeCodePrefix + model.rawValue)
        }
    }
}
