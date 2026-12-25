import Foundation
import RecorderCore

/// Block ranges around changes between sustained voices.
struct VoiceCuts {
    static let shortestBlocks = 10
    static let snapBlocks = 3
    static let longestSearchBlocks = 50
    let ranges: [Range<Int>]

    init(_ turns: [SpeakerTurn] = []) {
        struct Turn { var start: Int, end: Int, voice: Int, order: Int; var time: Double }
        struct Run { var voice: Int, start: Int, end: Int, spoken: Int }
        let valid = turns.enumerated().compactMap { index, turn -> Turn? in
            let limit = Double(7 * 24 * 60 * 60)
            guard turn.start.isFinite, turn.end.isFinite, turn.end > turn.start,
                  turn.start <= limit, turn.end <= limit else { return nil }
            let start = Int((max(0, turn.start) * 10).rounded())
            let end = Int((max(0, turn.end) * 10).rounded())
            guard end > start else { return nil }
            return Turn(start: start, end: end, voice: turn.voice, order: index, time: max(0, turn.start))
        }.sorted { $0.time == $1.time ? $0.order < $1.order : $0.time < $1.time }
        let edges = Set(valid.flatMap { [$0.start, $0.end] }).sorted()
        var active: [Turn] = [], next = 0, previous: Int?, runs: [Run] = []
        for (start, end) in zip(edges, edges.dropFirst()) {
            active.removeAll { $0.end <= start }
            while next < valid.count, valid[next].start <= start {
                active.append(valid[next]); next += 1
            }
            guard let voice = active.first(where: { $0.voice == previous })?.voice ?? active.first?.voice else {
                previous = nil; continue
            }
            previous = voice
            if runs.last?.voice == voice {
                runs[runs.count - 1].end = end
                runs[runs.count - 1].spoken += end - start
            } else { runs.append(Run(voice: voice, start: start, end: end, spoken: end - start)) }
        }
        while runs.count > 1 {
            let index = runs.indices.min { runs[$0].spoken < runs[$1].spoken }!
            guard runs[index].spoken < Self.shortestBlocks else { break }
            runs.remove(at: index)
            if index > 0, index < runs.count, runs[index - 1].voice == runs[index].voice {
                runs[index - 1].end = runs[index].end
                runs[index - 1].spoken += runs[index].spoken
                runs.remove(at: index)
            }
        }
        ranges = zip(runs, runs.dropFirst()).map { a, b in
            var lo = max(a.start + 1, min(a.end, b.start) - Self.snapBlocks)
            let hi = max(lo + 1, min(b.end, max(a.end, b.start) + Self.snapBlocks))
            lo = max(lo, hi - Self.longestSearchBlocks)
            return lo..<hi
        }
    }
}

/// The reference feature extractor's split of long audio, used for both roles: a window holds at most 35 s
/// (`max_audio_clip_s`), and a longer stretch is cut at the quietest 0.1 s within the window's last 5 s
/// (`overlap_chunk_second`). Windows do not overlap, so no words are decoded twice at a cut.
struct CohereWindows {
    static let sampleRate = 16_000
    static let maxSamples = 35 * sampleRate
    static let searchSamples = 5 * sampleRate
    static let quietSamples = 1_600
    static let paddingSamples = 3_200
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
        func placed(_ segments: [EngineSegmentDTO], padding: Int = 0) -> [EngineSegmentDTO] {
            let offset = Float(start) / Float(CohereWindows.sampleRate)
            let pad = Float(padding) / Float(CohereWindows.sampleRate)
            let duration = Float(samples.count) / Float(CohereWindows.sampleRate)
            return segments.map {
                var segment = $0
                if padding > 0 {
                    segment.start = min(duration, max(0, segment.start - pad))
                    segment.end = min(duration, max(segment.start, segment.end - pad))
                }
                segment.start += offset; segment.end += offset; return segment
            }
        }
    }

    private var buffer: [Float] = []
    private var start = 0
    private var ended = false
    private let cuts: VoiceCuts
    private var nextCut = 0
    private var resolvedCut: Int?
    var padding: Int { cuts.ranges.isEmpty ? 0 : Self.paddingSamples }

    init(cuts: VoiceCuts = VoiceCuts()) { self.cuts = cuts }

    /// The next window, buffering one window, its cut search and one read.
    mutating func next(from source: any MonoAudioSource) throws -> Window? {
        if !cuts.ranges.isEmpty { return try nextVoiceWindow(from: source) }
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

    private mutating func nextVoiceWindow(from source: any MonoAudioSource) throws -> Window? {
        let limit = Self.maxSamples - 2 * padding
        // One window, a cut search beyond its edge, and at most one read.
        let target = limit + VoiceCuts.longestSearchBlocks * Self.quietSamples
        while !ended && buffer.count <= target {
            let more = try source.read(Self.searchSamples)
            if more.isEmpty { ended = true } else { buffer += more }
        }
        guard !buffer.isEmpty else { return nil }
        var voiceEnd: Int?
        while nextCut < cuts.ranges.count {
            if let cut = resolvedCut {
                if cut <= start { resolvedCut = nil; nextCut += 1; continue }
                voiceEnd = cut; break
            }
            let range = cuts.ranges[nextCut]
            if range.upperBound * Self.quietSamples <= start { nextCut += 1; continue }
            if range.lowerBound * Self.quietSamples > start + limit { break }
            let lo = max(range.lowerBound, start / Self.quietSamples + 1)
            let hi = min(range.upperBound, (start + buffer.count) / Self.quietSamples)
            guard lo < hi else { nextCut += 1; continue }
            var best = lo * Self.quietSamples, lowest = Float.infinity
            for block in lo..<hi {
                let from = block * Self.quietSamples - start
                var sum: Float = 0
                for sample in buffer[from..<(from + Self.quietSamples)] { sum += sample * sample }
                let rms = (sum / Float(Self.quietSamples)).squareRoot()
                if rms < lowest { lowest = rms; best = block * Self.quietSamples }
            }
            resolvedCut = best
        }
        let length: Int
        if let voiceEnd, voiceEnd <= start + limit { length = voiceEnd - start }
        else if buffer.count <= limit { length = buffer.count }
        else { length = Self.cut(buffer[...], limit: limit) }
        let window = Window(start: start, samples: Array(buffer.prefix(length)))
        buffer.removeFirst(length); start += length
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
    static func cut(_ samples: ArraySlice<Float>, limit: Int = maxSamples) -> Int {
        let searchStart = limit - searchSamples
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
