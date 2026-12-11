import Foundation
import Testing
@testable import RecorderCore

private func chatDate(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
private let chatNow = chatDate("2026-11-10T06:30:00Z")

private func chatMeta() -> SessionMeta {
    SessionMeta(id: UUID(uuidString: "00000000-0000-0000-0000-000000000116")!, company: "会社A", title: nil,
                timeZone: "Asia/Tokyo", startedAt: chatDate("2026-11-10T04:00:00Z"),
                app: .init(version: "1", build: "1", os: "test"),
                tracks: .init(me: .init(source: .allSystemAudio, firstSampleHostSeconds: 100,
                                       audio: .init(file: "self", sampleRate: 48_000, frames: 3_163_200, peakDBFS: -6))))
}

private func chatSegments() -> SegmentsFile {
    SegmentsFile(schemaVersion: 1, createdAt: chatNow,
                 transcriber: .init(engine: "test", engineVersion: nil, model: "test", language: "ja", chunking: "vad"),
                 tracks: .init(me: .transcribed, remote: .transcribed), segments: [
                    .init(id: "a", start: 12, end: 13, speaker: .remote, text: "自己紹介をお願いします。", avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1),
                    .init(id: "b", start: 14, end: 14.5, speaker: .me, text: "ご視聴ありがとうございました。", avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1),
                    .init(id: "c", start: 15, end: 16, speaker: .me, text: "よろしくお願いします。", avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
                 ])
}

private func exchange(_ question: String, _ answer: String, askedAt: String = "2026-11-10T04:05:00Z",
                      answeredAt: String = "2026-11-10T04:06:00Z", proposals: [VocabularyProposal] = []) -> ChatExchange {
    ChatExchange(id: UUID(), askedAt: chatDate(askedAt), answeredAt: chatDate(answeredAt), question: question,
                 pages: [ChatPage(url: URL(string: "https://example.com/spec")!, title: "仕様", text: "ページ本文")], answer: answer, model: "m",
                 proposals: proposals)
}

private func render(summary: String?, chat: [ChatExchange]) -> String {
    SessionNoteRenderer.render(meta: chatMeta(), segments: chatSegments(), summary: summary, chat: chat, now: chatNow,
                               references: [.init(url: URL(string: "https://example.com")!, timelineSeconds: 5)])
}

private func headings(_ note: String) -> [String] {
    note.split(separator: "\n").filter { $0.hasPrefix("## ") }.map(String.init)
}

@Test func noteWithSummaryAndChatMatchesGolden() throws {
    let url = try #require(Bundle.module.url(forResource: "note-summary-chat", withExtension: "md", subdirectory: "Fixtures"))
    let expected = try String(contentsOf: url, encoding: .utf8)
    let output = SessionNoteRenderer.render(
        meta: chatMeta(), segments: chatSegments(), summary: "## 概要\n\n面接の要点。\n", chat: [
            exchange("決まったことを3行で。\n\n# 見出しに見える行\n```\n閉じない囲み",
                     "# 結論\n\n- 次回は来週\n- リモート勤務\n\n```\n## コード内\n```\n"),
            exchange("年収は?", "```text\n途中で切れた", askedAt: "2026-11-10T04:10:10Z", answeredAt: "2026-11-10T04:10:50Z")
        ], now: chatNow)
    #expect(output == expected)
}

@Test func chatSectionComesRightAfterTheSummaryAndBeforeTheTranscript() {
    let chat = [exchange("質問", "回答")]
    #expect(headings(render(summary: "## 概要\n\n要点\n", chat: chat)) == ["## 要約", "## チャット", "## 書き起こし", "## 参照URL"])
    #expect(headings(render(summary: nil, chat: chat)) == ["## チャット", "## 書き起こし", "## 参照URL"])
}

@Test func anEmptyChatRendersNothing() {
    let without = SessionNoteRenderer.render(meta: chatMeta(), segments: chatSegments(), summary: "## 概要\n\n要点\n", now: chatNow)
    #expect(render(summary: "## 概要\n\n要点\n", chat: []).contains("## チャット") == false)
    #expect(SessionNoteRenderer.render(meta: chatMeta(), segments: chatSegments(), summary: "## 概要\n\n要点\n", chat: [], now: chatNow) == without)
}

@Test func headingsInAChatCannotAddASectionToTheNote() {
    let note = render(summary: nil, chat: [exchange("# 質問の見出し\n## もう一つ", "# A\n## B\n### C\n本文\n```\n# 囲みの中\n")])
    #expect(headings(note) == ["## チャット", "## 書き起こし", "## 参照URL"])
    #expect(note.split(separator: "\n").filter { $0.hasPrefix("# ") }.map(String.init) == ["# 会社A 面接（2026-11-10）", "# 囲みの中"])
    #expect(note.contains("\n#### B\n"))
    #expect(note.contains("\n# 囲みの中\n"))
}

@Test func anAnswerCutInsideACodeBlockDoesNotSwallowTheTranscript() {
    let note = render(summary: nil, chat: [exchange("質問", "~~~~sh\nls\n~~~\n続き")])
    let transcript = note.range(of: "\n## 書き起こし\n")!
    let before = String(note[..<transcript.lowerBound])
    #expect(before.hasSuffix("続き\n~~~~\n"))
}

private let proposedWords = [
    VocabularyProposal(term: "Kikimimi", heard: ["ききみみ", "キキミミ"], note: "製品名"),
    VocabularyProposal(term: "WhisperKit", heard: [], note: nil),
]

@Test func noteWithAProposalOnlyAnswerAndAnExchangeWithNoAnswerMatchesGolden() throws {
    let url = try #require(Bundle.module.url(forResource: "note-chat-proposals", withExtension: "md", subdirectory: "Fixtures"))
    let expected = try String(contentsOf: url, encoding: .utf8)
    let output = SessionNoteRenderer.render(
        meta: chatMeta(), segments: chatSegments(), summary: nil, chat: [
            exchange("ききみみとWhisperKitを登録して", "", proposals: proposedWords),
            exchange("ありがとう", "", askedAt: "2026-11-10T04:08:00Z", answeredAt: "2026-11-10T04:08:10Z"),
            exchange("次回はいつ?", "来週です。", askedAt: "2026-11-10T04:10:10Z", answeredAt: "2026-11-10T04:10:50Z"),
        ], now: chatNow)
    #expect(output == expected)
}

@Test func anAnswerOfOnlyProposalsShowsThemAsAListUnderTheAnswer() {
    let note = render(summary: nil, chat: [exchange("ききみみを登録して", "", proposals: proposedWords)])
    #expect(note.contains("""
        > ききみみを登録して

        **回答**（2026-11-10 13:06）

        - 「ききみみ」「キキミミ」→「Kikimimi」：製品名
        - 「WhisperKit」

        ## 書き起こし
        """))
}

@Test func anAnswerOfOnlyWhitespaceAndProposalsIsTheSameAsAnEmptyOne() {
    let blank = render(summary: nil, chat: [exchange("質問", " \n\n", proposals: proposedWords)])
    #expect(blank == render(summary: nil, chat: [exchange("質問", "", proposals: proposedWords)]))
}

@Test func anExchangeWithNeitherAnswerNorProposalsHasNoAnswerBlock() {
    let note = render(summary: nil, chat: [exchange("一つ目", ""), exchange("二つ目", "回答", askedAt: "2026-11-10T04:10:00Z")])
    #expect(note.contains("> 一つ目\n\n**質問**（2026-11-10 13:10）"))
    #expect(note.components(separatedBy: "**回答**").count == 2)
    #expect(headings(note) == ["## チャット", "## 書き起こし", "## 参照URL"])
}

@Test func proposalsAreNotListedWhenTheExchangeHasAnAnswer() {
    let note = render(summary: nil, chat: [exchange("質問", "回答です", proposals: proposedWords)])
    #expect(note.contains("回答です"))
    #expect(!note.contains("Kikimimi"))
}

@Test func aProposalListedInTheNoteCannotAddASectionToIt() {
    let hostile = [VocabularyProposal(term: "A\n## 乗っ取り", heard: ["xx\r\n# 見出し"], note: "メモ\n```\n続き")]
    let note = render(summary: nil, chat: [exchange("質問", "", proposals: hostile)])
    #expect(headings(note) == ["## チャット", "## 書き起こし", "## 参照URL"])
    #expect(note.contains("\n- 「xx # 見出し」→「A ## 乗っ取り」：メモ ``` 続き\n"))
}

@Test func theTimesFollowTheSessionTimeZone() {
    let note = render(summary: nil, chat: [exchange("質問", "回答", askedAt: "2026-11-10T14:59:30Z", answeredAt: "2026-11-10T15:00:10Z")])
    #expect(note.contains("**質問**（2026-11-10 23:59）"))
    #expect(note.contains("**回答**（2026-11-11 00:00）"))
}

@Test func fetchedPageTextsOfPastedURLsAreNotExported() {
    let note = render(summary: nil, chat: [exchange("質問", "回答")])
    #expect(!note.contains("ページ本文"))
}

@Test func exportedNoteCarriesTheChatAndAnAppendedExchangeMakesItOutdated() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(.init(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
        remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    lease.release()
    try await store.saveTranscription(ref, chatSegments())
    try await store.appendExchange(ref, exchange("最初の質問", "最初の回答"))
    let destination = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let exported = try await store.exportNote(ref, to: destination)
    let note = try String(contentsOfFile: exported.path, encoding: .utf8)
    #expect(note.contains("## チャット") && note.contains("> 最初の質問") && note.contains("最初の回答"))

    func outdated() -> Bool {
        let dates = ref.folder.exportInputs.compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        return SessionExportFreshness.isOutdated(exportedAt: exported.at, modifiedAt: dates)
    }
    try FileManager.default.setAttributes([.modificationDate: exported.at.addingTimeInterval(-60)], ofItemAtPath: ref.folder.chat.path)
    for url in ref.folder.exportInputs where FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.setAttributes([.modificationDate: exported.at.addingTimeInterval(-60)], ofItemAtPath: url.path)
    }
    #expect(!outdated())
    try await store.appendExchange(ref, exchange("あとの質問", "あとの回答"))
    try FileManager.default.setAttributes([.modificationDate: exported.at.addingTimeInterval(60)], ofItemAtPath: ref.folder.chat.path)
    #expect(outdated())
}

@Test func theChatIsAnExportInputAndTheExportSheetNamesIt() {
    let folder = SessionFolder(url: URL(fileURLWithPath: "/tmp/s"))
    #expect(folder.exportInputs.contains(folder.chat))
    #expect(NoteExportLabels.contents(hasSummary: false, hasChat: true) == "文字起こし・チャット")
    #expect(NoteExportLabels.contents(hasSummary: true, hasChat: true) == "文字起こし・作成済みの要約・チャット")
}
