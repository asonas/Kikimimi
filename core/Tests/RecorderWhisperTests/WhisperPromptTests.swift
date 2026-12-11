import Foundation
import Testing
@testable import RecorderWhisper

private let specialBegin = 50_257

/// One token per Unicode scalar, wrapped in special tokens as a tokenizer's `encode` wraps its output.
private func encode(_ text: String) -> [Int] {
    [specialBegin + 1] + text.unicodeScalars.map { Int($0.value) } + [specialBegin]
}

private func prompt(_ terms: [String], limit: Int) -> String? {
    WhisperPrompt.tokens(terms: terms, limit: limit, encode: encode, specialBegin: specialBegin).map { tokens in
        String(String.UnicodeScalarView(tokens.compactMap { Unicode.Scalar(UInt32($0)) }))
    }
}

@Test func whisperPromptKeepsTheNewestWholeTermsThatFit() {
    let terms = ["Kikimimi", "きなりす", "WhisperKit"]
    #expect(prompt(terms, limit: 25) == " Kikimimi、きなりす、WhisperKit")
    #expect(prompt(terms, limit: 24) == " きなりす、WhisperKit")
    #expect(prompt(terms, limit: 16) == " きなりす、WhisperKit")
    #expect(prompt(terms, limit: 15) == " WhisperKit")
}

@Test func whisperPromptIsNilWhenNothingFits() {
    #expect(prompt([], limit: 100) == nil)
    #expect(prompt(["Kikimimi", "WhisperKit"], limit: 10) == nil)
}

@Test func whisperPromptNeverSkipsANewerTermForAnOlderOne() {
    #expect(prompt(["ab", String(repeating: "x", count: 30), "WhisperKit"], limit: 15) == " WhisperKit")
}

@Test func whisperPromptStaysWithinWhatWhisperKitKeeps() throws {
    let terms = (0..<40).map { String(format: "%02d", $0) }
    let tokens = try #require(WhisperPrompt.tokens(terms: terms, encode: encode, specialBegin: specialBegin))
    // 20 two-character terms, the "、" between them and the leading space: the most whole terms within 60 tokens.
    #expect(tokens.count == 60)
    #expect(tokens.allSatisfy { $0 < specialBegin })
    #expect(String(String.UnicodeScalarView(tokens.compactMap { Unicode.Scalar(UInt32($0)) })).hasSuffix("、38、39"))
}

// Core puts the meeting's own words before the approved terms. Within the 60 tokens, every approved term stays and the
// meeting's least important words are the ones dropped.
@Test func whisperPromptDropsTheMeetingsWordsBeforeAnyApprovedTerm() throws {
    let session = (0..<20).map { String(format: "S%02d", $0) }, approved = ["Kikimimi", "kinari", "WhisperKit"]
    let tokens = try #require(WhisperPrompt.tokens(terms: session + approved, encode: encode, specialBegin: specialBegin))
    // 27 tokens for the space and the approved terms, then 4 for each three-character term and its "、".
    #expect(tokens.count == 59)
    #expect(String(String.UnicodeScalarView(tokens.compactMap { Unicode.Scalar(UInt32($0)) }))
        == " S12、S13、S14、S15、S16、S17、S18、S19、Kikimimi、kinari、WhisperKit")
}
