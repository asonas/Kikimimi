import Foundation
@testable import RecorderCore
import Testing

private func entry(_ term: String, _ heard: [String], updatedAt: Double = 1_000) -> VocabularyEntry {
    VocabularyEntry(id: UUID(), term: term, heard: heard, note: nil, session: nil,
                    addedAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: updatedAt))
}

private func ruleSet(_ pairs: [(String, String)], protected: [String] = []) -> ReplacementRules {
    ReplacementRules(rules: pairs.map { ReplacementRules.Rule(from: $0.0, to: $0.1) }, protected: protected)
}

@Test func japaneseHeardFormsAreReplacedWhereverTheyOccur() {
    let rules = ReplacementRules(entries: [entry("asonas", ["あそなす"]), entry("Kikimimi", ["ききみみ", "キキミミ"])])
    #expect(rules.apply("あそなすさんがききみみとキキミミを作った") == "asonasさんがKikimimiとKikimimiを作った")
}

@Test func theLongestMatchAtAPositionWins() {
    let rules = ReplacementRules(entries: [entry("聞き", ["きき"]), entry("Kikimimi", ["ききみみ"])])
    #expect(rules.apply("ききみみで、ききながら") == "Kikimimiで、聞きながら")
}

@Test func replacedTextIsNeverScannedAgain() {
    let rules = ruleSet([("あい", "う"), ("うえ", "お"), ("かき", "あい")])
    #expect(rules.apply("あいえ") == "うえ")
    #expect(rules.apply("かき") == "あい")
}

@Test func aTermThatContainsAHeardFormIsNotRewritten() {
    let rules = ReplacementRules(entries: [entry("Kikimimi", ["キキミ"]), entry("キキミミ", [])])
    #expect(rules.protected == ["キキミミ"])
    #expect(rules.apply("キキミミとキキミ") == "キキミミとKikimimi")
    #expect(rules.changes(in: "キキミミとキキミ") == 1)
}

@Test func anEntryOwnTermIsProtectedFromItsShorterHeardForm() {
    let rules = ReplacementRules(entries: [entry("ききみみ頭巾", ["ききみみ"])])
    #expect(rules.apply("ききみみ頭巾とききみみ") == "ききみみ頭巾とききみみ頭巾")
}

@Test func latinHeardFormsDoNotMatchInsideLongerLatinWords() {
    let rules = ReplacementRules(entries: [entry("API", ["api"])])
    #expect(rules.apply("rapid api, api-key, apiの") == "rapid API, API-key, APIの")
    #expect(rules.apply("xapi apix api2 2api") == "xapi apix api2 2api")
    #expect(rules.apply("日本api語、ａapiｂ") == "日本API語、ａAPIｂ")
}

@Test func aLongerCandidateStoppedByTheBoundaryFallsBackToAShorterOne() {
    let rules = ReplacementRules(entries: [entry("Kikimimi", ["ききみみ"]), entry("Kikimimi Pro", ["ききみみPro"])])
    #expect(rules.apply("ききみみPro") == "Kikimimi Pro")
    #expect(rules.apply("ききみみPros") == "KikimimiPros")
}

@Test func changesCountsEveryReplacedPlaceAndNothingElse() {
    let rules = ReplacementRules(entries: [entry("asonas", ["あそなす", "アソナス"])])
    #expect(rules.changes(in: "あそなすとアソナス、asonas、あそなす") == 3)
    #expect(rules.changes(in: "関係ない文") == 0)
    #expect(ReplacementRules.none.changes(in: "あそなす") == 0)
    #expect(ReplacementRules.none.apply("あそなす") == "あそなす")
    #expect(ReplacementRules.none.isEmpty)
}

@Test func aProposalCountsOnlyWhatItWouldReplace() {
    let proposal = VocabularyProposal(term: "Kikimimi", heard: ["ききみみ", "き", "Kikimimi"], note: nil)
    #expect(proposal.rules.rules == [.init(from: "ききみみ", to: "Kikimimi")])
    #expect(proposal.rules.changes(in: "ききみみ、き、Kikimimi、ききみみ") == 2)
    #expect(VocabularyProposal(term: "WhisperKit", heard: [], note: nil).rules.isEmpty)
}

@Test func aHeardFormClaimedTwiceGoesToTheOlderEntry() {
    let rules = ReplacementRules(entries: [entry("asonas", ["あそなす"], updatedAt: 2_000),
                                           entry("アソナス", ["あそなす"], updatedAt: 1_000)])
    #expect(rules.rules == [.init(from: "あそなす", to: "アソナス")])
}

@Test func aHeardFormEqualToAnotherTermNeverRewritesThatTerm() {
    let rules = ReplacementRules(entries: [entry("WhisperKit", []), entry("Whisper Kit", ["WhisperKit"])])
    #expect(rules.apply("WhisperKitを使う") == "WhisperKitを使う")
    #expect(rules.changes(in: "WhisperKitを使う") == 0)
}

@Test func decodedRulesKeepTheInvariants() throws {
    let json = #"{"rules":[{"from":"ききみみ","to":"Kikimimi"},{"from":"き","to":"木"},{"from":"same","to":"same"},"#
        + #"{"from":"ききみみ","to":"聞き耳"},{"from":"あそなす","to":"asonas"}],"protected":["","asonas","asonas"]}"#
    let decoded = try JSONDecoder().decode(ReplacementRules.self, from: Data(json.utf8))
    #expect(decoded == ruleSet([("あそなす", "asonas"), ("ききみみ", "Kikimimi")], protected: ["asonas"]))
    #expect(try JSONDecoder().decode(ReplacementRules.self, from: JSONEncoder().encode(decoded)) == decoded)
}
