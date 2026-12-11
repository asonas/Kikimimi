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
    let terms = ["Kikimimi", "あそなす", "WhisperKit"]
    #expect(prompt(terms, limit: 25) == " Kikimimi、あそなす、WhisperKit")
    #expect(prompt(terms, limit: 24) == " あそなす、WhisperKit")
    #expect(prompt(terms, limit: 16) == " あそなす、WhisperKit")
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
    // 33 two-character terms, the "、" between them and the leading space: the most whole terms within 100 tokens.
    #expect(tokens.count == 99)
    #expect(tokens.allSatisfy { $0 < specialBegin })
    #expect(String(String.UnicodeScalarView(tokens.compactMap { Unicode.Scalar(UInt32($0)) })).hasSuffix("、38、39"))
}
