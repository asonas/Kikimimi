import Foundation
import RecorderCore

/// The reference feature extractor's split of long audio, used for both roles: a window holds at most 35 s
/// (`max_audio_clip_s`), and a longer stretch is cut at the quietest 0.1 s within the window's last 5 s
/// (`overlap_chunk_second`). Windows do not overlap, so no words are decoded twice at a cut.
struct CohereWindows {
    static let sampleRate = 16_000
    static let maxSamples = 35 * sampleRate
    static let searchSamples = 5 * sampleRate
    static let quietSamples = 1_600
    /// What the after-recording role records as `chunking`.
    static let chunking = "quiet-35s"
    /// The level at or below which Core calls a track effectively silent (`TrackAudio.isEffectivelySilent`).
    static let silentPeak = Float(pow(10, -70.0 / 20))

    struct Window: Equatable {
        /// Index of the first sample in the whole input.
        var start: Int
        var samples: [Float]
        var end: Int { start + samples.count }
        var isSilent: Bool { samples.allSatisfy { abs($0) <= CohereWindows.silentPeak } }

        /// Segments timed from this window's first sample, retimed from the input's first sample.
        func placed(_ segments: [EngineSegmentDTO]) -> [EngineSegmentDTO] {
            let offset = Float(start) / Float(CohereWindows.sampleRate)
            return segments.map { var segment = $0; segment.start += offset; segment.end += offset; return segment }
        }
    }

    private var buffer: [Float] = []
    private var start = 0
    private var ended = false

    /// The next window of `source`, or nil when it is read. Holds at most 35 s plus one read in memory.
    mutating func next(from source: any MonoAudioSource) throws -> Window? {
        while !ended && buffer.count <= Self.maxSamples {
            let more = try source.read(Self.maxSamples)
            if more.isEmpty { ended = true } else { buffer += more }
        }
        guard !buffer.isEmpty else { return nil }
        let length = buffer.count <= Self.maxSamples ? buffer.count : Self.cut(buffer[...])
        let window = Window(start: start, samples: Array(buffer[..<length]))
        buffer.removeFirst(length)
        start += length
        return window
    }

    /// Every window of samples already in memory.
    static func split(_ samples: [Float]) -> [Window] {
        var windows: [Window] = []
        var start = 0
        while start < samples.count {
            let rest = samples[start...]
            let length = rest.count <= maxSamples ? rest.count : cut(rest)
            windows.append(Window(start: start, samples: Array(rest.prefix(length))))
            start += length
        }
        return windows
    }

    /// Length of the window that starts at `samples`' first element, which has more than `maxSamples` after it.
    /// The quietest block, by RMS, among whole `quietSamples` blocks of the search span; the first one on a tie.
    static func cut(_ samples: ArraySlice<Float>) -> Int {
        let searchStart = maxSamples - searchSamples
        var best = searchStart, lowest = Float.infinity
        var offset = 0
        while offset <= searchSamples - quietSamples {
            let from = samples.startIndex + searchStart + offset
            var sum: Float = 0
            for sample in samples[from..<(from + quietSamples)] { sum += sample * sample }
            let rms = (sum / Float(quietSamples)).squareRoot()
            if rms < lowest { lowest = rms; best = searchStart + offset }
            offset += quietSamples
        }
        return max(1, best)
    }
}

/// One audio file as 16 kHz mono, read front to back.
protocol MonoAudioSource: AnyObject {
    /// The file's length at 16 kHz, from its header. Only for progress.
    var estimatedSamples: Int { get }
    /// Up to `count` samples; empty once the whole file is read.
    func read(_ count: Int) throws -> [Float]
}
