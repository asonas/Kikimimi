import Foundation

/// A word the user taught Kikimimi: how it is written, and the exact strings transcription produced instead.
public struct VocabularyEntry: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    /// The right form. Non-empty, one line, at most 64 characters, and no other entry's term or heard form.
    public var term: String
    /// Exact strings seen in transcripts, 2...64 characters each. Never a term; each belongs to exactly one entry, so the
    /// rules derived from all entries are a function.
    public var heard: [String]
    public var note: String?
    /// The recording whose chat proposed it. nil when added in Settings.
    public var session: UUID?
    public var addedAt: Date
    /// Bumped by every add or edit. The Whisper hint keeps the newest terms when it must drop some.
    public var updatedAt: Date

    /// Public: RecorderSummary tests build entries for prompt tests (memberwise inits are internal across modules).
    public init(id: UUID, term: String, heard: [String], note: String?, session: UUID?, addedAt: Date, updatedAt: Date) {
        self.id = id; self.term = term; self.heard = heard; self.note = note; self.session = session
        self.addedAt = addedAt; self.updatedAt = updatedAt
    }
}

/// What the model proposed in one answer, or that proposal as the user edited it on the card. No id and no state:
/// whether it was added is `Vocabulary.contains`.
public struct VocabularyProposal: Sendable, Hashable, Codable {
    public var term: String
    /// Empty for a term the model only wants spelled right (hint and prompt context, no replacement).
    public var heard: [String]
    public var note: String?

    public init(term: String, heard: [String], note: String?) {
        self.term = term; self.heard = heard; self.note = note
    }

    /// The rules this proposal alone would add, whatever is in the dictionary: what the card counts with `changes(in:)`.
    /// The card's values are not checked yet, so a heard form the store would refuse makes no rule.
    var rules: ReplacementRules { ReplacementRules(claims: [(term, heard)]) }
}

/// The dictionary at one moment. Every use of the dictionary goes through a derived property of this value.
public struct Vocabulary: Sendable, Equatable {
    public let entries: [VocabularyEntry]
    public static let empty = Vocabulary(entries: [])
    init(entries: [VocabularyEntry]) { self.entries = entries }

    /// Terms for the Whisper prompt, oldest `updatedAt` first: WhisperKit keeps the end of a prompt that is too long.
    public var hint: [String] { entries.oldestFirst.map(\.term) }

    public var rules: ReplacementRules { ReplacementRules(entries: entries) }

    /// Entries whose term or a heard form occurs in the recording's transcript, summary, memos or link titles, under the
    /// edge rule `ReplacementRules.apply` uses: "Kai" is not mentioned by "Kaizen". Only these are sent to the provider.
    /// Depends on the materials only, never on chat questions, so the chat grounding stays byte-stable across turns.
    public func relevant(to materials: SessionMaterials) -> [VocabularyEntry] {
        let texts = ([materials.transcript] + [materials.summary].compactMap { $0 } + materials.memos.map(\.text)
            + materials.links.compactMap(\.title)).map(Array.init)
        return entries.filter { entry in
            ([entry.term] + entry.heard).contains { form in
                let form = Array(form)
                return texts.contains { text in text.indices.contains { text.hasForm(form, at: $0) } }
            }
        }
    }

    /// True when every heard form of the proposal already belongs to an entry (to any term), or, for a term-only
    /// proposal, when an entry with that term exists. A card whose term the user edited before adding therefore still
    /// reads as added; a card whose heard forms the user removed is offered again with the removed ones.
    public func contains(_ proposal: VocabularyProposal) -> Bool {
        guard !proposal.heard.isEmpty else { return entries.contains { $0.term == proposal.term } }
        let heard = Set(entries.flatMap(\.heard))
        return proposal.heard.allSatisfy(heard.contains)
    }
}

extension [VocabularyEntry] {
    /// Oldest `updatedAt` first. Several entries can share a second, so ties keep the file order and every read agrees.
    var indicesOldestFirst: [Int] {
        indices.sorted { (self[$0].updatedAt, $0) < (self[$1].updatedAt, $1) }
    }

    var oldestFirst: [VocabularyEntry] { indicesOldestFirst.map { self[$0] } }
}

