import Foundation
import Testing
@testable import RecorderCore

private let rate = Int(LiveAudioFrames.sampleRate)
private func loud(_ seconds: Double) -> [Float] { .init(repeating: 0.1, count: Int(seconds * Double(rate))) }
private func quiet(_ seconds: Double) -> [Float] { .init(repeating: 0, count: Int(seconds * Double(rate))) }
private func frames(_ track: Track = .remote, at seconds: Double, _ samples: [Float]) -> LiveAudioFrames {
    LiveAudioFrames(track: track, trackSeconds: seconds, samples: samples)
}

// MARK: Cutting utterances

@Test func cutterClosesAnUtteranceAfterQuietAndKeepsItsPositionInTheTrack() {
    var cutter = UtteranceCutter(track: .remote)
    let out = cutter.ingest(frames(at: 3, quiet(1) + loud(1.5) + quiet(1)))
    #expect(out.count == 1)
    let utterance = try! #require(out.first)
    #expect(utterance.track == .remote)
    // Starts with the pre-roll before the first loud frame.
    #expect(abs(utterance.start - (3 + 1 - cutter.preRoll)) < 0.031)
    #expect(utterance.duration >= 1.5 && utterance.duration < 1.5 + cutter.preRoll + cutter.closeAfter + 0.031)
}

@Test func cutterCutsLongSpeechAtTheMaximumLength() {
    var cutter = UtteranceCutter(track: .me)
    let out = cutter.ingest(frames(.me, at: 0, loud(25)))
    #expect(out.count == 2)
    #expect(out.allSatisfy { $0.duration <= cutter.maxLength + 0.031 })
    #expect(cutter.flush().count == 1)
}

@Test func cutterDropsClicksShorterThanSpeech() {
    var cutter = UtteranceCutter(track: .me)
    #expect(cutter.ingest(frames(.me, at: 0, quiet(1) + loud(0.1) + quiet(1))).isEmpty)
}

@Test func cutterClosesTheUtteranceAtAGapInTheAudio() {
    var cutter = UtteranceCutter(track: .remote)
    #expect(cutter.ingest(frames(at: 0, loud(1))).isEmpty)
    let out = cutter.ingest(frames(at: 5, loud(1)))
    #expect(out.count == 1)
    #expect(out.first.map { $0.start + $0.duration <= 1.001 } == true)
}

// MARK: Waiting for the model

private func utterance(_ track: Track, _ start: Double, seconds: Double = 5) -> Utterance {
    Utterance(track: track, start: start, samples: quiet(seconds))
}

@Test func queueServesTheOtherSideFirst() {
    var queue = LiveQueue()
    queue.push(utterance(.me, 0)); queue.push(utterance(.remote, 1)); queue.push(utterance(.me, 2))
    #expect(queue.pop().map { [$0.track.rawValue, "\($0.start)"] } == ["remote", "1.0"])
    #expect(queue.pop()?.start == 0)
    #expect(queue.pop()?.start == 2)
    #expect(queue.pop() == nil)
}

@Test func queueOverTheLimitDropsOwnSpeechFirst() {
    var queue = LiveQueue(limitSeconds: 20)
    queue.push(utterance(.remote, 0)); queue.push(utterance(.me, 1)); queue.push(utterance(.remote, 2))
    queue.push(utterance(.me, 3)); queue.push(utterance(.remote, 4))
    #expect(queue.dropped == 1)
    #expect(queue.items.map(\.start) == [0, 2, 3, 4])
    queue.push(utterance(.remote, 5)); queue.push(utterance(.remote, 6))
    #expect(queue.items.map(\.start) == [2, 4, 5, 6])
}

// MARK: Text while speaking

private func kind(_ work: LiveWork?) -> String {
    switch work {
    case .final(let u): "final \(u.track.rawValue)"
    case .interim(let u): "interim \(u.track.rawValue)"
    case nil: "none"
    }
}

