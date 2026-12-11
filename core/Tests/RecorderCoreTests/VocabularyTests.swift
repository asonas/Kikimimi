import Foundation
@testable import RecorderCore
import Testing

private func entry(_ term: String, _ heard: [String] = [], updatedAt: Double = 1_000) -> VocabularyEntry {
    VocabularyEntry(id: UUID(), term: term, heard: heard, note: nil, session: nil,
                    addedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: updatedAt))
}

@Test func theHintListsTermsWithTheNewestLast() {
    let vocabulary = Vocabulary(entries: [entry("asonas", ["あそなす"], updatedAt: 3_000), entry("Kikimimi", updatedAt: 1_000),
                                          entry("WhisperKit", updatedAt: 2_000), entry("Cohere", updatedAt: 1_000)])
    #expect(vocabulary.hint == ["Kikimimi", "Cohere", "WhisperKit", "asonas"])
}

@Test func theRulesComeFromEveryEntryWithHeardForms() {
    let vocabulary = Vocabulary(entries: [entry("asonas", ["あそなす"]), entry("WhisperKit")])
    #expect(vocabulary.rules.apply("あそなすがWhisperKitを") == "asonasがWhisperKitを")
    #expect(Vocabulary.empty.rules == .none)
}

@Test func aProposalIsAddedWhenEachHeardFormBelongsToSomeEntry() {
    let vocabulary = Vocabulary(entries: [entry("asonas", ["あそなす", "アソナス"]), entry("WhisperKit")])
    #expect(vocabulary.contains(VocabularyProposal(term: "asonas", heard: ["あそなす"], note: nil)))
    // The user corrected the term on the card before adding: the heard forms are in the dictionary under the old term.
    #expect(vocabulary.contains(VocabularyProposal(term: "Asonas", heard: ["あそなす", "アソナス"], note: nil)))
    #expect(!vocabulary.contains(VocabularyProposal(term: "asonas", heard: ["あそなす", "アソナ"], note: nil)))
    #expect(vocabulary.contains(VocabularyProposal(term: "WhisperKit", heard: [], note: nil)))
    #expect(!vocabulary.contains(VocabularyProposal(term: "Cohere", heard: [], note: nil)))
}

@Test func onlyEntriesThatTheRecordingMentionsAreRelevant() {
    let link = SessionMaterials.Link(url: URL(string: "https://example.com")!, noteID: UUID(), title: "コヒアの資料",
                                     oneLine: "WhisperKitの説明", time: "00:01")
    let materials = SessionMaterials(transcript: "あそなすさんが話した", summary: "Kikimimiの要約",
                                     memos: [.init(time: "00:02", text: "MLXを確認")], links: [link])
    let byHeard = entry("asonas", ["あそなす"]), bySummary = entry("Kikimimi", ["ききみみ"]), byMemo = entry("MLX")
    let byTitle = entry("Cohere", ["コヒア"]), onlyInOneLine = entry("WhisperKit"), absent = entry("Jev", ["ジェブ"])
    let vocabulary = Vocabulary(entries: [absent, byHeard, onlyInOneLine, bySummary, byMemo, byTitle])
    #expect(vocabulary.relevant(to: materials).map(\.term) == ["asonas", "Kikimimi", "MLX", "Cohere"])
}

@Test func aLatinFormInsideALongerLatinWordDoesNotMakeAnEntryRelevant() {
    func relevant(_ transcript: String, _ vocabulary: Vocabulary) -> [String] {
        vocabulary.relevant(to: SessionMaterials(transcript: transcript, summary: nil, memos: [], links: [])).map(\.term)
    }
    let kai = Vocabulary(entries: [entry("Kai")])
    #expect(relevant("Kaizenの話", kai) == [])
    #expect(relevant("the kaiKai2", kai) == [])
    #expect(relevant("Kaiさんが話した", kai) == ["Kai"])
    #expect(relevant("thanks, Kai.", kai) == ["Kai"])
    #expect(relevant("改善のKaizen、そしてKai", kai) == ["Kai"])
    // A heard form follows the same rule, and Japanese text needs no word boundary
    let api = Vocabulary(entries: [entry("API", ["api"]), entry("Kikimimi", ["ききみみ"])])
    #expect(relevant("rapidな開発", api) == [])
    #expect(relevant("聞くとききみみのapiを", api) == ["API", "Kikimimi"])
}
