import Foundation
@testable import RecorderCore
import Testing

private func spoken(_ id: String, _ start: Double, _ text: String, speaker: Track = .me) -> TimelineSegment {
    .init(id: id, start: start, end: start + 1, speaker: speaker, text: text, avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
}

private func transcription(_ segments: [TimelineSegment], hint: [String]? = nil) -> SegmentsFile {
    .init(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(timeIntervalSince1970: 1000),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: segments, hint: hint)
}

/// Written as a hand-edited replacements.json could hold them; the vocabulary refuses some of these pairs.
private func rules(_ pairs: KeyValuePairs<String, String>) -> ReplacementRules {
    ReplacementRules(rules: pairs.map { .init(from: $0.key, to: $0.value) }, protected: [])
}

private func edit(_ id: String, _ start: Double, _ text: String) -> TranscriptEdit {
    TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 2000),
                   replace: .init(speaker: .me, start: start, end: start + 1, text: text, segmentIDs: [id]))
}

private func texts(_ file: SegmentsFile, _ overlay: TranscriptOverlay) -> [String] {
    TranscriptReader.lines(from: file, overlay: overlay).map(\.text)
}

@Test func rulesRewriteEveryLineButTheOnesTheUserEdited() {
    let file = transcription([
        spoken("a", 0, "ききみみの話です"), spoken("b", 10, "ききみみを使います"),
        // Joined into one line with a space between, which a heard form copied from the transcript includes
        spoken("c", 20, "きき", speaker: .remote), spoken("d", 21.5, "みみです", speaker: .remote),
    ])
    let overlay = TranscriptOverlay(edits: [edit("b", 10, "ききみみ（原文のまま）を使います")],
                                    rules: rules(["ききみみ": "Kikimimi", "きき みみ": "Kikimimi"]))
    #expect(texts(file, overlay) == ["Kikimimiの話です", "ききみみ（原文のまま）を使います", "Kikimimiです"])
}

@Test func theLongestHeardFormWinsAndAReplacementIsNotReadAgain() {
    let file = transcription([spoken("a", 0, "ききみみずきんとあそなす")])
    let overlay = TranscriptOverlay(rules: rules(["ききみみ": "Kikimimi", "ききみみず": "キキミミズ",
                                                  "あそなす": "asonas", "asonas": "ASONAS"]))
    #expect(texts(file, overlay) == ["キキミミズきんとasonas"])
}

// Each rule here would flip the policy's verdict if it ran on the replaced text: a stock phrase would survive as another,
// thanks would read as the stock phrase, and words the user said would read as an echo of the hint.
@Test func theReadingPolicyJudgesWhatTheEngineWroteBeforeAnyRule() {
    let file = transcription([spoken("a", 0, "ご視聴ありがとうございました"), spoken("b", 10, "ご支援ありがとうございました"),
                              spoken("c", 20, "ききみみ、あそなす"), spoken("d", 30, "Kikimimi、asonas")],
                             hint: ["Kikimimi", "asonas"])
    let overlay = TranscriptOverlay(rules: rules(["ご視聴": "ご試聴", "ご支援": "ご視聴", "ききみみ": "Kikimimi", "あそなす": "asonas"]))
    #expect(texts(file, overlay) == ["ご視聴ありがとうございました", "Kikimimi、asonas"])
}

/// Recordings in a temporary folder, and the vocabulary.json kept beside them.
private struct Fixture {
    let root: URL
    let store: SessionStore

