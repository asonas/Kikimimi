import AVFoundation
import Foundation
import RecorderCore
import Testing
@testable import RecorderCohere

private actor FakeSession: CohereSession {
    var calls: [Int] = []
    var unloads = 0
    var gated = false
    var failure: TranscriberError?
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: Bool { gate != nil }

    func configure(gated: Bool = false, failure: TranscriberError? = nil) { self.gated = gated; self.failure = failure }
    func open() { gate?.resume(); gate = nil }

    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        calls.append(samples.count)
        if gated {
            await withTaskCancellationHandler {
                await withCheckedContinuation { gate = $0 }
            } onCancel: { Task { await self.open() } }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        let seconds = Float(samples.count) / 16_000
        return [.init(start: 0, end: seconds, text: "w\(calls.count)", avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)]
    }

    func unload() { unloads += 1 }
}

private final class FakeAudio: MonoAudioSource {
    private var samples: ArraySlice<Float>
    let estimatedSamples: Int
    init(_ samples: [Float]) { self.samples = samples[...]; estimatedSamples = samples.count }
    func read(_ count: Int) throws -> [Float] {
        let chunk = Array(samples.prefix(min(count, 100_000)))
        samples = samples.dropFirst(chunk.count)
        return chunk
    }
}

private func seconds(_ value: Double) -> Int { Int(value * 16_000) }

private func modelBase(installed: Bool = true) throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = base.appendingPathComponent("Cohere/nano")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard installed else { return base }
    var sizes: [String: Int64] = [:]
    for name in CohereSpec.installedFiles {
        let size = CohereSpec.nano.files.first { $0.name == name }?.size ?? 2
        try Data(count: Int(size)).write(to: folder.appendingPathComponent(name))
        sizes[name] = size
    }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(CohereInstalled(spec: .nano, sizes: sizes, installedAt: Date()))
        .write(to: folder.appendingPathComponent(CohereInstalled.file))
    return base
}

private func engine(_ base: URL, _ session: FakeSession, slot: ModelSlot = ModelSlot(), loads: Counter = Counter(),
                    audio: [URL: [Float]] = [:]) -> CohereEngine {
    CohereEngine(spec: .nano, base: base, slot: slot, loader: { _, _ in loads.add(); return session },
                 audio: { url in FakeAudio(audio[url] ?? []) })
}

private let remote = URL(fileURLWithPath: "/tmp/remote")
private let me = URL(fileURLWithPath: "/tmp/me")
private let speech = [Float](repeating: 0.1, count: seconds(4))

@Test func voiceWindowsPadOnlyRemoteAndKeepFileTimes() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    var samples = speech
    for i in seconds(2)..<seconds(2.1) { samples[i] = 0 }
    let session = FakeSession(), engine = engine(base, session, audio: [remote: samples, me: samples])
    let request = TranscribeRequest(audio: .init(me: me, remote: remote), language: "ja", remoteTurns: [
        .init(start: 0, end: 2, voice: 0), .init(start: 2, end: 4, voice: 1)])
    let result = try await engine.transcribe(request, progress: { _, _ in })
    #expect(await session.calls == [seconds(2.4), seconds(2.4), seconds(4)])
    #expect(result.remote?.map { [$0.start, $0.end] } == [[0, 2], [2, 4]])
    #expect(result.me?.map { [$0.start, $0.end] } == [[0, 4]])
    #expect(engine.cutsAtVoices)
    #expect(engine.identity(for: request).chunking == "voice-quiet-35s")
}

@Test(arguments: [0, 1, 2]) func unchangedWindowsWithoutVoiceChanges(_ kind: Int) async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let session = FakeSession(), engine = engine(base, session, audio: [remote: speech])
    let turns: [SpeakerTurn] = kind == 0 ? [] : kind == 1 ? [.init(start: .nan, end: .infinity, voice: 0)] :
        [.init(start: 0, end: 4, voice: 0)]
    let request = TranscribeRequest(audio: .init(remote: remote), language: "ja", remoteTurns: turns)
    let result = try await engine.transcribe(request, progress: { _, _ in })
    #expect(await session.calls == [seconds(4)])
    #expect(result.remote?.map { [$0.start, $0.end] } == [[0, 4]])
    #expect(engine.identity(for: request).chunking == "quiet-35s")
    #expect(engine.identity(for: .init(audio: .init(me: me), language: "ja", remoteTurns: turns)).chunking == "quiet-35s")
}

@Test func longVoiceWindowsStayWithinSessionLimitAndClipLateTurns() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let samples = [Float](repeating: 0.1, count: seconds(71))
    let session = FakeSession(), engine = engine(base, session, audio: [remote: samples])
    let request = TranscribeRequest(audio: .init(remote: remote), language: "ja", remoteTurns: [
        .init(start: 0, end: 50, voice: 0), .init(start: 50, end: 71, voice: 1),
        .init(start: 71, end: 73, voice: 2), .init(start: 900, end: 902, voice: 3)])
    let result = try #require(try await engine.transcribe(request, progress: { _, _ in }).remote)
    #expect(result.first?.start == 0)
    #expect(result.last?.end == 71)
    #expect(zip(result, result.dropFirst()).allSatisfy { $0.end == $1.start })
    #expect(await session.calls.allSatisfy { $0 <= CohereWindows.maxSamples })
}

