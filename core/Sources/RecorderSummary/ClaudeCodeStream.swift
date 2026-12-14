import Foundation

/// Reads the lines `claude -p --output-format stream-json --verbose --include-partial-messages` writes, one at a time,
/// into what happened in the turn. A line of a kind it does not know, or one that is not JSON, says nothing.
///
/// Text is taken from the stream's deltas only: the `assistant` message that follows repeats it whole. A tool call's input
/// is taken from that message, where it comes whole, and not from the stream, where it comes in pieces of JSON.
/// The stream numbers its blocks from 0 in every message, so a block is known by its message and its number together.
struct ClaudeCodeStream {
    enum Item: Sendable, Equatable {
        /// The model answering, as Claude Code names it.
        case model(String)
        case thinkingStarted
        case thinkingText(String)
        case thinkingEnded
        /// Sent when the call starts, with no target yet, and again with it once the model has written the input.
        case toolStarted(id: String, name: String, target: String)
        /// nil: done.
        case toolEnded(id: String, failure: String?)
        /// More of the model's text as it wrote it, sections meant for the app included. Text of a later block in the same
        /// turn starts with a blank line, so a heading at its start is still a line of its own.
        case text(String)
        /// The turn is over.
        case result(Outcome)
    }

    enum Outcome: Sendable, Equatable {
        /// Claude Code's own copy of the final text, when it gave one.
        case answered(String?)
        /// A short reason.
        case failed(String)
    }

    private enum Block { case thinking, text, other }
    private struct BlockKey: Hashable {
        var message: String
        var index: Int
    }

    private var blocks: [BlockKey: Block] = [:]
    private var message = ""
    private var turnHasText = false
    private var separatesNextText = false

    /// The longest reason kept from a failed tool or turn.
    static let reasonLimit = 80

    mutating func items(from line: Data) -> [Item] {
        guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = json["type"] as? String else {
            return []
        }
        switch type {
        case "system":
            guard json["subtype"] as? String == "init", let model = json["model"] as? String else { return [] }
            return [.model(model)]
        case "stream_event":
            guard let event = json["event"] as? [String: Any] else { return [] }
            return items(from: event, message: json["api_message_id"] as? String)
        case "assistant":
            return Self.content(of: json).compactMap { block in
                guard block["type"] as? String == "tool_use", let id = block["id"] as? String else { return nil }
                return .toolStarted(id: id, name: block["name"] as? String ?? "", target: Self.target(block["input"]))
            }
        case "user":
            return Self.content(of: json).compactMap { block in
                guard block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String else { return nil }
                guard block["is_error"] as? Bool == true else { return .toolEnded(id: id, failure: nil) }
                return .toolEnded(id: id, failure: Self.reason(Self.text(of: block["content"])) ?? "")
            }
        case "result":
            let failed = json["is_error"] as? Bool == true || (json["subtype"] as? String).map { $0 != "success" } == true
            let text = json["result"] as? String
            blocks = [:]
            turnHasText = false
            separatesNextText = false
            guard failed else { return [.result(.answered(text))] }
            let reason = Self.reason(text) ?? json["terminal_reason"] as? String ?? json["subtype"] as? String ?? "error"
            return [.result(.failed(reason))]
        default:
            return []
        }
    }

    private mutating func items(from event: [String: Any], message apiMessage: String?) -> [Item] {
        if event["type"] as? String == "message_start" {
            let started = event["message"] as? [String: Any]
            message = started?["id"] as? String ?? ""
            return (started?["model"] as? String).map { [.model($0)] } ?? []
        }
        guard let index = event["index"] as? Int else { return [] }
        let key = BlockKey(message: apiMessage ?? message, index: index)
        switch event["type"] as? String {
        case "content_block_start":
            let block = event["content_block"] as? [String: Any]
            switch block?["type"] as? String {
            case "thinking", "redacted_thinking":
                blocks[key] = .thinking
                return [.thinkingStarted]
            case "text":
                blocks[key] = .text
                if turnHasText { separatesNextText = true }
                return []
            case "tool_use":
                blocks[key] = .other
                guard let id = block?["id"] as? String else { return [] }
                return [.toolStarted(id: id, name: block?["name"] as? String ?? "", target: "")]
            default:
                blocks[key] = .other
                return []
            }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            switch delta?["type"] as? String {
            case "thinking_delta":
                guard let text = delta?["thinking"] as? String, !text.isEmpty else { return [] }
                return [.thinkingText(text)]
            case "text_delta":
                guard let text = delta?["text"] as? String, !text.isEmpty else { return [] }
                defer { turnHasText = true; separatesNextText = false }
                return [.text(separatesNextText ? "\n\n" + text : text)]
            default:
                return []
            }
        case "content_block_stop":
            return blocks.removeValue(forKey: key) == .thinking ? [.thinkingEnded] : []
        default:
            return []
        }
    }

    private static func content(of json: [String: Any]) -> [[String: Any]] {
        (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
    }

    /// What a tool acted on, as a row shows it: the address, file, command or search it was given, else its first text
    /// argument. Keys are read in sorted order for the last case, because JSON objects come back without theirs.
    private static func target(_ input: Any?) -> String {
        guard let input = input as? [String: Any] else { return "" }
        for key in ["url", "file_path", "command", "pattern", "query"] {
            if let value = input[key] as? String { return value }
        }
        return input.keys.sorted().lazy.compactMap { input[$0] as? String }.first ?? ""
    }

    /// A tool result's content: one string, or text blocks.
    private static func text(of content: Any?) -> String? {
        if let text = content as? String { return text }
        let blocks = content as? [[String: Any]] ?? []
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    /// The first line that says something, cut to `reasonLimit` characters.
    private static func reason(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        return line.count > reasonLimit ? String(line.prefix(reasonLimit - 1)) + "…" : line
    }
}
