import AVFoundation
import Foundation
import RecorderCore
import Testing
@testable import RecorderAudio

/// A microphone whose engines are scripted: each `make` opens the next one, and the last one repeats.
private final class FakeMicrophone: @unchecked Sendable {
    enum Engine {
        /// Delivers these, then stops with a failure, or goes on running without another chunk.
        case delivers([AudioChunk], thenFails: Bool)
        case cannotStart
        /// `start` never returns until the engine is stopped.
        case hangs
    }
    private let lock = NSLock()
    private var engines: [Engine]
    private var opened = 0
    private var stops = 0
    init(_ engines: [Engine]) { self.engines = engines }

    var openedCount: Int { lock.withLock { opened } }
    var stopCount: Int { lock.withLock { stops } }

    func open() -> any AudioSource {
        let engine = lock.withLock {
            defer { opened += 1 }
            return engines[min(opened, engines.count - 1)]
        }
        return Source(engine: engine) { self.lock.withLock { self.stops += 1 } }
    }

    private actor Source: AudioSource {
        let engine: Engine
        let onStop: @Sendable () -> Void
        var continuation: AsyncThrowingStream<AudioChunk, any Error>.Continuation?
        init(engine: Engine, onStop: @escaping @Sendable () -> Void) { self.engine = engine; self.onStop = onStop }
        func start() async throws -> AsyncThrowingStream<AudioChunk, any Error> {
            let pair = AsyncThrowingStream<AudioChunk, any Error>.makeStream()
            continuation = pair.continuation
            switch engine {
            case .cannotStart: throw AudioSourceFailure(code: .deviceLost, message: "Not connected")
            case .hangs: try? await Task.sleep(for: .seconds(2))
            case .delivers(let chunks, let fails):
                for chunk in chunks { pair.continuation.yield(chunk) }
                if fails { pair.continuation.finish(throwing: AudioSourceFailure(code: .formatChanged, message: "Reconfigured")) }
            }
            return pair.stream
        }
        func stop() async { onStop(); continuation?.finish() }
    }
}

private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ failure: TrackFailure?) { lock.withLock { values.append(failure?.message ?? "back") } }
    var all: [String] { lock.withLock { values } }
}

private func tone(at host: Double, seconds: Double = 0.5, rate: Double = 48_000, level: Float = 0.5) -> AudioChunk {
    .init(hostSeconds: host, sampleRate: rate, samples: [Float](repeating: level, count: Int(seconds * rate)))
}
private let quick = ResumingSource.Timing(firstChunk: .milliseconds(150), stall: .milliseconds(150), retries: [.milliseconds(10)], steady: .seconds(10))

private func until(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

/// Records what the microphone delivers and returns the spool's samples, with the failures the recorder reported.
private func record(_ microphone: FakeMicrophone, _ changes: Changes, timing: ResumingSource.Timing = quick,
                    until done: () -> Bool) async throws -> (samples: [Float], rate: Double, failures: [TrackFailure], gaps: Int?) {
    let folder = SessionFolder(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder.url) }
    let events = AsyncStream<CaptureEvent>.makeStream()
    let source = ResumingSource(timing: timing, make: microphone.open) { changes.add($0) }
    let recorder = TrackRecorder(track: .me, source: source, folder: folder, willWriteFirstSample: { _, _ in },
                                 emit: { events.continuation.yield($0) })
    await recorder.begin()
    await until(done)
    let diagnostics = await recorder.stop()
    events.continuation.finish()
    var failures: [TrackFailure] = []
    for await event in events.stream { if case .trackFailed(_, let failure) = event { failures.append(failure) } }
    guard FileManager.default.fileExists(atPath: folder.spool(.me).path) else { return ([], 0, failures, nil) }
    let file = try AVAudioFile(forReading: folder.spool(.me))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))),
            file.processingFormat.sampleRate, failures, diagnostics?.gapCount)
}

