import Foundation
import Observation

public enum VocabularyError: Error, Sendable, Equatable, LocalizedError {
    case emptyTerm
    /// A term or heard form over 64 characters.
    case tooLong
    case lineBreak
    /// A heard form shorter than 2 characters: in Japanese it would match far too widely.
    case heardTooShort(String)
    /// A heard form that is a term, the entry's own or another's: replacing it would rewrite a correct word.
    case heardIsTerm(String)
    /// `heard` already belongs to the entry for `term`.
    case heardBelongsTo(heard: String, term: String)
    /// The new term is a heard form of another entry: replacing it would rewrite this term.
    case termIsHeard(term: String, of: String)
    /// An edit that renames a term to another entry's term. Adding that term merges instead.
    case termExists(String)
    case notFound
    /// vocabulary.json could not be read or is from a newer app; nothing is written.
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .emptyTerm: "正しい表記を入力してください"
        case .tooLong: "表記は64文字以内にしてください"
        case .lineBreak: "表記に改行は入れられません"
        case .heardTooShort(let heard): "誤認識の表記「\(heard)」は2文字以上にしてください"
        case .heardIsTerm(let heard): "「\(heard)」は正しい表記なので、誤認識の表記にはできません"
        case .heardBelongsTo(let heard, let term): "「\(heard)」は「\(term)」の誤認識の表記として登録済みです"
        case .termIsHeard(let term, let of): "「\(term)」は「\(of)」の誤認識の表記として登録済みです"
        case .termExists(let term): "「\(term)」は登録済みです"
        case .notFound: "この用語は削除されています"
        case .unavailable: "用語集のファイルを読み込めないため、変更できません"
        }
    }
}

public enum VocabularyFileProblem: Error, Sendable, Equatable { case unreadable(String), newerSchema(Int) }

/// Single owner of the global vocabulary.json. Writes are atomic; memory changes only after the write succeeded.
@MainActor @Observable
public final class VocabularyStore {
    public private(set) var vocabulary: Vocabulary = .empty
    /// Non-nil: the file is kept as it is and every change throws `.unavailable`.
    public private(set) var problem: VocabularyFileProblem?
    private let file: URL
    private let now: @Sendable () -> Date
    private let atomicWrite: @Sendable (Data, URL) throws -> Void

    public convenience init(file: URL) {
        self.init(file: file, now: { Date() }, atomicWrite: { data, url in
            // Application Support/Kikimimi may not exist yet when the dictionary is the first thing the user saves.
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        })
    }

    init(file: URL, now: @escaping @Sendable () -> Date, atomicWrite: @escaping @Sendable (Data, URL) throws -> Void) {
        self.file = file; self.now = now; self.atomicWrite = atomicWrite
        switch Self.read(file) {
        case .success(let vocabulary): self.vocabulary = vocabulary
        case .failure(let problem): self.problem = problem
        }
    }

    /// Adds the proposal, or merges its heard forms into the entry with the same term (bumping `updatedAt`).
    /// Idempotent: adding the same proposal again changes only `updatedAt`. Trims and validates at this boundary,
    /// which is also where values edited on the proposal card are checked.
    @discardableResult
    public func add(_ proposal: VocabularyProposal, session: UUID?) throws -> VocabularyEntry {
        let (next, entry) = try writable().adding(proposal, session: session, id: UUID(), at: stamp())
        try save(next)
        return entry
    }

    /// Same validation as `add`, excluding the entry itself from conflict checks. Saving unchanged values writes nothing.
    public func update(_ id: UUID, term: String, heard: [String], note: String?) throws {
        try save(try writable().updating(id, term: term, heard: heard, note: note, at: stamp()))
    }

    /// Removing an entry that is already gone writes nothing.
    public func remove(_ id: UUID) throws {
        try save(try writable().removing(id))
    }

    private func writable() throws(VocabularyError) -> Vocabulary {
        guard problem == nil else { throw .unavailable }
        return vocabulary
    }

    private func save(_ next: Vocabulary) throws {
        guard next != vocabulary else { return }
        try atomicWrite(VocabularyFile.encode(next), file)
        vocabulary = next
    }

    /// Whole seconds, all the file keeps, so the value in memory equals the one read back.
    private func stamp() -> Date { Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)) }

    private static func read(_ file: URL) -> Result<Vocabulary, VocabularyFileProblem> {
        guard FileManager.default.fileExists(atPath: file.path) else { return .success(.empty) }
        do { return VocabularyFile.decode(try Data(contentsOf: file)) }
        catch { return .failure(.unreadable(String(describing: error))) }
    }
}

private struct VocabularyFile: Codable {
    static let currentSchemaVersion = 1
    var schemaVersion = currentSchemaVersion
    var entries: [VocabularyEntry]

    static func encode(_ vocabulary: Vocabulary) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(VocabularyFile(entries: vocabulary.entries))
    }

    /// The version is read before the entries, so a newer file whose entries have another shape is refused as newer.
    static func decode(_ data: Data) -> Result<Vocabulary, VocabularyFileProblem> {
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let header = try decoder.decode(Header.self, from: data)
            guard header.schemaVersion <= currentSchemaVersion else { return .failure(.newerSchema(header.schemaVersion)) }
            guard header.schemaVersion == currentSchemaVersion else { return .failure(.unreadable("schemaVersion \(header.schemaVersion)")) }
            return .success(Vocabulary(checking: try decoder.decode(VocabularyFile.self, from: data).entries))
        } catch {
            return .failure(.unreadable(String(describing: error)))
        }
    }
}