@Test func closedUtterancesGoBeforeTextWhileSpeaking() async {
    let pipeline = LivePipeline()
    await pipeline.ingest(frames(.remote, at: 0, loud(3)))
    await pipeline.ingest(frames(.me, at: 0, loud(1) + quiet(1)))
    do { let got = kind(await pipeline.take()); #expect(got == "final self") }
    do { let got = kind(await pipeline.take()); #expect(got == "interim remote") }
}

@Test func anUtteranceIsTranscribedAgainOnlyOnceItGrew() async {
    let pipeline = LivePipeline()
    await pipeline.ingest(frames(.remote, at: 0, loud(1.5)))
    do { let got = kind(await pipeline.take()); #expect(got == "interim remote") }
    await pipeline.ingest(frames(.remote, at: 1.5, loud(0.5)))
    do { let got = kind(await pipeline.take()); #expect(got == "none") }
    await pipeline.ingest(frames(.remote, at: 2, loud(0.6)))
    do { let got = kind(await pipeline.take()); #expect(got == "interim remote") }
}

@Test func bothSidesSpeakingTakeTurns() async {
    let pipeline = LivePipeline()
    await pipeline.ingest(frames(.remote, at: 0, loud(1.5)))
    await pipeline.ingest(frames(.me, at: 0, loud(1.5)))
    do { let got = kind(await pipeline.take()); #expect(got == "interim remote") }
    do { let got = kind(await pipeline.take()); #expect(got == "interim self") }
    await pipeline.ingest(frames(.remote, at: 1.5, loud(1.2)))
    await pipeline.ingest(frames(.me, at: 1.5, loud(1.2)))
    do { let got = kind(await pipeline.take()); #expect(got == "interim remote") }
    do { let got = kind(await pipeline.take()); #expect(got == "interim self") }
}

// MARK: The recording's live transcription

private actor FakeLiveTranscriber: LiveTranscriber {
    var loads = 0, unloads = 0
    var failTranscribe = false
    func fail() { failTranscribe = true }
    nonisolated func identity(language: String) -> TranscriberIdentity {
        .init(engine: "fake-live", engineVersion: "1", model: "fake-live-model", language: language, chunking: "utterance")
    }
    func load() async throws { loads += 1 }
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        if failTranscribe { throw TranscriberError.engine("decoder died") }
        return [EngineSegmentDTO(start: 0, end: Float(samples.count) / Float(rate), text: "こんにちは",
                                 avgLogprob: -0.2, noSpeechProb: 0.01, compressionRatio: 1.2)]
    }
    func unload() async { unloads += 1 }
}

@MainActor private func waitUntil(_ predicate: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition did not become true")
}

@MainActor private func liveSession() async throws -> (SessionStore, SessionRef, CaptureLease, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(SessionDraft(company: "Acme", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease, root)
}

@Test @MainActor func liveLinesAreSavedWhileTheCaptureLeaseIsHeld() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    #expect(CaptureLease.isHeld(ref.folder.lock))
    let engine = FakeLiveTranscriber()
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: engine)
    sink.deliver(frames(at: 2, loud(1) + quiet(1)))
    await waitUntil { live.lines.count == 1 }
    let line = try #require(live.lines.first)
    #expect(line.track == .remote && line.text == "こんにちは")
    #expect(line.start >= 2 - 0.2 && line.start < 2.1)
    let saved = try String(contentsOf: ref.folder.live, encoding: .utf8)
    #expect(saved.contains("こんにちは"))
    await live.end()
    #expect(live.state == .off)
    await live.settle()
    #expect(await engine.loads == 1)
    #expect(await engine.unloads == 1)
}

// A recording's lines can come from different models over time, so each line says which one made it.
@Test @MainActor func savedLiveLinesCarryTheTranscribersIdentity() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let engine = FakeLiveTranscriber()
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: engine)
    sink.deliver(frames(at: 0, loud(1) + quiet(1)))
    sink.deliver(frames(at: 3, loud(1) + quiet(1)))
    await waitUntil { live.lines.count == 2 }
    await live.end()
    let rows = try String(contentsOf: ref.folder.live, encoding: .utf8).split(separator: "\n")
    #expect(rows.count == 2)
    struct Saved: Decodable { var transcriber: TranscriberIdentity }
    for row in rows {
        let data = Data(row.utf8)
        #expect(try JSONDecoder().decode(LiveLine.self, from: data).text == "こんにちは")
        #expect(try JSONDecoder().decode(Saved.self, from: data).transcriber == engine.identity(language: "ja"))
    }
}

// The text shown while speaking is not kept; the closed utterance's line takes its place under the same id, so the
// view does not fade the whole utterance in again.
@Test @MainActor func textWhileSpeakingBecomesTheLineUnderTheSameID() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: FakeLiveTranscriber())
    sink.deliver(frames(at: 0, loud(1.5)))
    await waitUntil { live.provisional[.remote] != nil }
    let shown = try #require(live.provisional[.remote])
    #expect(live.lines.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.live.path))
    sink.deliver(frames(at: 1.5, quiet(1)))
    await waitUntil { live.lines.count == 1 }
    #expect(live.lines.first?.id == shown.id)
    #expect(live.provisional[.remote] == nil)
    await live.end()
}

// Capture may stop delivering audio while nobody speaks. The last thing said must still appear.
@Test @MainActor func anUtteranceIsTranscribedWhenAudioStopsArriving() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: FakeLiveTranscriber())
    sink.deliver(frames(at: 0, loud(1)))
    await waitUntil { live.lines.count == 1 }
    await live.end()
}

@Test @MainActor func workOfAnEndedRecordingDoesNotReachTheNextOne() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let failing = FakeLiveTranscriber(), working = FakeLiveTranscriber()
    await failing.fail()
    let live = LiveTranscription(store: store, language: { "ja" })
    live.begin(ref, transcriber: failing).deliver(frames(at: 0, loud(1) + quiet(1)))
    await live.end()
    // The next recording gets its own transcriber: the ended one may still be loading or releasing its model.
    live.begin(ref, transcriber: working).deliver(frames(at: 3, loud(1) + quiet(1)))
    await live.settle()
    await waitUntil { live.lines.count == 1 }
    #expect(live.state == .running)
    await live.end()
}

@Test @MainActor func aFailedTranscriptionStopsOnlyTheLiveTranscription() async throws {
    let (store, ref, lease, root) = try await liveSession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let engine = FakeLiveTranscriber()
    await engine.fail()
    let live = LiveTranscription(store: store, language: { "ja" })
    let sink = live.begin(ref, transcriber: engine)
    sink.deliver(frames(at: 0, loud(1) + quiet(1)))
    await waitUntil { if case .failed = live.state { return true }; return false }
    // The capture loop keeps calling deliver after a failure; it must stay harmless.
    sink.deliver(frames(at: 2, loud(1) + quiet(1)))
    #expect(live.state == .failed(String(describing: TranscriberError.engine("decoder died"))))
    // The model goes as soon as the live transcription failed, not at the end of the recording.
    await waitUntil { await engine.unloads == 1 }
    await live.end()
    #expect(CaptureLease.isHeld(ref.folder.lock))
}

@Test func liveTranscriptionIsOffUnlessTurnedOn() throws {
    #expect(Settings().liveTranscription == false)
    var settings = Settings()
    settings.liveTranscription = true
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
    #expect(json["liveTranscription"] as? Bool == true)
    json.removeValue(forKey: "liveTranscription")
    let older = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(older.liveTranscription == false)
}
