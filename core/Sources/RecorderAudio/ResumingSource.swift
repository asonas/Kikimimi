import Foundation
import OSLog
import RecorderCore

/// Keeps one stream going over a source that dies. macOS stops an audio engine when its device is reconfigured, for
/// example when another app sets the sample rate, and the engine does not start again by itself. This makes a new source
/// and goes on, for as long as the recording runs. It never chooses another device: `make` always opens the same one.
///
/// Nothing is delivered while there is no source. Chunks carry host time, so `TrackClock` fills that stretch with
/// silence and what follows stays in its place.
actor ResumingSource: AudioSource {
    struct Timing: Sendable {
        /// Some devices, Bluetooth ones above all, take a while to deliver their first audio.
        var firstChunk = Duration.seconds(5)
        /// A microphone delivers all the time, silence too, so a pause this long means it has stopped without saying so.
        var stall = Duration.seconds(3)
        /// The pauses before the attempts; the last one repeats.
        var retries: [Duration] = [.milliseconds(300), .seconds(1), .seconds(2), .seconds(5)]
        /// Audio for this long makes the next interruption a new one, which starts at the first pause again.
        var steady = Duration.seconds(10)
    }
    private typealias Chunks = AsyncThrowingStream<AudioChunk, any Error>

    private let make: @Sendable () -> any AudioSource
    private let timing: Timing
    private let changed: @Sendable (TrackFailure?) -> Void
    private var output: Chunks.Continuation?
    private var source: (any AudioSource)?
    private var isReopening = false
    private var stopped = false
    private var pause: Task<Void, Never>?
    /// Why there is no audio now. nil: there is.
    private var failure: AudioSourceFailure?
    private var attempt = 0
    // Does not advance while the Mac sleeps, which is not a stall
    private var lastChunk = SuspendingClock.now
    private var firstChunk: SuspendingClock.Instant?
    private var stalled = false
    /// The rate of the first chunk, which the spool keeps to its end.
    private var rate: Double?
    private var resampler: (from: Double, LiveResampler)?

    /// `changed` gets the reason when the audio stops, and nil when it is back.
    init(timing: Timing = Timing(), make: @escaping @Sendable () -> any AudioSource, changed: @escaping @Sendable (TrackFailure?) -> Void) {
        self.timing = timing; self.make = make; self.changed = changed
    }

    /// Throws when the source cannot start at all: a recording does not begin without its microphone.
    func start() async throws -> AsyncThrowingStream<AudioChunk, any Error> {
        guard !stopped, source == nil else { throw CancellationError() }
        let source = make()
        self.source = source
        let chunks = try await source.start()
        guard !stopped else { await source.stop(); throw CancellationError() }
        let pair = Chunks.makeStream()
        output = pair.continuation
        Task { await run(chunks, from: source) }
        return pair.stream
    }

    /// What the source has buffered is still delivered; then the stream ends, with the reason if the audio was gone.
    func stop() async {
        guard !stopped else { return }
        stopped = true
        pause?.cancel()
        // A source that hangs while it starts must not hold up the end of the recording. `run` stops it once it returns.
        if isReopening { finish() } else { await source?.stop() }
    }

    private func finish() { output?.finish(throwing: failure) }

    private func run(_ first: Chunks, from firstSource: any AudioSource) async {
        var current: (chunks: Chunks, source: any AudioSource)? = (first, firstSource)
        while true {
            if let (chunks, source) = current {
                let reason = await forward(chunks, from: source)
                await source.stop()
                guard !stopped else { break }
                interrupt(reason)
            }
            let delay = timing.retries[min(attempt, timing.retries.count - 1)]
            attempt += 1
            let pause = Task { _ = try? await Task.sleep(for: delay) }
            self.pause = pause
            await pause.value
            guard !stopped else { break }
            current = await reopen()
            guard !stopped else { await current?.source.stop(); break }
        }
        finish()
    }

    private func reopen() async -> (chunks: Chunks, source: any AudioSource)? {
        let source = make()
        self.source = source
        isReopening = true
        defer { isReopening = false }
        do { return (try await source.start(), source) } catch {
            Logger.microphone.error("Attempt \(self.attempt) to resume failed: \(Self.describe(error).message, privacy: .public)")
            await source.stop()
            return nil
        }
    }

    /// Passes the audio on until it ends, and returns why it did.
    private func forward(_ chunks: Chunks, from source: any AudioSource) async -> AudioSourceFailure {
        lastChunk = .now; firstChunk = nil; stalled = false; resampler = nil
        let watch = Task { await stopWhenStalled(source) }
        defer { watch.cancel() }
        do {
            for try await chunk in chunks { deliver(chunk) }
        } catch { return Self.describe(error) }
        return AudioSourceFailure(code: .streamStopped, message: stalled ? "No audio from the microphone" : "Microphone stopped")
    }

    private func stopWhenStalled(_ source: any AudioSource) async {
        while !Task.isCancelled {
            let due = lastChunk + (firstChunk == nil ? timing.firstChunk : timing.stall)
            if SuspendingClock.now >= due {
                stalled = true
                await source.stop()
                return
            }
            try? await Task.sleep(until: due, clock: .suspending)
        }
    }

    private func deliver(_ chunk: AudioChunk) {
        guard !chunk.samples.isEmpty else { return }
        lastChunk = .now
        if firstChunk == nil { firstChunk = lastChunk }
        if let firstChunk, lastChunk - firstChunk >= timing.steady { attempt = 0 }
        if failure != nil {
            failure = nil
            Logger.microphone.notice("The microphone is back at \(chunk.sampleRate) Hz after \(self.attempt) attempts")
            changed(nil)
        }
        let rate = rate ?? chunk.sampleRate
        self.rate = rate
        guard chunk.sampleRate != rate else { output?.yield(chunk); return }
        if resampler?.from != chunk.sampleRate {
            resampler = LiveResampler(sourceRate: chunk.sampleRate, outputRate: rate).map { (chunk.sampleRate, $0) }
        }
        // Passed on as it is when it cannot be converted: the recorder refuses it and says why
        guard let samples = resampler?.1.convert(chunk.samples) else { output?.yield(chunk); return }
        output?.yield(.init(hostSeconds: chunk.hostSeconds, sampleRate: rate, samples: samples))
    }

    private func interrupt(_ reason: AudioSourceFailure) {
        Logger.microphone.error("The microphone stopped: \(reason.message, privacy: .public)")
        // Still the same interruption when a new source ended before it delivered anything
        guard failure == nil else { return }
        failure = reason
        changed(TrackFailure(code: reason.code, message: reason.message))
    }

    private static func describe(_ error: any Error) -> AudioSourceFailure {
        error as? AudioSourceFailure ?? AudioSourceFailure(code: .streamStopped, message: String(describing: error))
    }
}

extension Logger {
    static let microphone = Logger(subsystem: "as.ason.Kikimimi", category: "microphone")
}
