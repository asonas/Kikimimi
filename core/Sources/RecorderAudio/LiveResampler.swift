import AVFoundation
import RecorderCore

/// Hands a track's spooled audio to live transcription. The capture loop only enqueues a chunk with its spool position
/// (bounded; the oldest chunks are dropped); conversion to 16 kHz runs on a task of its own, so the spool never waits
/// for it. A conversion failure ends the feed for the rest of the recording.
final class LiveFeed: Sendable {
    private typealias Chunk = (position: Int, samples: [Float])
    private let continuation: AsyncStream<Chunk>.Continuation
    static let bufferedChunks = 500

    init(track: Track, sink: LiveAudioSink, sourceRate: Double) {
        let (stream, continuation) = AsyncStream.makeStream(of: Chunk.self, bufferingPolicy: .bufferingNewest(Self.bufferedChunks))
        self.continuation = continuation
        Task.detached(priority: .utility) {
            guard let resampler = LiveResampler(sourceRate: sourceRate) else { return }
            var expected: Int?
            var base = 0.0, produced = 0
            for await chunk in stream {
                // A gap (padding in the spool, or chunks dropped here) restarts the 16 kHz timeline at the spool position.
                if chunk.position != expected {
                    resampler.reset()
                    base = Double(chunk.position) / sourceRate; produced = 0
                }
                expected = chunk.position + chunk.samples.count
                guard let converted = resampler.convert(chunk.samples) else { return }
                guard !converted.isEmpty else { continue }
                sink.deliver(LiveAudioFrames(track: track, trackSeconds: base + Double(produced) / LiveAudioFrames.sampleRate,
                                             samples: converted))
                produced += converted.count
            }
        }
    }

    /// `position`: frame index of the first sample in the spool.
    func push(_ samples: [Float], at position: Int) { continuation.yield((position, samples)) }
    func finish() { continuation.finish() }
}

/// Mono Float32 at the source rate to mono Float32 at another, 16 kHz unless told otherwise. Keeps the converter's state across calls, so chunk
/// boundaries leave no clicks or lost frames.
final class LiveResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output: AVAudioFormat

    init?(sourceRate: Double, outputRate: Double = LiveAudioFrames.sampleRate) {
        guard sourceRate.isFinite, sourceRate >= 1,
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input; self.output = output; self.converter = converter
    }

    func reset() { converter.reset() }

    /// nil when the converter fails.
    func convert(_ samples: [Float]) -> [Float]? {
        guard !samples.isEmpty else { return [] }
        guard let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount((Double(samples.count) * output.sampleRate / input.sampleRate).rounded(.up)) + 64
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: target, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil else { return nil }
        return Array(UnsafeBufferPointer(start: target.floatChannelData![0], count: Int(target.frameLength)))
    }
}