// MARK: - Live

@Test func cohereCacheLimitFollowsTheRoleOnEachLoad() async throws {
    actor Loads {
        var limits: [Int] = []
        func append(_ limit: Int) { limits.append(limit) }
    }
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let loads = Loads(), session = FakeSession()
    let engine = CohereEngine(spec: .nano, base: base, slot: ModelSlot(), loader: { _, limit in
        await loads.append(limit)
        return session
    }, audio: { _ in FakeAudio(speech) })
    let live = engine.liveTranscriber()
    try await live.load()
    #expect(await loads.limits == [CohereMLXSession.liveCacheLimit])
    await live.unload()
    _ = try await engine.transcribe(.init(audio: .init(remote: remote), language: "ja"), progress: { _, _ in })
    #expect(await loads.limits == [CohereMLXSession.liveCacheLimit, CohereMLXSession.cacheLimit])
}

@Test func cohereLiveLoadWaitsWhileAnotherHolderHasTheSlot() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSession(), loads = Counter()
    let live = engine(base, session, slot: slot, loads: loads).liveTranscriber()
    try await slot.acquire()
    let loading = Task { try await live.load() }
    await eventually { await slot.waiting == 1 }
    #expect(loads.value == 0)
    await slot.release()
    try await loading.value
    #expect(try await live.transcribe(speech, language: "ja").map(\.text) == ["w1"])
    await live.unload()
    #expect(await session.unloads == 1)
    await expectFree(slot)
}

@Test func aCancelledCohereLiveLoadLeavesTheLineWithoutTakingTheSlot() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), loads = Counter()
    let live = engine(base, FakeSession(), slot: slot, loads: loads).liveTranscriber()
    try await slot.acquire()
    let loading = Task { try await live.load() }
    await eventually { await slot.waiting == 1 }
    loading.cancel()
    await #expect(throws: CancellationError.self) { try await loading.value }
    await slot.release()
    #expect(loads.value == 0)
    await expectFree(slot)
}

@Test func cohereLiveLoadOfAMissingModelFailsWithoutWaitingOrLoading() async throws {
    let base = try modelBase(installed: false); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), loads = Counter()
    try await slot.acquire()
    let live = engine(base, FakeSession(), slot: slot, loads: loads).liveTranscriber()
    await #expect(throws: TranscriberError.modelNotInstalled) { try await live.load() }
    #expect(loads.value == 0)
    #expect(await slot.waiting == 0)
    await slot.release()
}

// The service offers the download again only for a missing model, so a folder removed during the wait must read as one.
@Test func cohereLiveLoadOfAModelRemovedWhileWaitingReportsItMissing() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), loads = Counter()
    let live = engine(base, FakeSession(), slot: slot, loads: loads).liveTranscriber()
    try await slot.acquire()
    let loading = Task { try await live.load() }
    await eventually { await slot.waiting == 1 }
    try FileManager.default.removeItem(at: base.appendingPathComponent("Cohere/nano"))
    await slot.release()
    await #expect(throws: TranscriberError.modelNotInstalled) { try await loading.value }
    #expect(loads.value == 0)
    await expectFree(slot)
}

// MARK: - After recording

@Test func cohereTranscriptionWaitsForTheSlotAndLetsGoWhenDone() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSession(), loads = Counter()
    let engine = engine(base, session, slot: slot, loads: loads, audio: [remote: speech])
    try await slot.acquire()
    let running = Task { try await engine.transcribe(.init(audio: .init(remote: remote), language: "ja"), progress: { _, _ in }) }
    await eventually { await slot.waiting == 1 }
    #expect(loads.value == 0)
    await slot.release()
    let result = try await running.value
    #expect(result[.remote]?.map(\.text) == ["w1"])
    #expect(loads.value == 1)
    #expect(await session.unloads == 1)
    await expectFree(slot)
}

@Test func cohereTranscriptionLetsGoOfTheSlotWhenTheModelFails() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSession()
    await session.configure(failure: .engine("broken"))
    let engine = engine(base, session, slot: slot, audio: [remote: speech, me: speech])
    await #expect(throws: TranscriberError.engine("broken")) {
        try await engine.transcribe(.init(audio: .init(me: me, remote: remote), language: "ja"), progress: { _, _ in })
    }
    #expect(await session.calls.count == 1)
    #expect(await session.unloads == 1)
    await expectFree(slot)
}

