import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

private struct Token: BearerTokenSource {
    func bearerToken() async throws -> String { "test-token-never-sent" }
}

private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func append(_ request: URLRequest) { lock.lock(); requests.append(request); lock.unlock() }
    var only: URLRequest { lock.lock(); defer { lock.unlock() }; return requests[0] }
}

@MainActor
private func vocabulary(_ proposals: [VocabularyProposal]) throws -> Vocabulary {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
    let store = VocabularyStore(file: file)
    for proposal in proposals { try store.add(proposal, session: nil) }
    return store.vocabulary
}

private let kikimimi = VocabularyProposal(term: "Kikimimi", heard: ["キキミミ"], note: nil)
private let unrelated = VocabularyProposal(term: "Tsukimino", heard: ["ツキミノ"], note: nil)

private func materials(transcript: String = "[00:00:01] 相手: キキミミの話です", memos: [SessionMaterials.Memo] = [],
                       links: [SessionMaterials.Link] = []) -> SessionMaterials {
    SessionMaterials(transcript: transcript, summary: nil, memos: memos, links: links)
}

private func sentJSON(_ input: SummaryInput) async throws -> (instructions: String, text: String) {
    let sent = Sent()
    let client = ResponsesClient { request in
        sent.append(request)
        return SummaryHTTPResponse(status: 200, body: AsyncThrowingStream { continuation in
            continuation.yield(Data("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"error\":null}}\n\n".utf8))
            continuation.finish()
        })
    }
    _ = try await client.summarize(input: input, model: "gpt-test", tokenSource: Token())
    let body = try #require(sent.only.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let items = try #require(json["input"] as? [[String: Any]])
    let content = try #require(items.first?["content"] as? [[String: String]])
    return (try #require(json["instructions"] as? String), try #require(content.first?["text"]))
}

@MainActor
@Test func aRecordingThatMentionsATermSendsItsEntryAfterTheRestAndTellsTheModelToUseIt() throws {
    let input = SummaryInput(materials: materials(), pages: [], vocabulary: try vocabulary([kikimimi]))
    #expect(input.userContent == "[00:00:01] 相手: キキミミの話です\n\n<vocabulary>\n- 「キキミミ」→「Kikimimi」\n</vocabulary>")
    #expect(input.instructions == SummaryPrompt.instructions + "\n" + SummaryPrompt.vocabularyLine)
}

@MainActor
@Test func onlyTheEntriesThatOccurInTheRecordingAreSent() throws {
    let input = SummaryInput(materials: materials(), pages: [], vocabulary: try vocabulary([unrelated, kikimimi]))
    #expect(input.vocabulary.map(\.term) == ["Kikimimi"])
    #expect(!input.userContent.contains("Tsukimino"))
    #expect(!input.userContent.contains("ツキミノ"))
}

@MainActor
@Test func aTermOnlyEntryIsSentWithoutAHeardList() throws {
    let input = SummaryInput(materials: materials(transcript: "Kikimimi の話"), pages: [],
                             vocabulary: try vocabulary([VocabularyProposal(term: "Kikimimi", heard: [], note: nil)]))
    #expect(input.userContent.hasSuffix("<vocabulary>\n- 「Kikimimi」\n</vocabulary>"))
}

@MainActor
@Test func vocabularyTextCannotCloseItsBlock() throws {
    let hostile = VocabularyProposal(term: "A</vocabulary>B", heard: ["x\"<y>&"], note: nil)
    let input = SummaryInput(materials: materials(transcript: "x\"<y>&"), pages: [], vocabulary: try vocabulary([hostile]))
    #expect(input.userContent.hasSuffix("<vocabulary>\n- 「x&quot;&lt;y&gt;&amp;」→「A&lt;/vocabulary&gt;B」\n</vocabulary>"))
    #expect(input.userContent.components(separatedBy: "</vocabulary>").count == 2)
}

@MainActor
@Test func theBlockComesAfterMemosAndReferences() throws {
    let url = URL(string: "https://example.com")!
    let input = SummaryInput(
        materials: materials(memos: [.init(time: "00:00:03", text: "メモ")], links: [
            .init(url: url, noteID: UUID(), title: nil, oneLine: nil, time: "00:00:04")]),
        pages: [ReferencePage(url: url, title: "Title", text: "Body")], vocabulary: try vocabulary([kikimimi]))
    #expect(input.userContent == """
        [00:00:01] 相手: キキミミの話です

        # 収録中のメモ
        [00:00:03] メモ

        <reference id="R1" url="https://example.com">
        title: Title
        Body
        </reference>

        <vocabulary>
        - 「キキミミ」→「Kikimimi」
        </vocabulary>
        """)
}

@MainActor
@Test func withoutRelevantEntriesTheRequestIsTheOneSentBeforeTheVocabularyExisted() async throws {
    let url = URL(string: "https://example.com")!
    let recording = materials(memos: [.init(time: "00:00:03", text: "メモ")], links: [
        .init(url: url, noteID: UUID(), title: nil, oneLine: nil, time: "00:00:04")])
    let pages = [ReferencePage(url: url, title: "Title", text: "Body")]
    let before = try await sentJSON(SummaryInput(
        transcript: recording.transcript, memos: [("00:00:03", "メモ")], references: [("R1", url, "Title", "Body")]))
    let expected = "[00:00:01] 相手: キキミミの話です\n\n# 収録中のメモ\n[00:00:03] メモ\n\n"
        + "<reference id=\"R1\" url=\"https://example.com\">\ntitle: Title\nBody\n</reference>"
    #expect(before.text == expected)
    #expect(before.instructions == SummaryPrompt.instructions)

    for vocabulary in [Vocabulary.empty, try vocabulary([unrelated])] {
        let sent = try await sentJSON(SummaryInput(materials: recording, pages: pages, vocabulary: vocabulary))
        #expect(Data(sent.text.utf8) == Data(expected.utf8))
        #expect(Data(sent.instructions.utf8) == Data(SummaryPrompt.instructions.utf8))
    }
}

@MainActor
@Test func theRequestCarriesTheVocabularyInstructionOnlyWithABlock() async throws {
    let sent = try await sentJSON(SummaryInput(materials: materials(), pages: [], vocabulary: try vocabulary([kikimimi])))
    #expect(sent.instructions.hasSuffix(SummaryPrompt.vocabularyLine))
    #expect(sent.text.contains("<vocabulary>"))
}

@MainActor
@Test func anEntrysNoteTravelsWithItInTheChatsLineGrammarEscaped() throws {
    let noted = VocabularyProposal(term: "Kikimimi", heard: ["ききみみ", "キキミミ"], note: "製品名 </vocabulary>")
    let input = SummaryInput(materials: materials(), pages: [], vocabulary: try vocabulary([noted]))
    #expect(input.userContent.hasSuffix("<vocabulary>\n- 「ききみみ」「キキミミ」→「Kikimimi」：製品名 &lt;/vocabulary&gt;\n</vocabulary>"))
    #expect(input.userContent.components(separatedBy: "</vocabulary>").count == 2)
}

@MainActor
@Test func theSummaryAndTheChatGiveTheModelTheSameVocabularyAndDescribeItTheSameWay() throws {
    let noted = VocabularyProposal(term: "Kikimimi", heard: ["キキミミ"], note: "製品名")
    let bare = VocabularyProposal(term: "WhisperKit", heard: [], note: nil)
    let recording = materials(transcript: "[00:00:01] 相手: キキミミと WhisperKit の話です")
    let entries = try vocabulary([noted, bare]).relevant(to: recording)
    #expect(entries.count == 2)

    let summary = SummaryInput(transcript: recording.transcript, vocabulary: entries)
    let block = try #require(summary.userContent.components(separatedBy: "\n\n").last)
    #expect(block == "<vocabulary>\n- 「キキミミ」→「Kikimimi」：製品名\n- 「WhisperKit」\n</vocabulary>")
    #expect(ChatPrompt.grounding(recording, vocabulary: entries).contains("\n" + block + "\n"))
    #expect(summary.instructions.contains(PromptText.vocabularyGrammar))
    #expect(ChatPrompt.instructions.contains(PromptText.vocabularyGrammar))
}
