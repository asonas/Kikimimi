import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

// What the model writes for the live map, against the real Responses API: a fictional meeting fed one update at a
// time, as the live summary sends it. Checks what the topic cards need (a summary on every topic, labels that are
// short words and not the three fixed kinds, the talk's return to an earlier topic) and prints the cards to read.
//
//   IR_INTEGRATION=1 OPENAI_API_KEY=sk-... mise run test --filter LiveIssueMapModelTests
//   IR_SUMMARY_MODEL=<model> to try another model than the app's default.

private struct EnvironmentKey: BearerTokenSource {
    func bearerToken() async throws -> String { ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? "" }
}

/// Four updates. The talk goes リリース日 → 問い合わせ対応 → back to リリース日 → 告知.
private let updates = [
    """
    相手: 今日はまずリリース日の話からさせてください。当初は2月10日の予定でした。
    相手: ただ同期機能の競合解決のテストがまだ半分しか終わっていません。
    自分: 10日に間に合わせるのは厳しいということですね。延ばすならどのくらいですか。
    相手: 1週間あれば終わる見込みです。審査にも1週間かかるので、そこも含めてです。
    """,
    """
    自分: その前に、問い合わせ対応の体制も確認したいです。今は返信に平均2日かかっていますよね。
    相手: はい、月曜と金曜に問い合わせが集中しています。夜の問い合わせは翌朝まで誰も見ていません。
    自分: 繁忙期だけ臨時で人を増やすかは、今日は決めきれないですね。
    相手: まずは返信の目標を1営業日以内にしましょう。宮下さんが件数を週ごとに集計します。
    """,
    """
    自分: リリース日に戻ります。1週間延ばして2月17日にする、で決めてよいですか。
    相手: はい、17日にしましょう。ただ延期を先に告知すると問い合わせが増える心配があります。
    自分: それは告知の話で決めましょう。
    """,
    """
    相手: 告知ですが、ブログで先に出すか、リリース時にまとめて出すかです。
    自分: 先に出す方が誠実だと思いますが、問い合わせ対応の負荷が気になります。
    相手: どちらにするかは来週までに決めます。告知文の下書きは戸田さんが2月3日までに用意します。
    """,
]

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct LiveIssueMapModelTests {
    @Test func theModelWritesWhatTheTopicCardsNeed() async throws {
        let model = ProcessInfo.processInfo.environment["IR_SUMMARY_MODEL"] ?? Settings().summaryModel
        let client = ResponsesClient()
        var graph: IssueGraph?
        var sent = ""
        for (index, update) in updates.enumerated() {
            let lines = update.split(separator: "\n").enumerated().map { offset, line in
                "[\(TranscriptTimestamp.format(Double(index * 300 + offset * 40)))] \(line)"
            }.joined(separator: "\n")
            sent += lines + "\n"
            graph = try await client.updateIssueMap(previous: graph, newLines: lines, earlier: nil, model: model,
                                                    tokenSource: EnvironmentKey())
            print("--- after update \(index + 1)")
            print(String(decoding: graph!.encoded(), as: UTF8.self))
            let outline = IssueOutline(graph!)
            print(outline.markdown)
            let times = TranscriptTimes(sent)
            #expect(outline.sections.allSatisfy { times.contains($0.seconds) })
        }
        let board = IssueBoard(try #require(graph))
        print("--- cards (\(model))")
        print("flow: " + board.flow.compactMap { id in board.topics.first { $0.id == id }?.title }.joined(separator: " > "))
        for topic in board.topics {
            print("[\(topic.title)] visits \(topic.visits): \(topic.summary ?? "(no summary)")")
            for item in topic.items { print("  \(item.badge) \(item.text)") }
            print("  points \(topic.points.count)")
        }

        #expect(board.topics.count >= 3)
        #expect(board.topics.allSatisfy { $0.summary != nil }, "every topic has a summary")
        let labels = board.topics.flatMap(\.items).compactMap { if case .note(let label) = $0.kind { label } else { nil } }
        #expect(labels.allSatisfy { $0.count <= 6 && !["未決", "決定", "作業"].contains($0) }, "labels: \(labels)")
        // The talk has 4 stretches, one of them a return. More returns than that mean the model reordered a reply, which
        // would mark a topic it did not come back to
        #expect(board.topics.contains { $0.visits > 1 }, "the talk came back to a topic")
        #expect(board.flow.count <= 5, "flow: \(board.flow.map(\.rawValue))")
    }
}
