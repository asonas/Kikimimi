import Foundation
import Testing
@testable import RecorderCore

private let rate = Int(LiveAudioFrames.sampleRate)
private func loud(_ seconds: Double) -> [Float] { .init(repeating: 0.1, count: Int(seconds * Double(rate))) }
private func quiet(_ seconds: Double) -> [Float] { .init(repeating: 0, count: Int(seconds * Double(rate))) }
private func line(_ start: Double, _ text: String, track: Track = .remote, edit: UUID? = nil) -> LiveLine {
    LiveLine(track: track, start: start, end: start + 5, text: text, edit: edit)
}
private let liveModel = TranscriberIdentity(engine: "fake-live", engineVersion: "1", model: "fake-live-model",
                                            language: "ja", chunking: "utterance")

/// Every utterance comes back as "発言".
private struct SpeakingTranscriber: LiveTranscriber {
    func identity(language: String) -> TranscriberIdentity { liveModel }
    var timesSegmentsWithinInput: Bool { false }
    func load() async throws {}
    func unload() async {}
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        [EngineSegmentDTO(start: 0, end: Float(samples.count) / Float(rate), text: "発言", avgLogprob: -0.2,
                          noSpeechProb: 0.01, compressionRatio: 1.2)]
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

private func transcription(_ segments: [TimelineSegment], chunking: String = "none",
                           hint: [String]? = nil) -> SegmentsFile {
    SegmentsFile(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(),
        transcriber: .init(engine: "fake", engineVersion: nil, model: "test", language: "ja", chunking: chunking),
        tracks: .init(remote: .transcribed), segments: segments, hint: hint)
}

private func spoken(_ id: String, _ start: Double, _ end: Double, _ text: String,
                    compressionRatio: Double = 1.2) -> TimelineSegment {
    TimelineSegment(id: id, start: start, end: end, speaker: .remote, text: text, avgLogprob: -0.2, noSpeechProb: 0.01,
                    compressionRatio: compressionRatio)
}

@Test @MainActor func aLineEditedWhileRecordingBecomesAnEditOfTheTranscriptionOnce() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    speak(live.begin(ref, transcriber: SpeakingTranscriber()), at: 0)
    await waitUntil { live.lines.count == 1 }
    let id = try #require(live.lines.first?.id)
    try await live.edit(id, text: "直した\n文")
    #expect(live.lines.first?.text == "直した 文")
    await live.end()
    await live.settle()
    lease.release()

    try await store.saveTranscription(ref, transcription([]))
    let edited = try #require(try await store.transcriptLines(of: ref))
    #expect(edited.map(\.text) == ["直した 文"])
    #expect(edited.first?.segmentIDs == [])
    // Reverted after the recording: a new transcription does not bring it back
    try await store.revertEdit(ref, try #require(edited.first?.editID))
    try await store.saveTranscription(ref, transcription([]))
    #expect(try await store.transcriptLines(of: ref)?.isEmpty == true)
}

// Editing it again after the recording replaces it instead of showing both
@Test @MainActor func aLineEditedWhileRecordingIsReplacedByEditingItAgainAfterwards() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    speak(live.begin(ref, transcriber: SpeakingTranscriber()), at: 0)
    await waitUntil { live.lines.count == 1 }
    try await live.edit(try #require(live.lines.first?.id), text: "山吹")
    await live.end()
    await live.settle()
    lease.release()

    try await store.saveTranscription(ref, transcription([spoken("s1", 0.5, 1.5, "やまぶき")]))
    let edited = try #require(try await store.transcriptLines(of: ref)?.first)
    #expect(edited.text == "山吹")
    try await store.saveEdit(ref, replacing: edited, text: "山吹デザイン")
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["山吹デザイン"])
}