extension Vocabulary {
    /// For a file edited by hand. What breaks a rule is left out of memory: an entry whose term does, or only the heard
    /// form that does. The older entry keeps what two entries claim. The file itself changes at the next save.
    init(checking entries: [VocabularyEntry]) {
        var accepted = Vocabulary.empty
        var kept: [Int: VocabularyEntry] = [:]
        for offset in entries.indicesOldestFirst {
            let entry = entries[offset]
            guard !accepted.entries.contains(where: { $0.id == entry.id }),
                  let term = try? accepted.checkedTerm(entry.term, excluding: entry.id) else { continue }
            var checked = entry
            checked.term = term
            checked.heard = []
            for heard in Self.distinctForms(entry.heard) where (try? accepted.checkHeard(heard, term: term, excluding: entry.id)) != nil {
                checked.heard.append(heard)
            }
            checked.note = Self.note(entry.note)
            accepted = Vocabulary(entries: accepted.entries + [checked])
            kept[offset] = checked
        }
        self.init(entries: entries.indices.compactMap { kept[$0] })
    }

    /// The note that adding the proposal keeps instead of the one it brings: the entry for its term already has another.
    /// Shown before adding, so a note the user typed is never dropped unseen. Replacing the note would instead let a
    /// proposal overwrite what the user wrote.
    public func keptNote(for proposal: VocabularyProposal) -> String? {
        guard let brought = Self.note(proposal.note), let kept = entry(named: proposal.term)?.note, kept != brought else {
            return nil
        }
        return kept
    }

    private func entry(named term: String) -> VocabularyEntry? { entries.first { $0.term == Self.trimmed(term) } }

    func adding(_ proposal: VocabularyProposal, session: UUID?, id: UUID, at now: Date) throws(VocabularyError)
        -> (vocabulary: Vocabulary, entry: VocabularyEntry) {
        let existing = entry(named: proposal.term)
        let term = try checkedTerm(proposal.term, excluding: existing?.id)
        let heard = try checkedHeard(proposal.heard, term: term, excluding: existing?.id)
        var entry = existing ?? VocabularyEntry(id: id, term: term, heard: [], note: nil, session: session,
                                                addedAt: now, updatedAt: now)
        entry.heard += heard.filter { !entry.heard.contains($0) }
        entry.note = entry.note ?? Self.note(proposal.note)
        entry.updatedAt = now
        return (replacing(entry), entry)
    }

    func updating(_ id: UUID, term: String, heard: [String], note: String?, at now: Date) throws(VocabularyError) -> Vocabulary {
        guard var entry = entries.first(where: { $0.id == id }) else { throw .notFound }
        let term = try checkedTerm(term, excluding: id)
        let heard = try checkedHeard(heard, term: term, excluding: id)
        let note = Self.note(note)
        guard (term, heard, note) != (entry.term, entry.heard, entry.note) else { return self }
        entry.term = term; entry.heard = heard; entry.note = note; entry.updatedAt = now
        return replacing(entry)
    }

    func removing(_ id: UUID) -> Vocabulary { Vocabulary(entries: entries.filter { $0.id != id }) }

    private func replacing(_ entry: VocabularyEntry) -> Vocabulary {
        entries.contains { $0.id == entry.id }
            ? Vocabulary(entries: entries.map { $0.id == entry.id ? entry : $0 })
            : Vocabulary(entries: entries + [entry])
    }

    private func checkedTerm(_ raw: String, excluding id: UUID?) throws(VocabularyError) -> String {
        let term = Self.trimmed(raw)
        guard !term.isEmpty else { throw .emptyTerm }
        try Self.checkForm(term)
        for other in entries where other.id != id {
            if other.term == term { throw .termExists(term) }
            if other.heard.contains(term) { throw .termIsHeard(term: term, of: other.term) }
        }
        return term
    }

    private func checkedHeard(_ raw: [String], term: String, excluding id: UUID?) throws(VocabularyError) -> [String] {
        let heard = Self.distinctForms(raw)
        for form in heard { try checkHeard(form, term: term, excluding: id) }
        return heard
    }

    private func checkHeard(_ heard: String, term: String, excluding id: UUID?) throws(VocabularyError) {
        try Self.checkForm(heard)
        guard heard.count >= 2 else { throw .heardTooShort(heard) }
        guard heard != term else { throw .heardIsTerm(heard) }
        for other in entries where other.id != id {
            if other.term == heard { throw .heardIsTerm(heard) }
            if other.heard.contains(heard) { throw .heardBelongsTo(heard: heard, term: other.term) }
        }
    }

    private static func checkForm(_ form: String) throws(VocabularyError) {
        guard !form.contains(where: \.isNewline) else { throw .lineBreak }
        guard form.count <= 64 else { throw .tooLong }
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Trimmed, without empty strings or repeats, in the order given.
    private static func distinctForms(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.map(trimmed).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func note(_ raw: String?) -> String? {
        raw.map(trimmed).flatMap { $0.isEmpty ? nil : $0 }
    }
}
