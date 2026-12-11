import Foundation

/// Everything laid over segments.json when a transcript is read (ADR-0004, ADR-0011). It is built from the session
/// folder alone, so a render is a function of the folder and a render can be compared with what is on disk.
public struct TranscriptOverlay: Sendable, Equatable {
    public var edits: [TranscriptEdit]
    public var rules: ReplacementRules

    public init(edits: [TranscriptEdit] = [], rules: ReplacementRules = .none) {
        self.edits = edits; self.rules = rules
    }

    public static let none = TranscriptOverlay()
}