    /// With `failingWrites`, writing a file fails while `blocker(of:)` that file exists.
    init(failingWrites: Bool = false) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        self.root = root
        let recordings = root.appendingPathComponent("Recordings")
        store = failingWrites ? SessionStore(root: recordings, atomicWrite: { data, url in
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("block-" + url.lastPathComponent).path) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try data.write(to: url, options: .atomic)
        }) : SessionStore(root: recordings)
    }

    func blocker(of url: URL) -> URL { root.appendingPathComponent("block-" + url.lastPathComponent) }

    func recording(_ segments: [TimelineSegment], title: String = "定例") async throws -> SessionRef {
        let (ref, lease) = try await store.create(.init(title: title, remote: .allSystemAudio),
            mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
            remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
        lease.release()
        try await store.saveTranscription(ref, transcription(segments))
        return ref
    }

    func texts(_ ref: SessionRef) async throws -> [String] { try #require(try await store.transcriptLines(of: ref)).map(\.text) }

    @MainActor func vocabulary() -> VocabularyStore { VocabularyStore(file: root.appendingPathComponent("vocabulary.json")) }

    @MainActor func chat(_ ref: SessionRef, vocabulary: VocabularyStore, mayRewriteTranscript: Bool = true) -> SessionChat {
        SessionChat(ref: ref, store: store, vocabulary: vocabulary, responder: { nil }, mayRewriteTranscript: { _ in mayRewriteTranscript })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func modified(_ url: URL) throws -> Date? {
    try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
}

@Test func aRecordingIsBehindOnlyWhenTheVocabularyWouldChangeALineItShows() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording([spoken("a", 0, "ききみみの話"), spoken("b", 10, "あそなすです")])
    let first = rules(["ききみみ": "Kikimimi"])
    #expect(try await fixture.store.vocabularyIsBehind(ref, current: first))

    #expect(try await fixture.store.applyRules(ref, first, whenHandEdited: .skip) == .applied)
    #expect(try await fixture.texts(ref) == ["Kikimimiの話", "あそなすです"])
    #expect(try await !fixture.store.vocabularyIsBehind(ref, current: first))
    #expect(try await !fixture.store.vocabularyIsBehind(ref, current: rules(["ききみみ": "Kikimimi", "どこにもない": "X"])))
    #expect(try await fixture.store.applyRules(ref, first, whenHandEdited: .skip) == .unchanged)

    let line = try #require(try await fixture.store.transcriptLines(of: ref)?.last)
    try await fixture.store.saveEdit(ref, replacing: line, text: "あそなすです（原文のまま）")
    #expect(try await !fixture.store.vocabularyIsBehind(ref, current: rules(["ききみみ": "Kikimimi", "あそなす": "asonas"])))
}

@Test func aNewCopyLeavesAHandEditedTranscriptAloneOrKeepsItFirst() async throws {
    let fixture = Fixture(failingWrites: true); defer { fixture.cleanUp() }
    let ref = try await fixture.recording([spoken("a", 0, "ききみみの話"), spoken("b", 10, "あそなすです")])
    _ = try await fixture.store.applyRules(ref, rules(["ききみみ": "Kikimimi"]), whenHandEdited: .skip)
    let copy = try Data(contentsOf: ref.folder.replacements)
    let copied = Date(timeIntervalSince1970: 1_000_000)
    try FileManager.default.setAttributes([.modificationDate: copied], ofItemAtPath: ref.folder.replacements.path)
    let byHand = Data((try String(contentsOf: ref.folder.transcript, encoding: .utf8) + "手で書き足したメモ\n").utf8)
    try byHand.write(to: ref.folder.transcript)
    let next = rules(["ききみみ": "Kikimimi", "あそなす": "asonas"])

    #expect(try await fixture.store.applyRules(ref, next, whenHandEdited: .skip) == .skippedHandEdited)
    #expect(try Data(contentsOf: ref.folder.replacements) == copy)
    #expect(try modified(ref.folder.replacements) == copied)
    #expect(try Data(contentsOf: ref.folder.transcript) == byHand)
    // What is sent next is the hand-edited file, and it stays where it is
    #expect(try await fixture.store.materials(of: ref).transcript == String(decoding: byHand, as: UTF8.self))
    #expect(!exists(ref.folder.transcriptBackup))

    // Kept before anything else is written: a failure at the copy leaves the hand-edited file in both places
    try Data().write(to: fixture.blocker(of: ref.folder.replacements))
    await #expect(throws: CocoaError.self) { try await fixture.store.applyRules(ref, next, whenHandEdited: .keepAsPrevious) }
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == byHand)
    #expect(try Data(contentsOf: ref.folder.transcript) == byHand)
    #expect(try Data(contentsOf: ref.folder.replacements) == copy)

    try FileManager.default.removeItem(at: fixture.blocker(of: ref.folder.replacements))
    #expect(try await fixture.store.applyRules(ref, next, whenHandEdited: .keepAsPrevious) == .applied)
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == byHand)
    #expect(try await fixture.texts(ref) == ["Kikimimiの話", "asonasです"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).hasSuffix("[00:00:00 自分] Kikimimiの話\n[00:00:10 自分] asonasです\n"))
}

