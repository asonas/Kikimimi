import Foundation
import Testing
@testable import RecorderCore

private let rate = Int(LiveAudioFrames.sampleRate)
private func loud(_ seconds: Double) -> [Float] { .init(repeating: 0.1, count: Int(seconds * Double(rate))) }
private func quiet(_ seconds: Double) -> [Float] { .init(repeating: 0, count: Int(seconds * Double(rate))) }
private func segment(_ start: Double, _ end: Double, _ text: String) -> EngineSegmentDTO {
    EngineSegmentDTO(start: Float(start), end: Float(end), text: text, avgLogprob: -0.2, noSpeechProb: 0.01, compressionRatio: 1.2)
}
private func line(_ start: Double, _ text: String, track: Track = .remote, edit: UUID? = nil) -> LiveLine {
    LiveLine(track: track, start: start, end: start + 5, text: text, edit: edit)
}
private let liveModel = TranscriberIdentity(engine: "fake-live", engineVersion: "1", model: "fake-live-model",
                                            language: "ja", chunking: "utterance")

// MARK: Lines rewritten together

@Test func aLineOutOfTheWindowIsNeverTranscribedAgain() throws {
    var recent = RecentSpeech(window: 12)
    let old = line(0, "古い"), middle = line(10, "中"), new = line(20, "新しい")
    recent.add(old, samples: loud(5)); recent.add(middle, samples: loud(5)); recent.add(new, samples: loud(5))
    let due = recent.due(); let job = try #require(due)
    #expect(job.parts.map(\.id) == [middle.id, new.id])
    // Even a segment over its old place goes to a line still in the window
    let changed = recent.apply(job, [segment(0, 1, "書き換え")])
    #expect(!changed.contains { $0.id == old.id })
}

@Test func aRewriteChangesOnlyTheTextOfLinesNotEditedByHand() throws {
    var recent = RecentSpeech()
    let first = line(0, "一つ目"), edited = line(6, "直した", edit: UUID()), last = line(12, "三つ目")
    for entry in [first, edited, last] { recent.add(entry, samples: loud(2)) }
    let due = recent.due(); let job = try #require(due)
    let offsets = job.parts.map(\.offset)
    let changed = recent.apply(job, [segment(offsets[0], offsets[0] + 2, "いちつめ"),
                                     segment(offsets[1], offsets[1] + 2, "上書き"),
                                     segment(offsets[2], offsets[2] + 1, "三つ目")])
    // The last line's text is the same; the edited one keeps its own
    #expect(changed.map(\.id) == [first.id])
    #expect(changed.map(\.text) == ["いちつめ"])
}

@Test func aLineGivenNoTextKeepsItsOwn() throws {
    var recent = RecentSpeech()
    let first = line(0, "一つ目"), second = line(6, "二つ目")
    recent.add(first, samples: loud(2)); recent.add(second, samples: loud(2))
    let due = recent.due(); let job = try #require(due)
    #expect(recent.apply(job, [segment(0, 1.5, "いちつめ")]).map(\.id) == [first.id])
    // Nothing new followed: no second rewrite
    #expect(recent.due() == nil)
}

// Whisper may not break at the quiet between lines; its words must not end up on two lines
@Test func aSegmentOverTwoLinesChangesNothing() throws {
    var recent = RecentSpeech()
    let first = line(0, "一つ目"), second = line(6, "二つ目")
    recent.add(first, samples: loud(2)); recent.add(second, samples: loud(2))
    let due = recent.due(); let job = try #require(due)
    #expect(recent.apply(job, [segment(0, job.duration, "一つ目二つ目")]).isEmpty)
    // Starting in the quiet after the first line is still the second line's
    let second2 = job.parts[1]
    #expect(recent.apply(job, [segment(second2.offset - 0.25, second2.offset + 1, "ふたつめ")]).map(\.id) == [second.id])
}

// MARK: The recording's live transcription

/// Utterances of a second or two come back as "発言"; longer audio (the lines put together) as one segment per line.
private actor RewritingTranscriber: LiveTranscriber {
    var gate: CheckedContinuation<Void, Never>?
    var holding = false
    var rewrites = 0
    func hold() { holding = true }
    func release() { gate?.resume(); gate = nil; holding = false }
    nonisolated func identity(language: String) -> TranscriberIdentity { liveModel }
    nonisolated var timesSegmentsWithinInput: Bool { true }
    func load() async throws {}
    func unload() async {}
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        let seconds = Double(samples.count) / Double(rate)
        guard seconds > 3 else { return [segment(0, seconds, "発言")] }
        rewrites += 1
        if holding { await withCheckedContinuation { gate = $0 } }
        // One segment per line: the lines are about 2.1 s each with 0.3 s between them
        return [segment(0, 2.0, "読み直した"), segment(seconds - 2.0, seconds, "読み直した")]
    }
}

