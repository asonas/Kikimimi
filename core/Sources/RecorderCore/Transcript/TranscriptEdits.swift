import Foundation

/// One line of edits.jsonl. The file is append-only: an edit is withdrawn by appending a `revert`, never by rewriting.
public struct TranscriptEdit: Sendable, Equatable, Codable {
    /// The text the user gave one transcript line. It carries its own speaker and time range instead of pointing at
    /// segments, because a new transcription replaces every segment and the edit must still find its place.
    public struct Replacement: Sendable, Equatable, Codable {
        public var speaker: Track
        /// Session timeline. Locks out the segments of `speaker` in this range once `segmentIDs` no longer exist.
        public var start: Double, end: Double
        /// Empty hides the line.
        public var text: String
        /// The segments the line was made of when it was edited. While they exist, exactly these are locked out.
        public var segmentIDs: [String]
        public init(speaker: Track, start: Double, end: Double, text: String, segmentIDs: [String]) {
            self.speaker = speaker; self.start = start; self.end = end; self.text = text; self.segmentIDs = segmentIDs
        }
    }

    public var id: UUID
    public var at: Date
    /// Exactly one of `replace`, `revert` and `voice` is set; other combinations are ignored.
    public var replace: Replacement?
    /// The id of the edit to withdraw.
    public var revert: UUID?
    public var voice: VoiceChange?
    var isValid: Bool { [replace != nil, revert != nil, voice != nil].filter { $0 }.count == 1 }

    public init(id: UUID, at: Date, replace: Replacement? = nil, revert: UUID? = nil, voice: VoiceChange? = nil) {
        self.id = id; self.at = at; self.replace = replace; self.revert = revert; self.voice = voice
    }
}

enum TranscriptEdits {
    /// The replacements in force, in file order. Pure.
    /// A later replacement of the same line takes the place of the earlier one. Two replacements are of the same line
    /// when they share a segment: editing an edited line carries its `segmentIDs` over. Time ranges do not decide,
    /// because after a new transcription a line next to a locked range may overlap it and is still a line of its own.
    /// Reverting an edit does not bring back the one it had replaced: the line returns to the transcription.
    static func active(_ edits: [TranscriptEdit]) -> [(id: UUID, replacement: TranscriptEdit.Replacement)] {
        var result: [(id: UUID, replacement: TranscriptEdit.Replacement)] = []
        for edit in edits {
            guard edit.isValid else { continue }
            switch (edit.replace, edit.revert) {
            case (let new?, nil):
                result.removeAll { !Set($0.replacement.segmentIDs).isDisjoint(with: new.segmentIDs) }
                result.append((edit.id, new))
            case (nil, let target?):
                result.removeAll { $0.id == target }
            default: continue
            }
        }
        return result
    }
}
