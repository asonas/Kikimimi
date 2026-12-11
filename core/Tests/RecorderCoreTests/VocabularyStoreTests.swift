import Foundation
@testable import RecorderCore
import Testing

/// Called only from the main actor, through the store.
private final class Disk: @unchecked Sendable {
    var seconds: Double = 1_000.75
    var writes = 0
    var failing = false
}

private struct WriteFailed: Error {}

@MainActor
private func store(_ file: URL, _ disk: Disk) -> VocabularyStore {
    VocabularyStore(file: file, now: { Date(timeIntervalSince1970: disk.seconds) }, atomicWrite: { data, url in
        if disk.failing { throw WriteFailed() }
        disk.writes += 1
        try data.write(to: url, options: .atomic)
    })
}

private func temporaryFile() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("vocabulary.json")
}

private func proposal(_ term: String, _ heard: [String] = [], note: String? = nil) -> VocabularyProposal {
    VocabularyProposal(term: term, heard: heard, note: note)
}

private func refusal(_ body: () throws -> Void) -> VocabularyError? {
    do { try body(); return nil } catch { return error as? VocabularyError }
}

@MainActor @Test func anAddedEntryIsSavedAndReadBackEqual() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let session = UUID()
    let vocabulary = store(file, disk)
    let entry = try vocabulary.add(proposal(" Kikimimi ", ["ききみみ", " ", "キキミミ", "ききみみ"], note: " 製品名 "), session: session)

    #expect(entry.term == "Kikimimi")
    #expect(entry.heard == ["ききみみ", "キキミミ"])
    #expect(entry.note == "製品名")
    #expect(entry.session == session)
    #expect(entry.addedAt == Date(timeIntervalSince1970: 1_000))
    #expect(vocabulary.vocabulary.entries == [entry])
    #expect(store(file, disk).vocabulary == vocabulary.vocabulary)
}

@MainActor @Test func addingTheSameProposalAgainOnlyMovesUpdatedAt() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    let first = try vocabulary.add(proposal("Kikimimi", ["ききみみ"], note: "製品名"), session: UUID())
    try vocabulary.add(proposal("kinari", ["きなりす"]), session: nil)
    disk.seconds = 2_000
    let again = try vocabulary.add(proposal("Kikimimi", ["ききみみ"], note: "別のメモ"), session: UUID())

    var expected = first
    expected.updatedAt = Date(timeIntervalSince1970: 2_000)
    #expect(again == expected)
    #expect(vocabulary.vocabulary.entries.map(\.term) == ["Kikimimi", "kinari"])
    #expect(vocabulary.vocabulary.hint == ["kinari", "Kikimimi"])
}

@MainActor @Test func addingToAnExistingTermMergesItsHeardForms() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    let first = try vocabulary.add(proposal("Kikimimi"), session: nil)
    let merged = try vocabulary.add(proposal("Kikimimi", ["キキミミ", "ききみみ"], note: "製品名"), session: UUID())

    #expect(merged.id == first.id)
    #expect(merged.heard == ["キキミミ", "ききみみ"])
    #expect(merged.note == "製品名")
    #expect(merged.session == nil)
    try vocabulary.add(proposal("Kikimimi", ["ききみみ", "聞き耳"]), session: nil)
    #expect(vocabulary.vocabulary.entries.map(\.heard) == [["キキミミ", "ききみみ", "聞き耳"]])
}

@MainActor @Test func aNoteThatAddingWouldNotKeepIsKnownBeforeAdding() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    try vocabulary.add(proposal("Kikimimi", ["ききみみ"], note: "製品名"), session: nil)
    try vocabulary.add(proposal("Cohere"), session: nil)

    let typed = proposal(" Kikimimi ", ["キキミミ"], note: "アプリ名")
    #expect(vocabulary.vocabulary.keptNote(for: typed) == "製品名")
    try vocabulary.add(typed, session: nil)
    #expect(vocabulary.vocabulary.entries.first?.note == "製品名")
    #expect(vocabulary.vocabulary.entries.first?.heard == ["ききみみ", "キキミミ"])

    // Nothing is lost: the same note, no note, a new term, or an entry with no note yet, which takes the typed one
    for unlost in [proposal("Kikimimi", note: " 製品名 "), proposal("Kikimimi", note: " "), proposal("kinari", note: "人名"),
                   proposal("Cohere", note: "会社名")] {
        #expect(vocabulary.vocabulary.keptNote(for: unlost) == nil, "\(unlost)")
    }
    try vocabulary.add(proposal("Cohere", note: "会社名"), session: nil)
    #expect(vocabulary.vocabulary.entries.last?.note == "会社名")
}