@MainActor private func waitUntil(_ predicate: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition did not become true")
}

@MainActor private func session() async throws -> (SessionStore, SessionRef, CaptureLease, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(SessionDraft(company: "Acme", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease, root)
}

private func speak(_ sink: LiveAudioSink, at seconds: Double) {
    sink.deliver(LiveAudioFrames(track: .remote, trackSeconds: seconds, samples: loud(1.5) + quiet(1)))
}

@Test @MainActor func aRewriteReplacesTextUnderTheSameLines() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: RewritingTranscriber())
    speak(sink, at: 0); speak(sink, at: 2.5)
    // Both lines change; the second is written after the first is shown
    await waitUntil { live.rewritten.count == 2 }
    #expect(live.lines.count == 2)
    let id = try #require(live.rewritten.keys.first)
    #expect(live.lines.first { $0.id == id }?.text == "読み直した")
    #expect(try await store.liveLines(of: ref).map(\.text) == live.lines.map(\.text))
    await live.end()
}

// A rewrite was transcribed from the recent lines joined, not from its own utterance; an edit keeps the recording's model
@Test @MainActor func savedRewritesAndEditsSayHowTheirTextWasMade() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: RewritingTranscriber())
    speak(sink, at: 0); speak(sink, at: 2.5)
    await waitUntil { live.rewritten.count == 2 }
    try await live.edit(live.lines[0].id, text: "直した")
    await live.end()
    struct Saved: Decodable { var text: String; var transcriber: TranscriberIdentity }
    let rows = try String(contentsOf: ref.folder.live, encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(Saved.self, from: Data($0.utf8)) }
    var recent = liveModel
    recent.chunking = "recent-28s"
    #expect(rows.map(\.text) == ["発言", "発言", "読み直した", "読み直した", "直した"])
    #expect(rows.map(\.transcriber) == [liveModel, liveModel, recent, recent, liveModel])
}

/// Like Cohere: each input comes back as one segment over all of it.
private actor WholeInputTranscriber: LiveTranscriber {
    var longest = 0.0
    nonisolated func identity(language: String) -> TranscriberIdentity { liveModel }
    nonisolated var timesSegmentsWithinInput: Bool { false }
    func load() async throws {}
    func unload() async {}
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        let seconds = Double(samples.count) / Double(rate)
        longest = max(longest, seconds)
        return [segment(0, seconds, "発言")]
    }
}

// Its text could not be split back into the lines, so their audio is not sent again
@Test @MainActor func linesAreNotTranscribedAgainWhenTheTranscriberTimesNothingWithinItsInput() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let engine = WholeInputTranscriber()
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: engine)
    speak(sink, at: 0); speak(sink, at: 2.5)
    await waitUntil { live.lines.count == 2 }
    speak(sink, at: 5)
    await waitUntil { live.lines.count == 3 }
    #expect(await engine.longest < 3)
    let id = live.lines[0].id
    try await live.edit(id, text: "直した")
    #expect(live.lines.first { $0.id == id }?.text == "直した")
    await live.end()
}

@Test @MainActor func aRewriteThatArrivesAfterTheEndIsDropped() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let engine = RewritingTranscriber()
    await engine.hold()
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: engine)
    speak(sink, at: 0); speak(sink, at: 2.5)
    await waitUntil { await engine.rewrites == 1 }
    await live.end()
    await engine.release()
    await live.settle()
    #expect(live.lines.map(\.text) == ["発言", "発言"])
    #expect(try await store.liveLines(of: ref).map(\.text) == ["発言", "発言"])
}

// A rewrite written after an edit of the same line must not undo the edit
@Test func anEditedLineIsNotReplacedByALaterRewriteInTheFile() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let edited = line(0, "直した", edit: UUID())
    var rewritten = edited
    rewritten.text = "読み直した"; rewritten.edit = nil
    try await store.appendLiveLine(ref, edited, transcriber: liveModel)
    try await store.appendLiveLine(ref, rewritten, transcriber: liveModel)
    #expect(try await store.liveLines(of: ref).map(\.text) == ["直した"])
}