@Suite(.timeLimit(.minutes(1))) struct ResumingSourceTests {
    @Test func aReconfiguredMicrophoneGoesOnInItsPlace() async throws {
        let microphone = FakeMicrophone([.delivers([tone(at: 100)], thenFails: true), .cannotStart,
                                         .delivers([tone(at: 102, level: 0.25)], thenFails: false)])
        let changes = Changes()
        let result = try await record(microphone, changes) { changes.all.count == 2 }
        #expect(changes.all == ["Reconfigured", "back"])
        #expect(result.failures.isEmpty)
        #expect(result.gaps == 1)
        // 0.5 s of audio, silence up to 2 s after the first sample, 0.5 s of audio
        #expect(result.samples.count == 120_000)
        #expect(result.samples[23_000] == 0.5)
        #expect(result.samples[24_000..<96_000].allSatisfy { $0 == 0 })
        #expect(result.samples[97_000] == 0.25)
    }

    @Test(arguments: [44_100.0, 96_000]) func audioAtAnotherRateIsConvertedToTheFirst(rate: Double) async throws {
        let later = (0..<4).map { tone(at: 101 + Double($0) * 0.5, rate: rate, level: 0.25) }
        let microphone = FakeMicrophone([.delivers([tone(at: 100)], thenFails: true), .delivers(later, thenFails: false)])
        let changes = Changes()
        let result = try await record(microphone, changes) { changes.all.count == 2 }
        #expect(result.failures.isEmpty)
        #expect(result.rate == 48_000)
        // 3 s in all, less what the converter still holds
        #expect(abs(result.samples.count - 144_000) < 480)
        #expect(abs(result.samples[120_000] - 0.25) < 0.01)
    }

    @Test func aMicrophoneThatNeverDeliversIsOpenedAgain() async throws {
        let microphone = FakeMicrophone([.delivers([], thenFails: false), .delivers([tone(at: 100)], thenFails: false)])
        let changes = Changes()
        let result = try await record(microphone, changes) { changes.all.count == 2 }
        #expect(changes.all == ["No audio from the microphone", "back"])
        #expect(result.samples.count == 24_000)
    }

    @Test func aMicrophoneThatGoesQuietWithoutSayingSoIsOpenedAgain() async throws {
        let microphone = FakeMicrophone([.delivers([tone(at: 100)], thenFails: false), .delivers([tone(at: 101)], thenFails: false)])
        let changes = Changes()
        let result = try await record(microphone, changes) { changes.all.count >= 2 }
        #expect(changes.all.prefix(2) == ["No audio from the microphone", "back"])
        #expect(result.samples.count >= 72_000)
    }

    /// One interruption, however many attempts it takes, and the reason is kept when the audio never comes back.
    @Test func aMicrophoneThatStaysAwayIsTriedUntilTheRecordingEnds() async throws {
        let microphone = FakeMicrophone([.delivers([tone(at: 100)], thenFails: true), .cannotStart])
        let changes = Changes()
        let result = try await record(microphone, changes) { microphone.openedCount >= 6 }
        #expect(changes.all == ["Reconfigured"])
        #expect(result.failures == [TrackFailure(code: .formatChanged, message: "Reconfigured", atSeconds: 0.5)])
        #expect(result.samples.count == 24_000)
        let opened = microphone.openedCount
        try await Task.sleep(for: .milliseconds(100))
        #expect(microphone.openedCount == opened)
    }

    @Test func theEndOfTheRecordingDoesNotWaitForAMicrophoneThatHangs() async throws {
        let microphone = FakeMicrophone([.delivers([tone(at: 100)], thenFails: true), .hangs])
        let source = ResumingSource(timing: quick, make: microphone.open) { _ in }
        let stream = try await source.start()
        await until { microphone.openedCount == 2 }
        let started = ContinuousClock.now
        await source.stop()
        var frames = 0
        await #expect(throws: AudioSourceFailure.self) { for try await chunk in stream { frames += chunk.samples.count } }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(frames == 24_000)
        // The engine that came up too late is not left running with the microphone
        let stops = microphone.stopCount
        await until { microphone.stopCount > stops }
    }

    @Test func aMicrophoneThatCannotStartAtAllStillKeepsTheRecordingFromBeginning() async {
        let source = ResumingSource(timing: quick, make: FakeMicrophone([.cannotStart]).open) { _ in Issue.record("nothing was interrupted") }
        await #expect(throws: AudioSourceFailure.self) { _ = try await source.start() }
    }
}
