import Foundation
import RecorderCore
import Testing
@testable import RecorderWhisper

private actor FakeSpeakerSession: SpeakerSession {
    var unloaded = false
    var speakerCounts: [Int?] = []
    let fail: Bool
    let block: Bool
    var gate: CheckedContinuation<Void, Never>?
    init(fail: Bool = false, block: Bool = false) { self.fail = fail; self.block = block }
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn] {
        speakerCounts.append(speakers)
        if block { await withCheckedContinuation { gate = $0 } }
        if fail { throw TranscriberError.engine("inference failed") }
        return [.init(start: 0, end: 1, voice: 0)]
    }
    func unload() async { unloaded = true }
    func release() { gate?.resume(); gate = nil }
}

private func fakeSpeakerDownload(_ base: URL) throws -> URL {
    let root = SpeakerModelSpec.root(base)
    for path in SpeakerModelSpec.weights {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
    }
    // The SDK returns a directory URL, which is not equal to the same path without the trailing slash
    return URL(fileURLWithPath: root.path, isDirectory: true)
}

private actor SpeakerDownloadAttempt {
    var attempts = 0
    func download(_ base: URL) throws -> URL {
        attempts += 1
        if attempts == 1 { throw TranscriberError.engine("download failed") }
        return try fakeSpeakerDownload(base)
    }
}

@Test func speakerInstallRetriesAndMissingWeightsInvalidateMarker() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let attempts = SpeakerDownloadAttempt(), session = FakeSpeakerSession()
    let separator = SpeakerKitSeparator(base: base, slot: ModelSlot(), download: { base, _ in
        try await attempts.download(base)
    }, loader: { _ in session })
    let service = await SpeakerSeparation(separator: separator, enabled: { true })
    await service.install()
    if case .failed = await service.status {} else { Issue.record("Expected failed install") }
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent(SpeakerModelSpec.marker).path))
    await service.install()
    #expect(await service.status == .ready)
    #expect(await session.unloaded)
    try FileManager.default.removeItem(at: SpeakerModelSpec.root(base).appendingPathComponent(SpeakerModelSpec.weights[0]))
    #expect(await separator.status() == .notInstalled)
    await #expect(throws: TranscriberError.modelNotInstalled) { try await separator.turns(in: base, speakers: nil) }
}

@Test(arguments: [false, true]) func speakerTurnsReleaseSlotOnSuccessAndFailure(_ failure: Bool) async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSpeakerSession(fail: failure)
    let separator = SpeakerKitSeparator(base: base, slot: slot, download: { base, _ in try fakeSpeakerDownload(base) }, loader: { _ in session })
    try await separator.install { _ in }
    do {
        let turns = try await separator.turns(in: base, speakers: nil)
        #expect(!failure && turns.count == 1)
    } catch { #expect(failure) }
    try await slot.acquire()
    #expect(await session.unloaded)
    await slot.release()
}

@Test(arguments: [nil, 3] as [Int?]) func speakerCountReachesSession(_ speakers: Int?) async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let session = FakeSpeakerSession()
    let separator = SpeakerKitSeparator(base: base, slot: ModelSlot(),
        download: { base, _ in try fakeSpeakerDownload(base) }, loader: { _ in session })
    try await separator.install { _ in }
    _ = try await separator.turns(in: base, speakers: speakers)
    #expect(await session.speakerCounts == [speakers])
}

@Test func speakerCancellationReturnsBeforeSDKButHoldsSlotUntilUnload() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), session = FakeSpeakerSession(block: true)
    let separator = SpeakerKitSeparator(base: base, slot: slot, download: { base, _ in try fakeSpeakerDownload(base) }, loader: { _ in session })
    try await separator.install { _ in }
    let task = Task { try await separator.turns(in: base, speakers: nil) }
    for _ in 0..<20000 { if await session.gate != nil { break }; await Task.yield() }
    #expect(await session.gate != nil)
    task.cancel()
    do { _ = try await task.value; Issue.record("Expected cancellation") } catch { #expect(error is CancellationError) }
    let waiter = Task { try await slot.acquire() }
    for _ in 0..<20000 { if await slot.waiting == 1 { break }; await Task.yield() }
    #expect(await slot.waiting == 1)
    await session.release()
    try await waiter.value
    #expect(await session.unloaded)
    await slot.release()
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct SpeakerKitIntegrationTests {
    @Test func installAndSeparateLocalAudio() async throws {
        let environment = ProcessInfo.processInfo.environment
        let audio = URL(fileURLWithPath: try #require(environment["IR_SPEAKER_AUDIO"]))
        let base = URL(fileURLWithPath: try #require(environment["IR_SPEAKER_BASE"]))
        let separator = LiveWhisper.voiceSeparator(base: base, slot: ModelSlot())
        let start = ContinuousClock.now
        try await separator.install { print("Speaker install: \($0)") }
        let speakers = try environment["IR_SPEAKER_COUNT"].map { value in
            try #require(Int(value))
        }
        let turns = try await separator.turns(in: audio, speakers: speakers)
        if let speakers { #expect(Set(turns.map(\.voice)).count <= speakers) }
        for voice in Set(turns.map(\.voice)).sorted() {
            print("Voice \(voice): \(turns.filter { $0.voice == voice }.map { "\($0.start)-\($0.end)" }.joined(separator: ", "))")
        }
        print("Speaker elapsed: \(start.duration(to: .now))")
        #expect(!turns.isEmpty)
    }
}
