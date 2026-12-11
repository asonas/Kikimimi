import Foundation
import Testing
@testable import RecorderCore

private func terms(title: String = "", description: String? = nil, attendees: [String]? = nil,
                   memos: [String] = [], urls: [String] = []) throws -> [String] {
    let event = SessionEvent(title: title, start: Date(), end: Date(), meetingURL: nil, calendarTitle: "Calendar",
                             notes: description, attendees: attendees)
    let notes = try urls.map { SessionNote(kind: .url(try #require(URL(string: $0)))) } + memos.map { SessionNote(kind: .memo($0)) }
    return SessionTerms.extract(event: event, notes: notes)
}

@Test func freeTextGivesLatinWordsWithACapitalOrADigit() throws {
    #expect(try terms(title: "plain english Acme Kikimimi KNR kinariOS M3 C++ F# K&N Acme acme A End.-' O'Tsuki")
        == ["Kikimimi", "KNR", "kinariOS", "M3", "C++", "F#", "K&N", "Acme", "End", "O'Tsuki"])
}

@Test func freeTextGivesKatakanaWordsButNotCommonOrMixedOnes() throws {
    #expect(try terms(title: "アルファを使う ベータ・ラボ ミーティング スケジュール アジェンダ ドキュメント リンク メンバー プロジェクト チーム レビュー テスト アキ 月見野ヒカリ")
        == ["アルファ", "ベータ・ラボ"])
}

@Test func freeTextLosesItsLinksAndAddressesWhole() throws {
    #expect(try terms(description: "Tsukimino https://meet.example/j/123?pwd=AbC123xyz hikari@tsukimino.example") == ["Tsukimino"])
    #expect(try terms(title: "Tsukimino https://meet.example/j/123?pwd=AbC123xyz") == ["Tsukimino"])
}

@Test func urlWordsComeFromHostAndPathOnly() throws {
    #expect(try terms(urls: ["https://www.acme.co.jp/docs/kikimimi_design.v2+guide/123/abc123def456789/550e8400-e29b-41d4-a716-446655440000/%E3%82%A2%E3%83%AB%E3%83%95%E3%82%A1?secret=QueryName#FragmentName"])
        == ["acme", "kikimimi", "design", "guide", "アルファ"])
    #expect(try terms(urls: ["https://example.com/edit/view/docs/document/d/u/issues/pull/blob/tree/index/html/watch"]) == ["example"])
}

@Test func attendeesKeepTheirNamesButAnAddressGivesOnlyItsOrganisation() throws {
    #expect(try terms(attendees: ["hikari@tsukimino.example.com"]) == ["tsukimino"])
    #expect(try terms(attendees: ["月見野 ひかり <hikari@tsukimino.com>"]) == ["tsukimino"])
    for domain in ["gmail", "googlemail", "icloud", "outlook", "hotmail", "yahoo"] {
        #expect(try terms(attendees: ["hikari@\(domain).com"]) == [])
    }
    #expect(try terms(attendees: [" 月見野 ひかり "]) == ["月見野 ひかり"])
    #expect(try terms(attendees: ["  "]) == [])
}

@Test func aShortMemoStaysWholeAndASentenceGivesItsWords() throws {
    #expect(try terms(memos: ["  月見野 ひかり  "]) == ["月見野 ひかり"])
    #expect(try terms(memos: [String(repeating: "あ", count: 24)]) == [String(repeating: "あ", count: 24)])
    #expect(try terms(memos: [String(repeating: "あ", count: 25) + " Acme"]) == ["Acme"])
    for punctuation in ["。", "．", "！", "？", "!", "?", "\n", "\r\n"] {
        #expect(try terms(memos: ["Acme\(punctuation)plain"]) == ["Acme"])
    }
    #expect(try terms(memos: ["hikari@tsukimino.example"]) == [])
    #expect(try terms(memos: [" \n "]) == [])
}

@Test func theMostImportantSourceComesLastAndKeepsATermFoundTwice() throws {
    #expect(try terms(title: "Acme Meeting", description: "Description Acme", attendees: ["月見野 ひかり", "Acme"],
                      memos: ["Memo"], urls: ["https://acme.com/kikimimi"])
        == ["Description", "acme", "kikimimi", "Memo", "月見野 ひかり", "Acme", "Meeting"])
    #expect(SessionTerms.extract(event: nil, notes: []) == [])
}