@Test func aTranscriptIsBehindItsCopyByModificationTime() async throws {
    let fixture = Fixture(failingWrites: true); defer { fixture.cleanUp() }
    let ref = try await fixture.recording([spoken("a", 0, "ききみみの話")])
    try Data().write(to: fixture.blocker(of: ref.folder.transcript))
    await #expect(throws: TranscriptEditError.markdownNotUpdated) {
        try await fixture.store.applyRules(ref, rules(["ききみみ": "Kikimimi"]), whenHandEdited: .skip)
    }
    // The copy is saved, so the recording reads with it; only transcript.md is behind
    #expect(try await fixture.texts(ref) == ["Kikimimiの話"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).hasSuffix("ききみみの話\n"))
    #expect(await fixture.store.transcriptIsBehindOverlay(ref))

    try FileManager.default.removeItem(at: fixture.blocker(of: ref.folder.transcript))
    #expect(try await fixture.store.materials(of: ref).transcript.hasSuffix("Kikimimiの話\n"))
    #expect(await !fixture.store.transcriptIsBehindOverlay(ref))

    let written = try #require(try modified(ref.folder.transcript))
    try FileManager.default.setAttributes([.modificationDate: written.addingTimeInterval(60)], ofItemAtPath: ref.folder.replacements.path)
    #expect(await fixture.store.transcriptIsBehindOverlay(ref))
    try FileManager.default.setAttributes([.modificationDate: written.addingTimeInterval(-60)], ofItemAtPath: ref.folder.replacements.path)
    #expect(await !fixture.store.transcriptIsBehindOverlay(ref))
}

@Test func aTranscriptionSavesItsCopyAndAnEmptyVocabularyClearsIt() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let segments = [spoken("a", 0, "ききみみの話")]
    let ref = try await fixture.recording(segments)
    #expect(!exists(ref.folder.replacements))

    try await fixture.store.saveTranscription(ref, transcription(segments), rules: rules(["ききみみ": "Kikimimi"]))
    #expect(try await fixture.texts(ref) == ["Kikimimiの話"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).hasSuffix("Kikimimiの話\n"))
    #expect(await !fixture.store.transcriptIsBehindOverlay(ref))

    try await fixture.store.saveTranscription(ref, transcription(segments), rules: .none)
    #expect(try await fixture.texts(ref) == ["ききみみの話"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).hasSuffix("ききみみの話\n"))
}

@Test func aCopyFromANewerAppIsNeverOverwritten() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let segments = [spoken("a", 0, "ききみみの話")]
    let ref = try await fixture.recording(segments)
    let newer = Data(#"{"schemaVersion":2,"rules":[{"from":"ききみみ","to":"Kikimimi","scope":"all"}],"protected":[]}"#.utf8)
    try newer.write(to: ref.folder.replacements)

    await #expect(throws: (any Error).self) { try await fixture.store.transcriptLines(of: ref) }
    await #expect(throws: (any Error).self) {
        try await fixture.store.applyRules(ref, rules(["ききみみ": "Kikimimi"]), whenHandEdited: .keepAsPrevious)
    }
    await #expect(throws: (any Error).self) {
        try await fixture.store.saveTranscription(ref, transcription(segments), rules: rules(["ききみみ": "Kikimimi"]))
    }
    #expect(try Data(contentsOf: ref.folder.replacements) == newer)
}