@MainActor @Test func valuesThatBreakARuleAreRefusedAndNothingIsWritten() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)

    #expect(refusal { try vocabulary.add(proposal("  "), session: nil) } == .emptyTerm)
    #expect(refusal { try vocabulary.add(proposal(String(repeating: "あ", count: 65)), session: nil) } == .tooLong)
    #expect(refusal { try vocabulary.add(proposal("Kikimimi", [String(repeating: "き", count: 65)]), session: nil) } == .tooLong)
    #expect(refusal { try vocabulary.add(proposal("Kiki\nmimi"), session: nil) } == .lineBreak)
    #expect(refusal { try vocabulary.add(proposal("Kikimimi", ["き"]), session: nil) } == .heardTooShort("き"))
    #expect(refusal { try vocabulary.add(proposal("Kikimimi", ["ききみみ", "Kikimimi"]), session: nil) } == .heardIsTerm("Kikimimi"))
    #expect(vocabulary.vocabulary == .empty)
    #expect(disk.writes == 0)
    #expect(!FileManager.default.fileExists(atPath: file.path))

    try vocabulary.add(proposal(String(repeating: "あ", count: 64), ["きき"]), session: nil)
    #expect(vocabulary.vocabulary.entries.count == 1)
}

@MainActor @Test func aHeardFormBelongsToOneTermAndNeverMeetsAnotherTerm() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    try vocabulary.add(proposal("kinari", ["きなりす"]), session: nil)
    try vocabulary.add(proposal("WhisperKit"), session: nil)
    let saved = vocabulary.vocabulary

    #expect(refusal { try vocabulary.add(proposal("キナリス", ["きなりす"]), session: nil) }
            == .heardBelongsTo(heard: "きなりす", term: "kinari"))
    #expect(refusal { try vocabulary.add(proposal("きなりす"), session: nil) } == .termIsHeard(term: "きなりす", of: "kinari"))
    #expect(refusal { try vocabulary.add(proposal("Whisper Kit", ["WhisperKit"]), session: nil) } == .heardIsTerm("WhisperKit"))
    #expect(vocabulary.vocabulary == saved)
    #expect(store(file, disk).vocabulary == saved)
}

@MainActor @Test func anEditIsCheckedAgainstTheOtherEntriesOnly() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    let kinari = try vocabulary.add(proposal("kinari", ["きなりす"]), session: nil)
    let kikimimi = try vocabulary.add(proposal("Kikimimi", ["ききみみ"]), session: nil)

    #expect(refusal { try vocabulary.update(kikimimi.id, term: "kinari", heard: [], note: nil) } == .termExists("kinari"))
    #expect(refusal { try vocabulary.update(kikimimi.id, term: "Kikimimi", heard: ["きなりす"], note: nil) }
            == .heardBelongsTo(heard: "きなりす", term: "kinari"))
    #expect(refusal { try vocabulary.update(UUID(), term: "Cohere", heard: [], note: nil) } == .notFound)

    disk.seconds = 2_000
    try vocabulary.update(kinari.id, term: "Kinari", heard: ["きなりす", "キナリス"], note: "人名")
    let edited = try #require(vocabulary.vocabulary.entries.first)
    #expect(edited.id == kinari.id)
    #expect(edited.term == "Kinari")
    #expect(edited.heard == ["きなりす", "キナリス"])
    #expect(edited.note == "人名")
    #expect(edited.addedAt == kinari.addedAt)
    #expect(edited.updatedAt == Date(timeIntervalSince1970: 2_000))
    #expect(store(file, disk).vocabulary == vocabulary.vocabulary)

    let writes = disk.writes
    disk.seconds = 3_000
    try vocabulary.update(kinari.id, term: "Kinari ", heard: ["きなりす", "キナリス"], note: "人名")
    #expect(disk.writes == writes)
    #expect(vocabulary.vocabulary.entries.first?.updatedAt == Date(timeIntervalSince1970: 2_000))
}

@MainActor @Test func removingTwiceLeavesTheEntryGone() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    let kinari = try vocabulary.add(proposal("kinari", ["きなりす"]), session: nil)
    let kikimimi = try vocabulary.add(proposal("Kikimimi"), session: nil)

    try vocabulary.remove(kinari.id)
    let writes = disk.writes
    try vocabulary.remove(kinari.id)
    #expect(disk.writes == writes)
    #expect(vocabulary.vocabulary.entries == [kikimimi])
    #expect(store(file, disk).vocabulary.entries == [kikimimi])
}

