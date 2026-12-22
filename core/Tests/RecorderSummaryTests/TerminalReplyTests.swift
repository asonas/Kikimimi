import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

@Suite struct TerminalReplyTests {
    @Test func onlyTheAnswerIsVisibleAndEachSourceAppearsOnceInReadingOrder() {
        let reply = TerminalReply("""
            来週の金曜です。

            - 担当は田中さんです。

            ## 読んだ資料
            {"title":" 日程表 ","url":"https://example.org/posts/1?a=1&b=2"}
            {"title":"会議のノート","url":null}
            {"title":"日程表の別名","url":"https://example.org/posts/1?a=1&b=2"}
            {"title":"会議のノート","url":null}
            {"title":"担当者","url":"http://example.org/posts/2"}

            ## 入力の扱い
            メモとして残す
            """)
        #expect(reply.answer == "来週の金曜です。\n\n- 担当は田中さんです。")
        #expect(reply.keepsInput)
        #expect(reply.sources == [
            AgentSource(title: "日程表", url: URL(string: "https://example.org/posts/1?a=1&b=2")),
            AgentSource(title: "会議のノート", url: nil),
            AgentSource(title: "担当者", url: URL(string: "http://example.org/posts/2")),
        ])
    }

    @Test func eitherSectionCanBeMissingOrComeFirst() {
        let old = TerminalReply("回答\n\n## 入力の扱い\n- **メモとして残す**。")
        #expect(old.answer == "回答")
        #expect(old.keepsInput)
        #expect(old.sources.isEmpty)

        let sources = "  ## 読んだ資料  \r\n{\"title\":\"ノート\",\"url\":null}"
        let alone = TerminalReply("回答\r\n\(sources)\r\nメモとして残す")
        #expect(alone.answer == "回答")
        #expect(!alone.keepsInput)
        #expect(alone.sources == [AgentSource(title: "ノート", url: nil)])

        let reversed = TerminalReply("回答\r\n## 入力の扱い\r\n残さない\r\n\(sources)")
        #expect(reversed.answer == "回答")
        #expect(!reversed.keepsInput)
        #expect(reversed.sources == alone.sources)
    }

    @Test func badLinesAndUnsafeLinksAreDroppedWithoutLosingTheNextSource() {
        let reply = TerminalReply("""
            回答
            ## 読んだ資料
            - 不明
            {"title":"不完全"}
            {"title":"  ","url":null}
            {"title":"改行\\nあり","url":null}
            {"title":"\(String(repeating: "長", count: 121))","url":null}
            {"title":"大きすぎる","url":"https://example.org/\(String(repeating: "a", count: 4096))"}
            {"title":"ローカル","url":"file:///tmp/note"}
            {"title":"不正","url":"javascript:void(0)"}
            {"title":"相対","url":"/path"}
            {"title":"ホストなし","url":"https:///page"}
            {"title":"認証情報","url":"https://user:pass@example.org/post"}
            {"title":"利用者名","url":"https://user@example.org/post"}
            {"title":"最後の資料","url":null}
            ## 入力の扱い
            残さない
            {"title":"別の節","url":null}
            """)
        #expect(reply.answer == "回答")
        #expect(!reply.keepsInput)
        #expect(reply.sources == [AgentSource(title: "最後の資料", url: nil)])
    }

    @Test func theLimitCountsDistinctValidSourcesAndDoesNotLoseTheMemoDecision() {
        let lines = (0...ChatURLs.limit).map { "{\"title\":\"資料\($0)\",\"url\":null}" }.joined(separator: "\n")
        let reply = TerminalReply("回答\n## 読んだ資料\n不正\n\(lines)\n## 入力の扱い\nメモとして残す")
        #expect(reply.sources.map(\.title) == (0..<ChatURLs.limit).map { "資料\($0)" })
        #expect(reply.keepsInput)
    }
}
