import Foundation

/// The closed lines of one recording's last `window` seconds of speech per track, with their audio, to transcribe again
/// together once more speech follows them. A line that leaves the window is frozen: it is never transcribed again.
/// Pure. A rewrite replaces the text of lines by id; it never adds, removes, reorders or moves a line.
struct RecentSpeech {
    /// Lines and the quiet put between them, within the 30 s Whisper reads at a time.
    var window = 28.0
    var gap = 0.3
    /// How much of another line's audio a segment's timestamps may cover and still count as one line's.
    static let overlap = 0.15
    private struct Entry { var id: UUID; var samples: [Float]; var text: String; var locked: Bool }
    private var entries: [Track: [Entry]] = [:]
    /// Tracks with a line added since their last rewrite.
    private var grown: Set<Track> = []

    /// The `chunking` saved with rewritten lines, in the style of the after-recording `quiet-35s`.
    var chunking: String { "recent-\(Int(window))s" }

    func ids(of track: Track) -> [UUID] { entries[track]?.map(\.id) ?? [] }

    mutating func add(_ line: LiveLine, samples: [Float]) {
        var list = entries[line.track] ?? []
        list.append(Entry(id: line.id, samples: samples, text: line.text, locked: line.edit != nil))
        // The quiet between lines counts, so the joined audio fits in `window`
        func seconds(_ list: [Entry]) -> Double {
            Double(list.reduce(0) { $0 + $1.samples.count }) / LiveAudioFrames.sampleRate + gap * Double(max(0, list.count - 1))
        }
        while seconds(list) > window { list.removeFirst() }
        entries[line.track] = list
        grown.insert(line.track)
    }

    /// A line edited by hand keeps its text.
    mutating func lock(_ id: UUID, _ locked: Bool = true) {
        for track in Array(entries.keys) {
            if let index = entries[track]?.firstIndex(where: { $0.id == id }) { entries[track]?[index].locked = locked }
        }
    }

    /// The other side first. Once taken, a track waits for its next line.
    mutating func due() -> RewriteJob? {
        for track in [Track.remote, .me] where grown.contains(track) {
            grown.remove(track)
            guard let list = entries[track], list.count >= 2 else { continue }
            let quiet = [Float](repeating: 0, count: Int(gap * LiveAudioFrames.sampleRate))
            var samples: [Float] = []
            var parts: [RewriteJob.Part] = []
            for entry in list {
                if !samples.isEmpty { samples += quiet }
                parts.append(.init(id: entry.id, offset: Double(samples.count) / LiveAudioFrames.sampleRate,
                                   duration: Double(entry.samples.count) / LiveAudioFrames.sampleRate))
                samples += entry.samples
            }
            return RewriteJob(track: track, samples: samples, parts: parts)
        }
        return nil
    }

    /// The lines whose text changed. A segment belongs to the line its midpoint falls in, or the quiet after it. A line
    /// given no segment keeps its text; so do locked lines and lines frozen since the job was taken. Nothing changes when
    /// a segment spans two lines, in any line of the job.
    mutating func apply(_ job: RewriteJob, _ segments: [EngineSegmentDTO]) -> [(id: UUID, text: String)] {
        var texts: [UUID: [String]] = [:]
        for segment in LiveTranscription.kept(segments, track: job.track, duration: job.duration) {
            // A segment over two lines' audio cannot be split back into them; giving it to one would show its words twice
            let heard = job.parts.filter {
                min(segment.end, $0.offset + $0.duration) - max(segment.start, $0.offset) > Self.overlap
            }
            guard heard.count <= 1,
                  let part = job.parts.last(where: { $0.offset <= (segment.start + segment.end) / 2 }) ?? job.parts.first
            else { return [] }
            texts[part.id, default: []].append(segment.text)
        }
        var changed: [(id: UUID, text: String)] = []
        for part in job.parts {
            guard let text = texts[part.id]?.joined(separator: " "),
                  let index = entries[job.track]?.firstIndex(where: { $0.id == part.id }),
                  let entry = entries[job.track]?[index], !entry.locked, entry.text != text else { continue }
            entries[job.track]?[index].text = text
            changed.append((part.id, text))
        }
        return changed
    }
}

struct RewriteJob: Sendable, Equatable {
    struct Part: Sendable, Equatable { var id: UUID; var offset: Double; var duration: Double }
    var track: Track
    var samples: [Float]
    var parts: [Part]
    var duration: Double { Double(samples.count) / LiveAudioFrames.sampleRate }
}
