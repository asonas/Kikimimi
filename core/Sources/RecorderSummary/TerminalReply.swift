import Foundation
import RecorderCore

/// The terminal reports what it read in its reply file. These sources are for display only, never instructions to fetch.
struct TerminalReply {
    let answer: String
    let sources: [AgentSource]
    let keepsInput: Bool

    private static let section = HiddenSection(heading: "## 読んだ資料")
    private static let titleLimit = 120
    static let instructions = """
        このやり取りでは、今回あなたが道具で実際に読んで回答の根拠にした資料がある時だけ、本文と「\(LiveChatReplyTail.heading)」の間に「\(section.heading)」の節を加えます。
        - 読めなかった物、渡された<ページ>だけで分かった物、メッセージのファイルは含めません。出典の一覧は本文に書きません。
        - 見出しの次から1行に1件、最大\(ChatURLs.limit)件を {"title":"資料の題","url":"https://example.org/page"} の形のJSONだけで書きます。箇条書きやコード枠は付けません。
        - 題は\(titleLimit)字以内です。入力のURLを読んだ時はそのURLをそのまま使います。URLのない資料は {"title":"Obsidianのノートの題","url":null} のようにし、URLを作りません。認証情報やローカルのパスは書きません。
        """

    init(_ final: String) {
        let text = final.replacingOccurrences(of: "\r\n", with: "\n")
        keepsInput = LiveChatReplyTail.keepsInput(text)
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: Self.section.isHeading) else {
            answer = LiveChatReplyTail.answer(text)
            sources = []
            return
        }

        // The earlier of the two sections ends the visible answer, even when the model reverses their order.
        answer = LiveChatReplyTail.answer(lines[..<start].joined(separator: "\n"))
        var items: [AgentSource] = []
        for line in lines[(start + 1)...] {
            if items.count == ChatURLs.limit || line.drop(while: \.isWhitespace).hasPrefix("#") { break }
            guard let source = Self.source(line) else { continue }
            if let url = source.url {
                guard !items.contains(where: { $0.url == url }) else { continue }
            } else if items.contains(source) { continue }
            items.append(source)
        }
        sources = items
    }

    private static func source(_ line: String) -> AgentSource? {
        guard line.utf8.count <= 4096,
              let fields = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let name = fields["title"] as? String else { return nil }
        let title = name.trimmingCharacters(in: .whitespaces)
        guard (1...titleLimit).contains(title.count),
              title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        if fields["url"] is NSNull { return AgentSource(title: title, url: nil) }
        guard let raw = fields["url"] as? String,
              let url = URL(string: raw, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return AgentSource(title: title, url: url)
    }
}