/// Rewrites misheard strings in transcript lines. Exact match, longest first, one left-to-right pass, never recursive.
/// A session reads its own copy (replacements.json), never the live dictionary, so rendering depends on the folder only.
public struct ReplacementRules: Sendable, Equatable, Codable {
    public struct Rule: Sendable, Equatable, Codable {
        public let from: String
        public let to: String
    }
    /// Sorted by `from`; `from` values are unique, at least 2 characters, and never equal to their `to`.
    public private(set) var rules: [Rule]
    /// Terms that contain some `from`. Matched as themselves, so an already-correct word is never rewritten.
    public private(set) var protected: [String]

    public static let none = ReplacementRules(rules: [], protected: [])

    /// Keeps the invariants whatever the input, since a decoded file may break them: the first rule for a `from` wins.
    init(rules: [Rule], protected: [String]) {
        var seen = Set<String>()
        self.rules = rules.filter { $0.from.count >= 2 && $0.from != $0.to && seen.insert($0.from).inserted }
            .sorted { $0.from < $1.from }
        self.protected = Array(Set(protected.filter { !$0.isEmpty })).sorted()
    }

    /// A `from` claimed twice goes to the entry with the earlier `updatedAt`. The store refuses that, but a hand-edited
    /// vocabulary.json must still derive one rule per `from`.
    init(entries: [VocabularyEntry]) {
        self.init(claims: entries.oldestFirst.map { ($0.term, $0.heard) })
    }

    /// `claims` in priority order. Every term is a protection candidate, including a term with no heard forms.
    fileprivate init(claims: [(term: String, heard: [String])]) {
        let rules = claims.flatMap { claim in claim.heard.map { Rule(from: $0, to: claim.term) } }
        let froms = rules.filter { $0.from.count >= 2 && $0.from != $0.to }.map(\.from)
        let protected = claims.map(\.term).filter { term in froms.contains { term.contains($0) } }
        self.init(rules: rules, protected: protected)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(rules: try container.decode([Rule].self, forKey: .rules),
                  protected: try container.decode([String].self, forKey: .protected))
    }

    public var isEmpty: Bool { rules.isEmpty }

    /// Pure. Candidates indexed by their first Character; at each position the longest exact match wins.
    /// A candidate whose first or last character is ASCII alphanumeric does not match where an ASCII alphanumeric
    /// sits just outside that edge ("api" does not match inside "rapid").
    public func apply(_ text: String) -> String { scan(text).text }

    /// How many places `apply` would change in `text`. What the proposal card shows.
    public func changes(in text: String) -> Int { scan(text).changes }

    private struct Candidate {
        let characters: [Character]
        /// nil for a protected word, written as itself.
        let replacement: String?

    }

    private func scan(_ text: String) -> (text: String, changes: Int) {
        guard !rules.isEmpty else { return (text, 0) }
        let candidates = rules.map { Candidate(characters: Array($0.from), replacement: $0.to) }
            + protected.map { Candidate(characters: Array($0), replacement: nil) }
        // A protected word equal to a `from` sorts first, so a hand-edited file still never rewrites a correct word.
        let index = Dictionary(grouping: candidates, by: { $0.characters[0] }).mapValues { bucket in
            bucket.sorted { ($0.characters.count, $0.replacement == nil ? 1 : 0) > ($1.characters.count, $1.replacement == nil ? 1 : 0) }
        }
        let characters = Array(text)
        var output = "", changes = 0, position = 0
        while position < characters.count {
            if let match = index[characters[position]]?.first(where: { characters.hasForm($0.characters, at: position) }) {
                if let replacement = match.replacement {
                    output += replacement
                    changes += 1
                } else {
                    output.append(contentsOf: match.characters)
                }
                position += match.characters.count
            } else {
                output.append(characters[position])
                position += 1
            }
        }
        return (output, changes)
    }
}

private extension [Character] {
    /// `form` sits at `start`, and an ASCII alphanumeric edge of it does not run on into an ASCII alphanumeric outside.
    func hasForm(_ form: [Character], at start: Int) -> Bool {
        let end = start + form.count
        guard !form.isEmpty, end <= count, self[start..<end].elementsEqual(form) else { return false }
        if form[0].isASCIIAlphanumeric, start > 0, self[start - 1].isASCIIAlphanumeric { return false }
        if form[form.count - 1].isASCIIAlphanumeric, end < count, self[end].isASCIIAlphanumeric { return false }
        return true
    }
}

private extension Character {
    /// Not `isLetter` alone: fullwidth and accented letters are letters too, and Japanese text needs no word boundary.
    var isASCIIAlphanumeric: Bool { isASCII && (isLetter || isNumber) }
}