@MainActor @Test func aFailedWriteLeavesTheDictionaryAsItWas() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let vocabulary = store(file, disk)
    let kinari = try vocabulary.add(proposal("kinari", ["きなりす"]), session: nil)
    let saved = vocabulary.vocabulary
    disk.failing = true

    #expect(throws: WriteFailed.self) { try vocabulary.add(proposal("Kikimimi"), session: nil) }
    #expect(throws: WriteFailed.self) { try vocabulary.update(kinari.id, term: "Kinari", heard: [], note: nil) }
    #expect(throws: WriteFailed.self) { try vocabulary.remove(kinari.id) }
    #expect(vocabulary.vocabulary == saved)
}

@MainActor @Test func aFileFromANewerAppIsNeitherReadNorOverwritten() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let newer = Data(#"{"schemaVersion":2,"words":[{"spelling":"Kikimimi"}]}"#.utf8)
    try newer.write(to: file)
    let vocabulary = store(file, disk)

    #expect(vocabulary.problem == .newerSchema(2))
    #expect(vocabulary.vocabulary == .empty)
    #expect(refusal { try vocabulary.add(proposal("kinari"), session: nil) } == .unavailable)
    #expect(refusal { try vocabulary.update(UUID(), term: "kinari", heard: [], note: nil) } == .unavailable)
    #expect(refusal { try vocabulary.remove(UUID()) } == .unavailable)
    #expect(try Data(contentsOf: file) == newer)
    #expect(disk.writes == 0)
}

@MainActor @Test func aFileThatCannotBeReadIsNotOverwritten() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let broken = Data(#"{"schemaVersion":1,"entries":[{"term":"Kikimimi"#.utf8)
    try broken.write(to: file)
    let vocabulary = store(file, disk)

    guard case .unreadable = vocabulary.problem else { Issue.record("problem: \(String(describing: vocabulary.problem))"); return }
    #expect(refusal { try vocabulary.add(proposal("kinari"), session: nil) } == .unavailable)
    #expect(try Data(contentsOf: file) == broken)
}

@MainActor @Test func aHandEditedFileLosesOnlyWhatBreaksARule() throws {
    let file = try temporaryFile(), disk = Disk()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    func line(_ term: String, _ heard: [String], updatedAt: String) -> String {
        let heard = heard.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"id":"\#(UUID().uuidString)","term":"\#(term)","heard":[\#(heard)],"addedAt":"2026-12-01T00:00:00Z","updatedAt":"\#(updatedAt)"}"#
    }
    let json = #"{"schemaVersion":1,"entries":["# + [
        line("kinari", ["きなりす", "き", "kinari"], updatedAt: "2026-12-02T00:00:00Z"),
        line("", ["からっぽ"], updatedAt: "2026-12-01T00:00:00Z"),
        line("キナリス", ["きなりす", "アソナ"], updatedAt: "2026-12-03T00:00:00Z"),
        line("kinari", ["きなりすさん"], updatedAt: "2026-12-04T00:00:00Z"),
        line("きなりす", [], updatedAt: "2026-12-05T00:00:00Z"),
        line("Kikimimi", ["ききみみ"], updatedAt: "2026-12-01T00:00:00Z"),
        line("Kikimimi Pro", ["Kikimimi"], updatedAt: "2026-12-06T00:00:00Z"),
    ].joined(separator: ",") + "]}"
    try Data(json.utf8).write(to: file)
    let vocabulary = store(file, disk)

    #expect(vocabulary.problem == nil)
    #expect(vocabulary.vocabulary.entries.map(\.term) == ["kinari", "キナリス", "Kikimimi", "Kikimimi Pro"])
    #expect(vocabulary.vocabulary.entries.map(\.heard) == [["きなりす"], ["アソナ"], ["ききみみ"], []])
    #expect(try Data(contentsOf: file) == Data(json.utf8))
    #expect(disk.writes == 0)
}

@MainActor @Test func theFirstSaveCreatesTheFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("Kikimimi").appendingPathComponent("vocabulary.json")
    let vocabulary = VocabularyStore(file: file)
    #expect(vocabulary.problem == nil)

    try vocabulary.add(proposal("Kikimimi", ["ききみみ"]), session: nil)
    #expect(VocabularyStore(file: file).vocabulary == vocabulary.vocabulary)
}
