import Foundation
@testable import RecorderCore
import Testing

private func spoken(_ id: String, _ start: Double, _ text: String, speaker: Track = .me) -> TimelineSegment {
    .init(id: id, start: start, end: start + 1, speaker: speaker, text: text, avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
}

private func transcription(_ segments: [TimelineSegment], hint: [String]? = nil) -> SegmentsFile {
    .init(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(timeIntervalSince1970: 1000),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: segments, hint: hint)
}

/// Written as a hand-edited replacements.json could hold them; the vocabulary refuses some of these pairs.
private func rules(_ pairs: KeyValuePairs<String, String>) -> ReplacementRules {
    ReplacementRules(rules: pairs.map { .init(from: $0.key, to: $0.value) }, protected: [])
}

private func edit(_ id: String, _ start: Double, _ text: String) -> TranscriptEdit {
    TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 2000),
                   replace: .init(speaker: .me, start: start, end: start + 1, text: text, segmentIDs: [id]))
}

private func texts(_ file: SegmentsFile, _ overlay: TranscriptOverlay) -> [String] {
    TranscriptReader.lines(from: file, overlay: overlay).map(\.text)
}

@Test func rulesRewriteEveryLineButTheOnesTheUserEdited() {
    let file = transcription([
        spoken("a", 0, "ききみみの話です"), spoken("b", 10, "ききみみを使います"),
        // Joined into one line with a space between, which a heard form copied from the transcript includes
        spoken("c", 20, "きき", speaker: .remote), spoken("d", 21.5, "みみです", speaker: .remote),
    ])
    let overlay = TranscriptOverlay(edits: [edit("b", 10, "ききみみ（原文のまま）を使います")],
                                    rules: rules(["ききみみ": "Kikimimi", "きき みみ": "Kikimimi"]))
    #expect(texts(file, overlay) == ["Kikimimiの話です", "ききみみ（原文のまま）を使います", "Kikimimiです"])
}

@Test func theLongestHeardFormWinsAndAReplacementIsNotReadAgain() {
    let file = transcription([spoken("a", 0, "ききみみずきんとあそなす")])
    let overlay = TranscriptOverlay(rules: rules(["ききみみ": "Kikimimi", "ききみみず": "キキミミズ",
                                                  "あそなす": "asonas", "asonas": "ASONAS"]))
    #expect(texts(file, overlay) == ["キキミミズきんとasonas"])
}

// Each rule here would flip the policy's verdict if it ran on the replaced text: a stock phrase would survive as another,
// thanks would read as the stock phrase, and words the user said would read as an echo of the hint.
@Test func theReadingPolicyJudgesWhatTheEngineWroteBeforeAnyRule() {
    let file = transcription([spoken("a", 0, "ご視聴ありがとうございました"), spoken("b", 10, "ご支援ありがとうございました"),
                              spoken("c", 20, "ききみみ、あそなす"), spoken("d", 30, "Kikimimi、asonas")],
                             hint: ["Kikimimi", "asonas"])
    let overlay = TranscriptOverlay(rules: rules(["ご視聴": "ご試聴", "ご支援": "ご視聴", "ききみみ": "Kikimimi", "あそなす": "asonas"]))
    #expect(texts(file, overlay) == ["ご視聴ありがとうございました", "Kikimimi、asonas"])
}
