import Foundation

// MARK: - Session timeline

/// Pure. Owns the rule "how do two independently started tracks become one timeline".
enum SessionTimeline {
    /// t = 0 is the earliest `firstSampleHostSeconds` among present tracks. Offsets are therefore all >= 0.
    /// Derived on demand; never stored (meta.json keeps only the first-sample facts).
    static func offsets(of tracks: PerTrack<TrackMeta>) -> PerTrack<Double> {
        guard let origin = tracks.present.compactMap({ $0.1.firstSampleHostSeconds }).min() else { return .init() }
        return .init(me: tracks.me?.firstSampleHostSeconds.map { $0 - origin },
                     remote: tracks.remote?.firstSampleHostSeconds.map { $0 - origin })
    }

    /// max over tracks of (offset + audio duration). The only definition of "duration" in the system.
    static func duration(of meta: SessionMeta) -> Double {
        let offsets = offsets(of: meta.tracks)
        return meta.tracks.present.compactMap { track, value in
            guard let audio = value.audio, let offset = offsets[track] else { return nil as Double? }
            return offset + audio.durationSeconds
        }.max() ?? 0
    }
}

/// Pure. Shifts each track's engine segments by its offset and merges into one total order:
/// (start, end, track.mergeRank, original index). Deterministic, so tests can compare whole arrays.
enum TimelineBuilder {
    enum BuildError: Error, Sendable, Equatable { case missingOffset(Track) }

    static func build(tracks: PerTrack<[EngineSegment]>, offsets: PerTrack<Double>,
                      makeID: () -> String = { UUID().uuidString }) throws -> [TimelineSegment] {
        var merged: [(TimelineSegment, Int)] = []
        for (track, segments) in tracks.present {
            guard !segments.isEmpty else { continue }
            guard let offset = offsets[track] else { throw BuildError.missingOffset(track) }
            for (index, value) in segments.enumerated() {
                merged.append((TimelineSegment(voice: value.voice, id: "", start: value.start + offset, end: value.end + offset,
                    speaker: track, text: value.text, avgLogprob: value.avgLogprob,
                    noSpeechProb: value.noSpeechProb, compressionRatio: value.compressionRatio), index))
            }
        }
        return merged.sorted {
            if $0.0.start != $1.0.start { return $0.0.start < $1.0.start }
            if $0.0.end != $1.0.end { return $0.0.end < $1.0.end }
            if $0.0.speaker != $1.0.speaker { return $0.0.speaker.mergeRank < $1.0.speaker.mergeRank }
            return $0.1 < $1.1
        }.map { var segment = $0.0; segment.id = makeID(); return segment }
    }
}

// MARK: - Reading policy (applied at render time, never persisted)

struct ReadingPolicy: Sendable, Equatable {
    /// Drop when `noSpeechProb > noSpeechMax && avgLogprob < logprobMin` (Whisper's own silence rule).
    var noSpeechMax = 0.6, logprobMin = -1.0
    /// Drop repetition loops.
    var compressionRatioMax = 2.4
    /// Drop text with no letters/digits/CJK (".", "…", "♪").
    var dropSymbolOnly = true
    /// Drop exact normalized stock phrases ("ご視聴ありがとうございました" etc.), regardless of confidence.
    var stockHallucinations: Set<String> = ["ご視聴ありがとうございました", "チャンネル登録お願いします", "字幕:"]
    /// Merge consecutive same-speaker segments if the gap is below this and the merged line stays under `maxLineSeconds`.
    var coalesceGap = 2.0, maxLineSeconds = 45.0
    static let standard = ReadingPolicy()

    /// Also drops a segment that `hint` says only repeats the prompt.
    func excludes(_ segment: TimelineSegment, hint: ReadingHint = .none) -> Bool {
        if segment.noSpeechProb > noSpeechMax && segment.avgLogprob < logprobMin { return true }
        if hint.isEcho(segment.text) { return true }
        if segment.compressionRatio > compressionRatioMax { return true }
        if dropSymbolOnly && !segment.text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) { return true }
        func phrase(_ text: String) -> String {
            var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            while let last = text.unicodeScalars.last, CharacterSet.punctuationCharacters.contains(last) {
                text.unicodeScalars.removeLast()
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return stockHallucinations.contains { phrase($0) == phrase(segment.text) }
    }
}

/// segments.json's hint, as the reading policy compares text with it. Whisper can repeat its prompt where nobody speaks,
/// and the prompt ends with the hint's terms joined by "、". The recording's own words before them are not read here:
/// nobody checked them, and speech made only of them would be lost (ADR-0013).
struct ReadingHint: Sendable {
    private let terms: [[Substring]]
    static let none = ReadingHint(nil)

    init(_ hint: [String]?) { terms = (hint ?? []).map(Self.pieces).filter { !$0.isEmpty } }

    private static func pieces(_ text: String) -> [Substring] {
        text.split { $0.isWhitespace || "、,，。".contains($0) }
    }

