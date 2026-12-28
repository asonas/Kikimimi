import Foundation
import Testing
@testable import RecorderCore

private func dto(_ text: String = "音声", start: Float = 0, end: Float = 1,
                 logprob: Float = -0.2, noSpeech: Float = 0.01, compression: Float = 1) -> EngineSegmentDTO {
    .init(start: start, end: end, text: text, avgLogprob: logprob, noSpeechProb: noSpeech, compressionRatio: compression)
}

private func segment(_ text: String = "音声", start: Double = 0, end: Double = 1, speaker: Track = .me,
                     logprob: Double = -0.2, noSpeech: Double = 0.01, compression: Double = 1, id: String = "id") -> TimelineSegment {
    .init(id: id, start: start, end: end, speaker: speaker, text: text, avgLogprob: logprob, noSpeechProb: noSpeech, compressionRatio: compression)
}

private func transcriptMeta(company: String = "Acme", title: String? = "二次面接", zone: String = "Asia/Tokyo",
                            duration: Double = 5706) -> SessionMeta {
    .init(id: UUID(), company: company, title: title, timeZone: zone,
          startedAt: Date(timeIntervalSince1970: 1_794_238_200),
          app: .init(version: "1", build: "1", os: "test"),
          tracks: .init(me: .init(source: .allSystemAudio, firstSampleHostSeconds: 100,
                                 audio: .init(file: "self", sampleRate: 48_000, frames: Int64(duration * 48_000), peakDBFS: -6))))
}

private func transcriptFile(_ segments: [TimelineSegment]) -> SegmentsFile {
    .init(schemaVersion: 1, createdAt: Date(timeIntervalSince1970: 0),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "test", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: segments)
}