private let kikimimi = VocabularyProposal(term: "Kikimimi", heard: ["ききみみ"], note: nil)

@Test @MainActor func approvingInOneRecordingChangesNoOtherRecording() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let other = try await fixture.recording([spoken("a", 0, "ききみみの話"), spoken("b", 10, "以上です")], title: "別の録音")
    let here = try await fixture.recording([spoken("a", 0, "ききみみの話")])
    let before = try Data(contentsOf: other.folder.transcript)
    let vocabulary = fixture.vocabulary()

    #expect(await fixture.chat(here, vocabulary: vocabulary).approve(kikimimi) == .applied)
    #expect(try await fixture.texts(here) == ["Kikimimiの話"])
    #expect(try String(contentsOf: here.folder.transcript, encoding: .utf8).hasSuffix("Kikimimiの話\n"))

    #expect(try await fixture.texts(other) == ["ききみみの話", "以上です"])
    #expect(try Data(contentsOf: other.folder.transcript) == before)
    #expect(try await fixture.store.materials(of: other).transcript == String(decoding: before, as: UTF8.self))
    let last = try #require(try await fixture.store.transcriptLines(of: other)?.last)
    try await fixture.store.saveEdit(other, replacing: last, text: "以上")
    #expect(!exists(other.folder.transcriptBackup))
    #expect(!exists(other.folder.replacements))

    // Until the user applies it there, which replaces only what the app wrote
    #expect(try await fixture.store.vocabularyIsBehind(other, current: vocabulary.vocabulary.rules))
    #expect(try await !fixture.store.vocabularyIsBehind(here, current: vocabulary.vocabulary.rules))
    #expect(try await fixture.store.applyRules(other, vocabulary.vocabulary.rules, whenHandEdited: .keepAsPrevious) == .applied)
    #expect(try await fixture.texts(other) == ["Kikimimiの話", "以上"])
    #expect(!exists(other.folder.transcriptBackup))
}

@Test @MainActor func approvingAddsTheWordButLeavesAHandEditedTranscript() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording([spoken("a", 0, "ききみみの話")])
    let byHand = Data("# 手で書き直した書き起こし\n".utf8)
    try byHand.write(to: ref.folder.transcript)
    let vocabulary = fixture.vocabulary()

    #expect(await fixture.chat(ref, vocabulary: vocabulary).approve(kikimimi) == .notApplied(.handEdited))
    #expect(vocabulary.vocabulary.contains(kikimimi))
    #expect(!exists(ref.folder.replacements))
    #expect(try Data(contentsOf: ref.folder.transcript) == byHand)
    #expect(try await fixture.store.materials(of: ref).transcript == String(decoding: byHand, as: UTF8.self))
    #expect(!exists(ref.folder.transcriptBackup))
    #expect(try await fixture.store.vocabularyIsBehind(ref, current: vocabulary.vocabulary.rules))
}

@Test @MainActor func approvingWhileASummaryReadsTheTranscriptOnlyAddsTheWord() async throws {
    let fixture = Fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording([spoken("a", 0, "ききみみの話")])
    let before = try Data(contentsOf: ref.folder.transcript)
    let vocabulary = fixture.vocabulary()

    #expect(await fixture.chat(ref, vocabulary: vocabulary, mayRewriteTranscript: false).approve(kikimimi) == .notApplied(.transcriptInUse))
    #expect(vocabulary.vocabulary.contains(kikimimi))
    #expect(!exists(ref.folder.replacements))
    #expect(try Data(contentsOf: ref.folder.transcript) == before)
    #expect(try await fixture.store.vocabularyIsBehind(ref, current: vocabulary.vocabulary.rules))
}