@Test func cohereTranscriptionLetsGoOfTheSlotWhenCancelled() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSession()
    await session.configure(gated: true)
    let engine = engine(base, session, slot: slot, audio: [remote: speech, me: speech])
    let running = Task { try await engine.transcribe(.init(audio: .init(me: me, remote: remote), language: "ja"), progress: { _, _ in }) }
    await eventually { await session.waiting }
    running.cancel()
    await #expect(throws: TranscriberError.cancelled) { try await running.value }
    #expect(await session.calls.count == 1)
    #expect(await session.unloads == 1)
    await expectFree(slot)
}

@Test func cohereTranscriptionOfAMissingModelFailsWithoutWaitingOrLoading() async throws {
    let base = try modelBase(installed: false); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), loads = Counter()
    try await slot.acquire()
    let engine = engine(base, FakeSession(), slot: slot, loads: loads, audio: [remote: speech])
    await #expect(throws: TranscriberError.modelNotInstalled) {
        try await engine.transcribe(.init(audio: .init(remote: remote), language: "ja"), progress: { _, _ in })
    }
    #expect(loads.value == 0)
    #expect(await engine.status() == .notInstalled)
    await slot.release()
}

// A job keeps waiting for a missing model, where any other error fails it.
@Test func cohereTranscriptionOfAModelRemovedWhileWaitingReportsItMissing() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), loads = Counter()
    let engine = engine(base, FakeSession(), slot: slot, loads: loads, audio: [remote: speech])
    try await slot.acquire()
    let running = Task { try await engine.transcribe(.init(audio: .init(remote: remote), language: "ja"), progress: { _, _ in }) }
    await eventually { await slot.waiting == 1 }
    try FileManager.default.removeItem(at: base.appendingPathComponent("Cohere/nano"))
    await slot.release()
    await #expect(throws: TranscriberError.modelNotInstalled) { try await running.value }
    #expect(loads.value == 0)
    await expectFree(slot)
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Track, Double)] = []
    func append(_ track: Track, _ value: Double) { lock.withLock { values.append((track, value)) } }
    func of(_ track: Track) -> [Double] { lock.withLock { values.filter { $0.0 == track }.map(\.1) } }
}

// 70 s: speech until 32 s, silence until 62 s, speech to the end. The first window is cut where the silence starts,
// the silent window is never decoded, and each segment lands at its window's place in the file.
@Test func cohereTranscriptionPlacesWindowsInFileTimeAndSkipsSilentOnes() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    var track = [Float](repeating: 0.1, count: seconds(70))
    for index in seconds(32)..<seconds(62) { track[index] = 0 }
    let session = FakeSession(), progress = Progress()
    let engine = engine(base, session, audio: [remote: track, me: speech])
    let result = try await engine.transcribe(.init(audio: .init(me: me, remote: remote), language: "ja"),
                                             progress: progress.append)
    #expect(result[.remote]?.map { [$0.start, $0.end] } == [[0, 32], [62, 70]])
    #expect(result[.me]?.map { [$0.start, $0.end] } == [[0, 4]])
    #expect(await session.calls == [seconds(32), seconds(8), seconds(4)])
    for track in [Track.remote, .me] {
        let values = progress.of(track)
        #expect(values.first == 0); #expect(values.last == 1)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
    }
}

@Test func windowsHoldAtMost35SecondsAndCutAtTheQuietestPoint() {
    #expect(CohereWindows.split([Float](repeating: 0.1, count: seconds(35))).map(\.samples.count) == [seconds(35)])
    var samples = [Float](repeating: 0.1, count: seconds(80))
    for index in seconds(33)..<seconds(33.1) { samples[index] = 0.001 }
    let windows = CohereWindows.split(samples)
    // Cut at the quiet spot, then (all blocks alike) at the first block 30 s into the second window.
    #expect(windows.map(\.start) == [0, seconds(33), seconds(63)])
    #expect(windows.map(\.end).last == samples.count)
    #expect(windows.allSatisfy { $0.samples.count <= CohereWindows.maxSamples })
}

// Quiet only in the window's last 0.1 s (34.9 s to 35 s, in samples): the cut lands there, not 30 s in.
@Test func windowsCutAtAQuietBlockThatEndsTheWindow() {
    var samples = [Float](repeating: 0.1, count: seconds(40))
    for index in 558_400..<560_000 { samples[index] = 0.001 }
    #expect(CohereWindows.split(samples).map(\.start) == [0, 558_400])
}

@Test func audioFileIsReadAs16kHzMonoInBlocks() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000))
    buffer.frameLength = 144_000
    for frame in 0..<144_000 { buffer.floatChannelData![0][frame] = 0.5 * sin(Float(frame) * 2 * .pi * 440 / 48_000) }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)

    let file = try MonoAudioFile(url: url)
    #expect(file.estimatedSamples == 48_000)
    var samples: [Float] = []
    while true {
        let block = try file.read(10_000)
        if block.isEmpty { break }
        #expect(block.count <= 10_000)
        samples += block
    }
    #expect(abs(samples.count - 48_000) <= 32)
    let peak = samples.dropFirst(1_000).prefix(40_000).map(abs).max() ?? 0
    #expect(abs(peak - 0.5) < 0.02)
}