private func golden(_ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "md", subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

@Test func transcriptTimesReadBothLineFormatsInLineOrder() {
    let times = TranscriptTimes("[00:12:03 相手] 発言\n[00:00:04] 自分: 発言\n[00:12:03] 相手: 再び")
    #expect(times.seconds == [723, 4, 723])
    #expect(times.contains(723))
    #expect(!times.contains(5))
}

@Test func transcriptTimesIgnoreSpeechFrontMatterAndMalformedClocks() {
    let times = TranscriptTimes("---\nduration: \"00:12:03\"\n---\n本文 [00:12:03] 発言\n [00:12:03] 発言\n[00:60:00] 発言\n[00:00:60] 発言\n[0:00:01] 発言\n[00:00:01x] 発言")
    #expect(times.seconds.isEmpty)
}

@Test func transcriptTimesReadLongRecordingsAndRejectOverflow() {
    #expect(TranscriptTimes("[125:00:01 相手] 発言").seconds == [450001])
    #expect(TranscriptTimestamp.seconds("999999999999999999999:00:00") == nil)
    #expect(TranscriptTimestamp.seconds("00:00:01 extra") == nil)
}

@Test func transcriptTimesReadActualRenderedTranscript() {
    let rendered = TranscriptRenderer.render(meta: transcriptMeta(), segments: transcriptFile([
        segment("提案", start: 723, end: 724),
        segment("確認", start: 90001, end: 90002, speaker: .remote)
    ]))
    #expect(TranscriptTimes(rendered).seconds == [723, 90001])
}

@Test func normalizeStripsControlTokensCollapsesWhitespaceAndDropsEmptyText() {
    let output = EngineOutput.normalize([
        dto(" <|ja|> \n はい、\t藤原です。 <|12.34|><|endoftext|> "),
        dto("<|startoftranscript|>\n <|endoftext|>"), dto(" \t　\n"), dto("<ordinary>"),
    ], audioDuration: 10)
    #expect(output.map(\.text) == ["はい、 藤原です。", "<ordinary>"])
}

@Test func normalizeClampsTimesRoundsMillisecondsAndRepairsReversedEnd() {
    let output = EngineOutput.normalize([
        dto("negative", start: -2, end: -1), dto("round", start: 1.2346, end: 1.9996),
        dto("reversed", start: 3, end: 2), dto("past end", start: 20, end: 30),
    ], audioDuration: 5)
    #expect(output.map(\.start) == [0, 1.235, 3, 5])
    #expect(output.map(\.end) == [0, 2, 3, 5])
    let capped = EngineOutput.normalize([dto(start: 1.2346, end: 2)], audioDuration: 1.2345)
    #expect(capped.first?.start == 1.234)
    #expect(capped.first?.end == 1.234)
}

@Test func normalizeReplacesNonfiniteValuesWithAgreedNeutralValues() {
    for invalid in [Float.nan, .infinity, -.infinity] {
        let output = EngineOutput.normalize([dto(start: invalid, end: invalid, logprob: invalid, noSpeech: invalid, compression: invalid)], audioDuration: 10)
        #expect(output.first == .init(start: 0, end: 0, text: "音声", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1))
        let endFallback = EngineOutput.normalize([dto(start: 2, end: invalid)], audioDuration: 10)
        #expect(endFallback.first?.end == 2)
    }
}

@Test func normalizeUnknownOrNonpositiveDurationPreservesTimesWithoutUpperClamp() {
    for duration in [0.0, -1, .nan, .infinity, -.infinity] {
        let output = EngineOutput.normalize([dto(start: 10, end: 12), dto("negative", start: -1, end: 1)], audioDuration: duration)
        #expect(output.map(\.start) == [0, 10])
        #expect(output.map(\.end) == [1, 12])
    }
}

@Test func normalizeSortsByStartEndAndPreservesOriginalOrderForTies() {
    let output = EngineOutput.normalize([dto("late", start: 3, end: 4), dto("tie first", start: 1, end: 2),
                                         dto("short", start: 1, end: 1.5), dto("tie second", start: 1, end: 2)], audioDuration: 10)
    #expect(output.map(\.text) == ["short", "tie first", "tie second", "late"])
}

@Test func timelineOffsetsAndMergePreserveConfidenceAndRemoteTieOrder() throws {
    let mine = EngineOutput.normalize([dto("self", start: 1, end: 2, logprob: -0.5, noSpeech: 0.25, compression: 1.5)], audioDuration: 10)
    let other = EngineOutput.normalize([dto("remote first", start: 1.5, end: 2.5), dto("remote second", start: 1.5, end: 2.5)], audioDuration: 10)
    let result = try TimelineBuilder.build(tracks: .init(me: mine, remote: other), offsets: .init(me: 0.5, remote: 0), makeID: { "id" })
    #expect(result.map(\.text) == ["remote first", "remote second", "self"])
    #expect(result.map(\.start) == [1.5, 1.5, 1.5])
    #expect(result.last == segment("self", start: 1.5, end: 2.5, logprob: -0.5, noSpeech: 0.25, compression: 1.5))
}

@Test func timelineMergeIsStableAcrossShuffledDistinctSegments() throws {
    let raw = [dto("three", start: 3, end: 4), dto("one", start: 1, end: 2), dto("two", start: 2, end: 3)]
    let expected = try TimelineBuilder.build(tracks: .init(remote: EngineOutput.normalize(raw, audioDuration: 10)), offsets: .init(remote: 2), makeID: { "id" })
    for input in [raw, Array(raw.reversed()), [raw[1], raw[0], raw[2]]] {
        let normalized = EngineOutput.normalize(input, audioDuration: 10)
        #expect(try TimelineBuilder.build(tracks: .init(remote: normalized), offsets: .init(remote: 2), makeID: { "id" }) == expected)
    }
    #expect(expected.map(\.start) == [3, 4, 5])
}

@Test func timelineMissingOffsetRejectsSpeechButAllowsEmptyTrack() throws {
    let speech = EngineOutput.normalize([dto()], audioDuration: 10)
    #expect(throws: TimelineBuilder.BuildError.missingOffset(.me)) {
        try TimelineBuilder.build(tracks: .init(me: speech), offsets: .init())
    }
    #expect(throws: TimelineBuilder.BuildError.missingOffset(.remote)) {
        try TimelineBuilder.build(tracks: .init(remote: speech), offsets: .init(me: 0))
    }
    #expect(try TimelineBuilder.build(tracks: .init(me: [], remote: speech), offsets: .init(remote: 0)).count == 1)
    #expect(try TimelineBuilder.build(tracks: .init(), offsets: .init()).isEmpty)
}