    /// True when `text` is two or more hint terms and nothing else but separators. A term with a space in it counts as
    /// one term, so a lone "Claude Code" is speech and "Claude Code、Kikimimi" is an echo.
    func isEcho(_ text: String) -> Bool {
        guard !terms.isEmpty else { return false }
        let pieces = Self.pieces(text)
        // most[i]: the most whole terms that pieces[..<i] is exactly made of, nil when it is not made of terms.
        var most = [Int?](repeating: nil, count: pieces.count + 1)
        most[0] = 0
        for start in pieces.indices {
            guard let count = most[start] else { continue }
            for term in terms where pieces[start...].starts(with: term) {
                most[start + term.count] = max(most[start + term.count] ?? 0, count + 1)
            }
        }
        return (most[pieces.count] ?? 0) >= 2
    }
}

public struct TranscriptLine: Sendable, Equatable, Identifiable {
    public internal(set) var start: Double
    public internal(set) var end: Double
    public internal(set) var speaker: Track
    public internal(set) var text: String
    /// The segments this line shows. For an edited line, the ones it showed when the edit was made.
    public internal(set) var segmentIDs: [String]
    /// Set when the line is a manual edit. Such a line is locked: no segment replaces it.
    public internal(set) var editID: UUID?
    public internal(set) var voice: Int? = nil
    public internal(set) var voicedSegmentIDs: [String] = []
    public var speakerLabel: String { speaker == .me ? "自分" : voice.map(VoiceLabel.text) ?? "相手" }
    public var id: String { editID?.uuidString ?? segmentIDs.first ?? "" }
    /// Same timeline timestamp used in Markdown, including recordings longer than 24 hours.
    public var timestamp: String { TranscriptTimestamp.format(start) }
}

enum TranscriptReader {
    /// overlay edits -> filter -> coalesce -> replacement rules on the lines that are not edits. Pure.
    /// `includeHidden` also returns the lines an edit emptied, with empty text, so that a viewer can offer to restore them.
    static func lines(from file: SegmentsFile, overlay: TranscriptOverlay = .none,
                      policy: ReadingPolicy = .standard, includeHidden: Bool = false) -> [TranscriptLine] {
        let segments = file.segments, hint = ReadingHint(file.hint)
        let known = Set(segments.map(\.id))
        let voices = EffectiveVoices.values(segments, edits: overlay.edits)
        let locked = TranscriptEdits.active(overlay.edits).map { edit in
            (id: edit.id, replacement: edit.replacement, ids: Set(edit.replacement.segmentIDs),
             // False once a new transcription has replaced the segments the edit was made on.
             current: edit.replacement.segmentIDs.contains(where: known.contains))
        }
        func owner(of segment: TimelineSegment) -> Int? {
            if let exact = locked.firstIndex(where: { $0.current && $0.ids.contains(segment.id) }) { return exact }
            // The ids are gone, so the time range decides. By midpoint: a segment that straddles the edge of the
            // range must appear exactly once, either as itself or as part of the edit.
            let middle = (segment.start + segment.end) / 2
            let candidates = locked.indices.filter {
                let edit = locked[$0]
                return !edit.current && edit.replacement.speaker == segment.speaker
                    && edit.replacement.start <= middle && middle <= edit.replacement.end
            }
            // Several ranges can hold the midpoint. The narrowest wins, by a rule that depends neither on the order of
            // edits.jsonl nor on the id of the edit, which both change when a line is edited again: that must not move it.
            return candidates.min { a, b in
                let (x, y) = (locked[a].replacement, locked[b].replacement)
                if x.end - x.start != y.end - y.start { return x.end - x.start < y.end - y.start }
                if x.start != y.start { return x.start < y.start }
                return x.segmentIDs.lexicographicallyPrecedes(y.segmentIDs)
            }
        }
        func line(_ index: Int) -> TranscriptLine {
            let edit = locked[index]
            let covered = segments.indices.filter { owners[$0] == index }.map { segments[$0] }
            return TranscriptLine(start: edit.replacement.start, end: edit.replacement.end, speaker: edit.replacement.speaker,
                                  text: edit.replacement.text, segmentIDs: edit.replacement.segmentIDs, editID: edit.id,
                                  voice: EffectiveVoices.dominant(covered, values: voices), voicedSegmentIDs: covered.map(\.id))
        }
        let owners = segments.map(owner(of:))
        // An edit whose range no segment falls in any more still shows, at its time.
        var orphans = locked.indices.filter { !owners.contains($0) }.map(line).sorted {
            if ($0.start, $0.end, $0.speaker.mergeRank) != ($1.start, $1.end, $1.speaker.mergeRank) {
                return ($0.start, $0.end, $0.speaker.mergeRank) < ($1.start, $1.end, $1.speaker.mergeRank)
            }
            return $0.segmentIDs.lexicographicallyPrecedes($1.segmentIDs)
        }[...]

        // An edit takes the place of the first segment it locks, so the order among lines that start together holds.
        var result: [TranscriptLine] = []
        var placed = Set<Int>()
        for (segment, owner) in zip(segments, owners) {
            while let next = orphans.first,
                  (next.start, next.end, next.speaker.mergeRank) < (segment.start, segment.end, segment.speaker.mergeRank) {
                result.append(orphans.removeFirst())
            }
            if let index = owner {
                if placed.insert(index).inserted { result.append(line(index)) }
            } else if !policy.excludes(segment, hint: hint) {
                // An edited line never coalesces: joining across it would put later speech before it.
                if let last = result.last, last.editID == nil, last.speaker == segment.speaker, last.voice == voices[segment.id],
                   segment.start - last.end < policy.coalesceGap,
                   max(last.end, segment.end) - last.start < policy.maxLineSeconds {
                    result[result.count - 1].text += " " + segment.text
                    result[result.count - 1].end = max(last.end, segment.end)
                    result[result.count - 1].segmentIDs.append(segment.id)
                    result[result.count - 1].voicedSegmentIDs.append(segment.id)
                } else {
                    result.append(TranscriptLine(start: segment.start, end: segment.end, speaker: segment.speaker,
                                                 text: segment.text, segmentIDs: [segment.id], voice: voices[segment.id], voicedSegmentIDs: [segment.id]))
                }
            }
        }
        result += orphans
        // Last: the reading policy judges what the engine wrote, a heard form may span segments joined into one line,
        // and a line the user wrote is final.
        for index in result.indices where result[index].editID == nil {
            result[index].text = overlay.rules.apply(result[index].text)
        }
        // Hidden lines leave only now: while coalescing they kept their neighbours apart, as they do in the viewer.
        return includeHidden ? result : result.filter { !$0.text.isEmpty }
    }
}

// MARK: - Markdown

enum TranscriptRenderer {
    /// DESIGN §6 format. Front matter values are emitted as YAML double-quoted scalars with escaping
    /// (company names may contain ':' '"' '#'). Labels: self -> "自分", remote -> "相手".
    /// Timestamp is HH:MM:SS from timeline start, floor-ed, hours not capped at 24.
    static func render(meta: SessionMeta, segments: SegmentsFile, overlay: TranscriptOverlay = .none,
                       policy: ReadingPolicy = .standard) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: meta.timeZone) ?? TimeZone(secondsFromGMT: 0)!
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: meta.startedAt)
        var lines = ["---", "type: interview-log"]
        if let company = meta.company {
            lines.append("company: \(YAMLScalar.quoted(company))")
        } else if let title = meta.title {
            lines.append("title: \(YAMLScalar.quoted(title))")
        }
        lines += ["date: \(YAMLScalar.quoted(date))",
                     "duration: \(YAMLScalar.quoted(TranscriptTimestamp.format(SessionTimeline.duration(of: meta))))", "---", "",
                     "# \(sessionHeading(meta))（\(date)）", ""]
        if let event = meta.event {
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            lines += ["予定: \(heading(event.title))（\(formatter.string(from: event.start))〜\(formatter.string(from: event.end))）", ""]
        }
        lines += TranscriptReader.lines(from: segments, overlay: overlay, policy: policy).map {
            "[\($0.timestamp) \($0.speakerLabel)] \($0.text)"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func sessionHeading(_ meta: SessionMeta) -> String {
        if let company = meta.company { return "\(heading(company)) \(heading(meta.title ?? "面接"))" }
        return heading(meta.title ?? "録音")
    }

    static func heading(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

enum YAMLScalar {
    static func quoted(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5c: result += "\\\\"
            case 0x0a: result += "\\n"
            case 0x0d: result += "\\r"
            case 0x09: result += "\\t"
            case 0...0x1f, 0x7f...0x9f, 0x2028, 0x2029: result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

public enum TranscriptTimestamp {
    /// The inverse of `format`, accepting only whole HH:MM:SS timestamps.
    public static func seconds(_ text: String) -> Int? {
        guard text.range(of: #"^[0-9]{2,}:[0-5][0-9]:[0-5][0-9]$"#, options: .regularExpression) != nil else { return nil }
        let parts = text.split(separator: ":")
        guard let hours = Int(parts[0]), let minutes = Int(parts[1]), let seconds = Int(parts[2]),
              hours <= (Int.max - minutes * 60 - seconds) / 3600 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    public static func format(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(0, seconds.rounded(.down)) : 0
        return String(format: "%02.0f:%02.0f:%02.0f", (whole / 3600).rounded(.down),
            (whole.truncatingRemainder(dividingBy: 3600) / 60).rounded(.down), whole.truncatingRemainder(dividingBy: 60))
    }
}

/// The times that lead the lines of a transcript as a model is given it: "[00:12:03 相手] …" after a recording and
/// "[00:12:03] 相手: …" during one. A summary may name no other time.
public struct TranscriptTimes: Sendable, Equatable {
    /// Whole seconds, in line order.
    public let seconds: [Int]
    private let membership: Set<Int>

    public init(_ transcript: String) {
        seconds = transcript.components(separatedBy: "\n").compactMap { line in
            guard let range = line.range(of: #"^\[[0-9]{2,}:[0-5][0-9]:[0-5][0-9](?=\]|\s)"#, options: .regularExpression) else { return nil }
            return TranscriptTimestamp.seconds(String(line[range].dropFirst()))
        }
        membership = Set(seconds)
    }

    public func contains(_ seconds: Int) -> Bool { membership.contains(seconds) }
}
