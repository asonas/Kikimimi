import Foundation
import Testing
@testable import RecorderCore

private func reply(_ nodes: String, previous: IssueGraph? = nil, times: TranscriptTimes? = nil) throws -> IssueGraph {
    try IssueGraph.parse(Data("{\"nodes\":[\(nodes)]}".utf8), extending: previous, saidAt: times)
}
private let lines = TranscriptTimes("[00:00:10] 相手: 最初\n[00:02:00] 自分: 中間\n[00:10:00] 相手: 最後")
private let topic = #"{"id":"t","kind":"topic","text":"公開日"}"#

@Test func mentionTimesFallBackToThePreviousAcceptedNodeThenTheFirstLine() throws {
    let graph = try reply("""
    \(topic),
    {"id":"a","kind":"point","topic":"t","text":"不明","at":"bad"},
    {"id":"b","kind":"point","topic":"t","text":"中間","at":"00:02:00"},
    {"id":"c","kind":"point","topic":"t","text":"創作時刻","at":"00:03:00"},
    {"id":"d","kind":"point","topic":"t","text":"時刻なし"},
    {"id":"e","kind":"point","topic":"t","text":"壊れた時刻","at":"00:99:00"},
    {"id":"f","kind":"point","topic":"t","text":"時刻の型が違う","at":123}
    """, times: lines)
    #expect(graph.nodes.map { $0.mentions.map(\.seconds) } == [[10], [10], [120], [120], [120], [120], [120]])
    #expect(graph.nodes.flatMap(\.mentions).allSatisfy { lines.contains($0.seconds) })
}

@Test func changedDecisionsRetainTheirOldWordsAtTheirOldTimes() throws {
    let before = try reply(topic + #",{"id":"d5","kind":"decision","topic":"t","text":"4月8日に公開する","at":"00:00:10"}"#, times: lines)
    let after = try reply(#"{"id":"d5","kind":"decision","topic":"t","text":"公開を4月22日に変更する","at":"00:10:00"}"#,
                          previous: before, times: lines)
    #expect(after.nodes[1].mentions.map(\.seconds) == [10, 600])
    #expect(IssueOutline(after).markdown == "## 00:00:10 公開日\n- 4月8日に公開する\n## 00:10:00 公開日\n- 公開を4月22日に変更する")
    let repeated = try reply(#"{"id":"d5","kind":"decision","topic":"t","text":"公開を4月22日に変更する","at":"00:10:00"},{"id":"t","kind":"topic","text":"公開予定","summary":"予定を更新した"}"#,
                             previous: after, times: lines)
    #expect(repeated.nodes.map(\.mentions) == after.nodes.map(\.mentions))
    #expect(IssueOutline(repeated).sections.allSatisfy { $0.topic == "公開予定" })
}

@Test func anActionGainsAMentionWhenItsDeadlineBecomesKnownAndKeepsOmittedFields() throws {
    let before = try reply(topic + #",{"id":"a","kind":"action","topic":"t","text":"原稿を書く","who":"森"}"#, times: lines)
    let after = try reply(#"{"id":"a","kind":"action","topic":"t","text":"原稿を書く","due":"木曜","at":"00:10:00"}"#,
                          previous: before, times: lines)
    #expect(after.nodes[1].mentions.map(\.text) == ["原稿を書く（森）", "原稿を書く（森、木曜まで）"])
    let again = try reply(#"{"id":"a","kind":"action","topic":"t","text":"原稿を書く"}"#, previous: after, times: lines)
    #expect(again.nodes[1].mentions == after.nodes[1].mentions)
}

@Test func offlineParsingAndEncodedBytesAndTheBoardIgnoreMentionMetadata() throws {
    let nodes = topic + #",{"id":"d","kind":"decision","topic":"t","text":"公開する","at":"00:02:00"}"#
    let offline = try reply(nodes)
    let live = try reply(nodes, times: lines)
    let noTimes = try reply(nodes, times: TranscriptTimes("時刻のない発言"))
    #expect(offline == noTimes)
    #expect(offline.nodes.allSatisfy { $0.mentions.isEmpty })
    #expect(offline.encoded() == live.encoded())
    #expect(try IssueGraph.parse(live.encoded()) == offline)
    #expect(IssueBoard(offline) == IssueBoard(live))
    #expect(String(decoding: live.encoded(pretty: false), as: UTF8.self) == #"{"edges":[],"nodes":[{"id":"t","kind":"topic","text":"公開日"},{"id":"d","kind":"decision","text":"公開する","topic":"t"}]}"#)
}
