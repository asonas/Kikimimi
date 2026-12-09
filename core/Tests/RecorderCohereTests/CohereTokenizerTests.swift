import Foundation
import Testing
@testable import RecorderCohere

// "に" is E3 81 AB in UTF-8; the vocabulary has no piece for it, so it comes out as three byte pieces.
private let tokenizer = CohereTokenizer(
    vocab: ["<unk>": 0, "▁": 1, "▁こん": 2, "ち": 3, "<0xE3>": 4, "<0x81>": 5, "<0xAB>": 6, "は": 7, "<0xFF>": 8,
            "▁world": 9, "▁hello": 13],
    special: ["<unk>": 0, "<|ja|>": 10, "<|startoftranscript|>": 11, "<|clean|>": 12])

@Test func decodingReadsBytePiecesAsUTF8AndDropsSpecialTokens() {
    #expect(tokenizer.decode([11, 10, 1, 2, 4, 5, 6, 3, 7]) == "こんにちは")
    #expect(tokenizer.decode([13, 9]) == "hello world")
    #expect(tokenizer.decode([2, 8, 3]) == "こん\u{FFFD}ち")
    #expect(tokenizer.decode([2, 4, 5]) == "こん\u{FFFD}")
}

@Test func thePromptFillsTheTemplateWithTokenIds() {
    let template = ["▁", "<|startoftranscript|>", "<|{transcript_mode}|>", "<|{language}|>"]
    #expect(tokenizer.prompt(template, slots: ["transcript_mode": "clean", "language": "ja"]) == [1, 11, 12, 10])
    #expect(tokenizer.prompt(template, slots: ["transcript_mode": "clean", "language": "xx"]) == nil)
}

@Test func theTokenizerReadsTokenizerJSON() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"""
    {"added_tokens":[{"id":0,"content":"<unk>","special":true},{"id":3,"content":"<|ja|>","special":true}],
     "model":{"type":"BPE","vocab":{"<unk>":0,"▁東京":1,"<0xE3>":2}}}
    """#.utf8).write(to: url)
    let read = try CohereTokenizer(url: url)
    #expect(read.count == 4)
    #expect(read.id(of: "<|ja|>") == 3)
    #expect(read.decode([3, 1, 0]) == "東京")
}
