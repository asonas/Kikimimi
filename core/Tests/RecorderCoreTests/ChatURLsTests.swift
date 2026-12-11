import Foundation
@testable import RecorderCore
import Testing

private func extract(_ text: String) -> [String] { ChatURLs.extract(text).map(\.absoluteString) }

@Test func linksAreTakenInTheOrderTheyAppearAndEachOnlyOnce() {
    #expect(extract("""
        https://example.com/b を https://example.com/a と比べて。
        もう一度 https://example.com/b も見て
        """) == ["https://example.com/b", "https://example.com/a"])
    #expect(extract("リンクはありません") == [])
}

@Test func onlyLinksWrittenOutWithAnHTTPOrHTTPSSchemeAreTaken() {
    #expect(extract("example.com と www.example.com は含めない") == [])
    #expect(extract("mailto:a@example.com ftp://example.com/x file:///etc/hosts") == [])
    #expect(extract("HTTPS://Example.com/Up と http://example.com/low") == ["HTTPS://Example.com/Up", "http://example.com/low"])
}

@Test func punctuationAndJapaneseTextAroundALinkAreNotPartOfIt() {
    #expect(extract("この記事 https://example.com/a?x=1&y=2#frag。どう思う?") == ["https://example.com/a?x=1&y=2#frag"])
    #expect(extract("(https://example.com/paren) と「https://example.com/quote」を読んで、") == ["https://example.com/paren", "https://example.com/quote"])
    #expect(extract("https://example.com/specを要約して") == ["https://example.com/spec"])
    #expect(extract("https://ja.wikipedia.org/wiki/日本 を読んで") == ["https://ja.wikipedia.org/wiki/%E6%97%A5%E6%9C%AC"])
}

@Test func atMostTenLinksAreTakenTheFirstOnes() {
    let text = (1...15).map { "https://example.com/\($0)" }.joined(separator: " ")
    #expect(extract(text) == (1...10).map { "https://example.com/\($0)" })
}