// A segment on the boundary of two edited lines goes to one of them; sharing it would make one edit replace the other
@Test func adjacentLinesEditedWhileRecordingBothSurviveTheTranscription() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.appendLiveLine(ref, line(0, "前半", edit: UUID()), transcriber: liveModel)
    try await store.appendLiveLine(ref, line(5, "後半", edit: UUID()), transcriber: liveModel)
    lease.release()
    try await store.saveTranscription(ref, transcription([spoken("s1", 0, 2, "s1"), spoken("s2", 4, 6, "s2"),
                                                          spoken("s3", 7, 9, "s3")]))
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["前半", "後半"])
}

// Cohere transcribes after the recording in windows of up to 35 s, one segment each. A line edited inside one, or at its
// start, must neither hide the rest of it nor repeat what it says
@Test func aLineEditedWhileRecordingLeavesALongerSegmentAroundItAlone() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.appendLiveLine(ref, line(3, "前に直した", edit: UUID()), transcriber: liveModel)
    try await store.appendLiveLine(ref, line(13, "真ん中で直した", edit: UUID()), transcriber: liveModel)
    try await store.appendLiveLine(ref, LiveLine(track: .remote, start: 32, end: 42, text: "十秒を直した", edit: UUID()),
                                   transcriber: liveModel)
    try await store.appendLiveLine(ref, line(52, "五秒を直した", edit: UUID()), transcriber: liveModel)
    lease.release()
    func save(_ segments: [(String, Double, Double)]) async throws {
        try await store.saveTranscription(ref, transcription(segments.map { spoken(UUID().uuidString, $0.1, $0.2, $0.0) }))
    }
    try await save([("三十秒分の発言", 0, 30), ("十八秒分の発言", 32, 50), ("三十五秒分の発言", 52, 87)])
    let shown = try await store.transcriptLines(of: ref)?.map(\.text)
    #expect(shown == ["三十秒分の発言", "十八秒分の発言", "三十五秒分の発言"])
    // A transcription cut near the lines takes them then
    try await save([("前", 0, 2.5), ("前の文", 3, 8), ("間", 8.5, 12.5), ("真ん中の文", 13, 18), ("後", 18.5, 29.5),
                    ("十秒の文", 32, 42), ("続き", 44, 50), ("五秒の文", 52, 57), ("残り", 59, 87)])
    let again = try await store.transcriptLines(of: ref)?.map(\.text)
    #expect(again == ["前", "前に直した", "間", "真ん中で直した", "後", "十秒を直した", "続き", "五秒を直した", "残り"])
}

// Cohere's repetition loops are saved and left out by the reading policy (ADR-0010); there is nothing for the line to hide
// or repeat
@Test func aSegmentLeftOutOfTheTranscriptDoesNotHoldALineEditedWhileRecording() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.appendLiveLine(ref, line(13, "真ん中で直した", edit: UUID()), transcriber: liveModel)
    lease.release()
    let loop = spoken("w1", 0, 30, String(repeating: "はい", count: 200), compressionRatio: 30)
    try await store.saveTranscription(ref, transcription([loop], chunking: "quiet-35s"))
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["真ん中で直した"])
}

// Whisper may read its prompt back as speech; the reading policy leaves that out (ADR-0013), so it holds nothing either
@Test func anEchoOfTheHintDoesNotHoldALineEditedWhileRecording() async throws {
    let (store, ref, lease, root) = try await session()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.appendLiveLine(ref, line(13, "真ん中で直した", edit: UUID()), transcriber: liveModel)
    lease.release()
    let echo = spoken("e1", 0, 30, "Kikimimi、kinari")
    try await store.saveTranscription(ref, transcription([echo], hint: ["Kikimimi", "kinari"]))
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["真ん中で直した"])
}

@Test @MainActor func aLineCannotBeEditedOnceTheRecordingEnded() async throws {
    let (store, ref, lease, root) = try await session()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    speak(live.begin(ref, transcriber: SpeakingTranscriber()), at: 0)
    await waitUntil { live.lines.count == 1 }
    await live.end()
    let id = try #require(live.lines.first?.id)
    await #expect(throws: LiveEditError.notEditable) { try await live.edit(id, text: "遅い") }
}