@Test func segmentsFileKeepsTheHintAndReadsFilesWrittenWithoutOne() throws {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let before = Data(#"""
    {"schemaVersion":2,"createdAt":"2026-12-04T00:00:00Z",
     "transcriber":{"engine":"whisperkit","model":"m","language":"ja","chunking":"vad"},
     "tracks":{"self":"transcribed"},
     "segments":[{"id":"a","start":0,"end":1,"speaker":"self","text":"a","avgLogprob":0,"noSpeechProb":0,"compressionRatio":1}]}
    """#.utf8)
    let old = try decoder.decode(SegmentsFile.self, from: before)
    #expect(old.hint == nil)
    #expect(old.sessionTerms == nil)
    #expect(old.segments.map(\.id) == ["a"])
    var file = old; file.hint = ["Kikimimi", "きなりす"]; file.sessionTerms = ["Tsukimino", "月見野 ひかり"]
    #expect(try decoder.decode(SegmentsFile.self, from: encoder.encode(file)) == file)
}

@Test func readingPolicyNoSpeechRuleNeedsBothStrictConditions() {
    let policy = ReadingPolicy.standard
    #expect(policy.excludes(segment(logprob: -1.001, noSpeech: 0.601)))
    #expect(!policy.excludes(segment(logprob: -1.001, noSpeech: 0.6)))
    #expect(!policy.excludes(segment(logprob: -1, noSpeech: 0.601)))
    #expect(!policy.excludes(segment(logprob: -0.2, noSpeech: 0.9)))
}

@Test func readingPolicyCompressionRuleUsesStrictThreshold() {
    #expect(ReadingPolicy.standard.excludes(segment(compression: 2.401)))
    #expect(!ReadingPolicy.standard.excludes(segment(compression: 2.4)))
}

@Test func readingPolicySymbolOnlyRuleKeepsUnicodeLettersAndNumbers() {
    for text in [".", "…", "♪", "！?", "😀", "　"] { #expect(ReadingPolicy.standard.excludes(segment(text))) }
    for text in ["漢字", "ひらがな", "カタカナ", "abc", "１２３", "123"] { #expect(!ReadingPolicy.standard.excludes(segment(text))) }
    var disabled = ReadingPolicy.standard; disabled.dropSymbolOnly = false
    #expect(!disabled.excludes(segment("♪")))
}

@Test func readingPolicyStockPhrasesRequireOnlyExactMatchRegardlessOfConfidence() {
    for text in ["ご視聴ありがとうございました", "ご視聴ありがとうございました。", " ご視聴ありがとうございました。 ", "チャンネル登録お願いします！", "字幕:"] {
        for logprob in [-0.501, -0.5, -0.1] {
            #expect(ReadingPolicy.standard.excludes(segment(text, logprob: logprob)))
        }
    }
    #expect(!ReadingPolicy.standard.excludes(segment("本日はありがとうございました。", logprob: -0.8)))
    #expect(!ReadingPolicy.standard.excludes(segment("ありがとうございました。")))
    #expect(!ReadingPolicy.standard.excludes(segment("ご視聴ありがとうございました、と発言した理由です", logprob: -0.8)))
    #expect(!ReadingPolicy.standard.excludes(segment("ご視聴ありがとうございましたと言われた", logprob: -0.1)))
}

@Test func transcriptReaderDropsSegmentsThatOnlyRepeatTheHint() {
    let echoes = ["Kikimimi、WhisperKit", "きなりす。Kikimimi。", "Kikimimi　WhisperKit", "Kikimimi，きなりす,WhisperKit",
                  "Claude Code、Kikimimi", "Kikimimi、Kikimimi"]
    let speech = ["Kikimimi", "Claude Code", "Kikimimiを使う、WhisperKit", "Kikimimi、WhisperKitです", "Claude、Kikimimi"]
    let texts = echoes + speech
    var file = transcriptFile(texts.enumerated().map { index, text in
        segment(text, start: Double(index) * 10, end: Double(index) * 10 + 1, id: "\(index)")
    })
    file.hint = ["Kikimimi", "WhisperKit", "きなりす", "Claude Code"]
    #expect(TranscriptReader.lines(from: file).map(\.text) == speech)
    file.hint = nil
    #expect(TranscriptReader.lines(from: file).map(\.text) == texts)
}

// Nobody checked the meeting's own words, and speech can be made only of them: a prompt echo that includes them stays.
@Test func transcriptReaderDropsOnlyEchoesOfTheVocabularyNotOfTheMeetingsWords() {
    let texts = ["Tsukimino、Acme", "Acme、Kikimimi", "Kikimimi、kinari"]
    var file = transcriptFile(texts.enumerated().map { index, text in
        segment(text, start: Double(index) * 10, end: Double(index) * 10 + 1, id: "\(index)")
    })
    file.hint = ["Kikimimi", "kinari"]
    file.sessionTerms = ["Tsukimino", "Acme"]
    #expect(TranscriptReader.lines(from: file).map(\.text) == ["Tsukimino、Acme", "Acme、Kikimimi"])
}

@Test func transcriptReaderCoalescesOnlyBelowGapAndSpanBoundaries() {
    let rows: [([TimelineSegment], Int)] = [
        ([segment("a", end: 1), segment("b", start: 2.999, end: 3.5)], 1),
        ([segment("a", end: 1), segment("b", start: 3, end: 4)], 2),
        ([segment("a", end: 43), segment("b", start: 44, end: 44.999)], 1),
        ([segment("a", end: 43), segment("b", start: 44, end: 45)], 2),
        ([segment("a", end: 43), segment("b", start: 44, end: 45.001)], 2),
    ]
    for (input, count) in rows {
        let lines = TranscriptReader.lines(from: transcriptFile(input))
        #expect(lines.count == count)
        if count == 1 { #expect(lines.first?.text == "a b"); #expect(lines.first?.start == 0) }
    }
}

@Test func transcriptReaderFiltersBeforeMergingAndPreservesSpeakerChanges() {
    let input = [segment("first"), segment("…", start: 1, end: 1.1, speaker: .remote),
                 segment("second", start: 1.5, end: 2), segment("question", start: 2.1, end: 3, speaker: .remote),
                 segment("answer", start: 3.1, end: 4)]
    let original = input
    let lines = TranscriptReader.lines(from: transcriptFile(input))
    #expect(lines.map(\.text) == ["first second", "question", "answer"])
    #expect(lines.map(\.speaker) == [.me, .remote, .me])
    #expect(input == original)
}

@Test func transcriptReaderOverlapsKeepMaximumEndAndPolicyCanChange() {
    let input = [segment("long", end: 40), segment("overlap", start: 1, end: 2), segment("last", start: 40.5, end: 44)]
    #expect(TranscriptReader.lines(from: transcriptFile(input)).map(\.text) == ["long overlap last"])
    var policy = ReadingPolicy.standard; policy.maxLineSeconds = 10
    #expect(TranscriptReader.lines(from: transcriptFile(input), policy: policy).count == 3)
}

@Test func transcriptRendererMatchesJapaneseGoldenThroughWholePipeline() throws {
    let me = EngineOutput.normalize([dto("<|ja|> はい、藤原と申します。", start: 220.804, end: 224.15),
                                     dto(" よろしくお願いします。 ", start: 225, end: 227)], audioDuration: 5706)
    let remote = EngineOutput.normalize([dto("では、まず自己紹介をお願いします。", start: 192.411, end: 197.02),
        dto("ご視聴ありがとうございました。", start: 500, end: 501, logprob: -0.8),
        dto("本日はありがとうございました。", start: 5700.9, end: 5705)], audioDuration: 5706)
    let merged = try TimelineBuilder.build(tracks: .init(me: me, remote: remote), offsets: .init(me: 0, remote: 0))
    let expected = try golden("transcript-japanese")
    #expect(TranscriptRenderer.render(meta: transcriptMeta(), segments: transcriptFile(merged)) == expected)
}

@Test func transcriptRendererIncludesScheduledEventHeaderInNewGolden() throws {
    var meta = transcriptMeta()
    let start = try #require(ISO8601DateFormatter().date(from: "2026-11-10T04:00:00Z"))
    meta.event = SessionEvent(title: "会社A\n二次面接", start: start, end: start.addingTimeInterval(3600),
                              meetingURL: URL(string: "https://meet.google.com/abc"), calendarTitle: "仕事")
    let segments = transcriptFile([segment("こんにちは。", start: 0, end: 1)])
    let expected = try golden("transcript-event")
    #expect(TranscriptRenderer.render(meta: meta, segments: segments) == expected)
}

@Test func transcriptRendererMatchesEscapedAndLongDurationGolden() throws {
    let meta = transcriptMeta(company: "A: B \"x\"", title: nil, zone: "UTC", duration: 90001)
    let file = transcriptFile([segment("90分近く経ちました。", start: 5321.9, end: 5322),
        segment("90分を超えました。", start: 5700.9, end: 5701, speaker: .remote),
        segment("24時間を超えても折り返しません。", start: 90000.9, end: 90001)])
    let expected = try golden("transcript-long")
    #expect(TranscriptRenderer.render(meta: meta, segments: file) == expected)
}

@Test func transcriptRendererEscapesYamlControlsAndUsesUtcForUnknownZone() {
    let meta = transcriptMeta(company: "A\\B\nC\r\t\"#\u{0001}\u{0085}\u{2028}\u{2029}", title: "Title\nnext", zone: "invalid/timezone", duration: 5321)
    let output = TranscriptRenderer.render(meta: meta, segments: transcriptFile([]))
    #expect(output.contains(##"company: "A\\B\nC\r\t\"#\u0001\u0085\u2028\u2029""##))
    #expect(output.contains("date: \"2026-11-09\""))
    #expect(output.contains("duration: \"01:28:41\""))
    #expect(output.contains("Title next（2026-11-09）"))
}
