import Foundation
@testable import RecorderCore
import Testing

private func spoken(_ id: String, _ start: Double, _ end: Double, _ text: String, speaker: Track = .me) -> TimelineSegment {
    .init(id: id, start: start, end: end, speaker: speaker, text: text, avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
}

private func replace(_ line: TranscriptLine, with text: String, id: UUID = UUID()) -> TranscriptEdit {
    .init(id: id, at: Date(timeIntervalSince1970: 0),
          replace: .init(speaker: line.speaker, start: line.start, end: line.end, text: text, segmentIDs: line.segmentIDs))
}

private func editFile(_ segments: [TimelineSegment]) -> SegmentsFile {
    .init(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(timeIntervalSince1970: 1000),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: segments)
}

private func editSession() async throws -> (SessionStore, SessionRef, CaptureLease) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(.init(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
        remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease)
}

// The three lines are 2.5 s apart, so the reading policy keeps them separate.
private let conversation = [spoken("a", 0, 1, "おはよう"), spoken("b", 3.5, 4, "きょうわ"), spoken("r", 3.6, 3.9, "はい", speaker: .remote),
                            spoken("c", 6.5, 7, "以上です")]

@Test func editReplacesOnlyItsOwnLine() throws {
    let lines = TranscriptReader.lines(from: conversation)
    let target = try #require(lines.first { $0.text == "きょうわ" })
    let edited = TranscriptReader.lines(from: conversation, edits: [replace(target, with: "今日は")])
    #expect(edited.map(\.text) == ["おはよう", "今日は", "はい", "以上です"])
    #expect(edited.map { $0.editID != nil } == [false, true, false, false])
    #expect(edited[1].segmentIDs == ["b"])
}

@Test func emptyEditHidesTheLineAndRevertBringsTheTranscriptionBack() throws {
    let target = try #require(TranscriptReader.lines(from: conversation).first { $0.text == "きょうわ" })
    let hide = replace(target, with: "")
    #expect(TranscriptReader.lines(from: conversation, edits: [hide]).map(\.text) == ["おはよう", "はい", "以上です"])
    let revert = TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 1), revert: hide.id)
    #expect(TranscriptReader.lines(from: conversation, edits: [hide, revert]) == TranscriptReader.lines(from: conversation))
}

@Test func editingAnEditedLineAgainKeepsOnlyTheLatestText() throws {
    let target = try #require(TranscriptReader.lines(from: conversation).first { $0.text == "きょうわ" })
    let first = replace(target, with: "今日は")
    let locked = try #require(TranscriptReader.lines(from: conversation, edits: [first]).first { $0.editID == first.id })
    let second = replace(locked, with: "本日は")
    #expect(TranscriptReader.lines(from: conversation, edits: [first, second]).map(\.text) == ["おはよう", "本日は", "はい", "以上です"])
    // Reverting the latest edit returns to the transcription, not to the edit before it.
    let revert = TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 1), revert: second.id)
    #expect(TranscriptReader.lines(from: conversation, edits: [first, second, revert]).map(\.text) == ["おはよう", "きょうわ", "はい", "以上です"])
}

@Test func lockedLineSurvivesANewTranscriptionWithOtherBoundaries() throws {
    let target = try #require(TranscriptReader.lines(from: conversation).first { $0.text == "きょうわ" })
    let edit = replace(target, with: "今日は")
    // "x" lies inside the locked range, "y" straddles its end with the midpoint outside, and "w" and "y" are
    // close enough to coalesce if the locked line did not stand between them.
    let again = [spoken("w", 0, 3.4, "おはよう"), spoken("x", 3.5, 3.9, "きょうは"), spoken("r2", 3.6, 3.9, "はい", speaker: .remote),
                 spoken("y", 3.95, 5, "以上です")]
    let lines = TranscriptReader.lines(from: again, edits: [edit])
    #expect(lines.map(\.text) == ["おはよう", "今日は", "はい", "以上です"])
    #expect(lines.map(\.speaker) == [.me, .me, .remote, .me])

    // "y" overlaps the locked range in time and is still a line of its own: editing it leaves the first edit alone.
    let next = replace(try #require(lines.last), with: "以上")
    #expect(TranscriptReader.lines(from: again, edits: [edit, next]).map(\.text) == ["おはよう", "今日は", "はい", "以上"])
    let revert = TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 1), revert: next.id)
    #expect(TranscriptReader.lines(from: again, edits: [edit, next, revert]).map(\.text) == ["おはよう", "今日は", "はい", "以上です"])
}

@Test func editLeavesOtherLinesOfTheSameSpeakerInsideItsTimeRange() throws {
    // The remote lines split the speaker's speech into three lines, two of them within the time range of the first.
    let overlapping = [spoken("a", 0, 10, "長い話"), spoken("r1", 1, 2, "ええ", speaker: .remote), spoken("b", 3, 4, "補足"),
                       spoken("r2", 9, 9.5, "はい", speaker: .remote), spoken("c", 10, 10, "以上")]
    let first = try #require(TranscriptReader.lines(from: overlapping).first)
    #expect(TranscriptReader.lines(from: overlapping, edits: [replace(first, with: "長い話です")]).map(\.text)
            == ["長い話です", "ええ", "補足", "はい", "以上"])
}

@Test func editsWithoutSegmentsStayInPlaceAfterANewTranscription() throws {
    let before = [spoken("a", 0, 10, "長い話"), spoken("r", 1, 2, "ええ", speaker: .remote), spoken("b", 3, 4, "補足")]
    let lines = TranscriptReader.lines(from: before)
    let long = replace(lines[0], with: "長い話です"), remote = replace(lines[1], with: "ええ。"), short = replace(lines[2], with: "補足です")
    // The new transcription has no remote speech at all, and one segment of mine that both of my ranges hold.
    let after = [spoken("y", 3, 4, "補足"), spoken("z", 10.5, 11, "以上")]
    let expected = ["長い話です", "ええ。", "補足です", "以上"]
    #expect(TranscriptReader.lines(from: after, edits: [long, remote, short]).map(\.text) == expected)
    // Without the remote edit between them these two would coalesce into one line.
    let around = [spoken("p", 0.2, 0.9, "まず"), spoken("q", 2.1, 2.5, "次に")]
    #expect(TranscriptReader.lines(from: around, edits: [remote]).map(\.text) == ["まず", "ええ。", "次に"])
    // Editing a line again appends to edits.jsonl; where the lines stand must not depend on that order.
    let relocked = try #require(TranscriptReader.lines(from: after, edits: [long, remote, short]).first)
    #expect(TranscriptReader.lines(from: after, edits: [long, remote, short, replace(relocked, with: "長い話です")]).map(\.text) == expected)
}

@Test func editingAgainDoesNotSwapLinesWithTheSameTimeRange() throws {
    // Two segments of 45 s each do not coalesce, so they are two lines with one time range.
    let twins = [spoken("a", 0, 45, "前半"), spoken("b", 0, 45, "後半")]
    let lines = TranscriptReader.lines(from: twins)
    let first = replace(lines[0], with: "前半です"), second = replace(lines[1], with: "後半です")
    let after = [spoken("n", 50, 51, "以上")]
    for _ in 0..<8 {
        // Each save gives the edit a new id; the order must not follow it.
        let again = replace(lines[0], with: "前半でした")
        #expect(TranscriptReader.lines(from: after, edits: [first, second, again]).map(\.text) == ["前半でした", "後半です", "以上"])
    }
}

@Test func editKeepsTheOrderOfLinesThatStartTogether() throws {
    let together = [spoken("r", 0, 1, "どうぞ", speaker: .remote), spoken("a", 0, 2, "はい")]
    let mine = try #require(TranscriptReader.lines(from: together).last)
    #expect(TranscriptReader.lines(from: together, edits: [replace(mine, with: "はい。")]).map(\.text) == ["どうぞ", "はい。"])
}

@Test func hiddenLineStillKeepsItsNeighboursApartInMarkdown() throws {
    let close = [spoken("a", 0, 1, "まず"), spoken("r", 1, 1.2, "うん", speaker: .remote), spoken("b", 1.3, 2, "次に")]
    let remote = try #require(TranscriptReader.lines(from: close).first { $0.speaker == .remote })
    let hide = replace(remote, with: "")
    #expect(TranscriptReader.lines(from: close, edits: [hide]).map(\.text) == ["まず", "次に"])
    #expect(TranscriptReader.lines(from: close, edits: [hide], includeHidden: true).map(\.text) == ["まず", "", "次に"])
}

@Test func timelineBuilderGivesEverySegmentItsOwnID() throws {
    let speech = [EngineSegment(start: 0, end: 1, text: "a", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1),
                  EngineSegment(start: 1, end: 2, text: "b", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)]
    let built = try TimelineBuilder.build(tracks: .init(me: speech, remote: speech), offsets: .init(me: 0, remote: 0))
    #expect(Set(built.map(\.id)).count == 4)
}

@Test func segmentsFileGivesSchemaOneSegmentsStableIDs() throws {
    let stored = Data(#"""
    {"schemaVersion":1,"createdAt":"2026-12-04T00:00:00Z",
     "transcriber":{"engine":"whisperkit","model":"m","language":"ja","chunking":"vad"},
     "tracks":{"self":"transcribed"},
     "segments":[{"start":0,"end":1,"speaker":"self","text":"a","avgLogprob":0,"noSpeechProb":0,"compressionRatio":1},
                 {"start":2,"end":3,"speaker":"self","text":"b","avgLogprob":0,"noSpeechProb":0,"compressionRatio":1}]}
    """#.utf8)
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let file = try decoder.decode(SegmentsFile.self, from: stored)
    #expect(file.segments.map(\.id) == ["v1-1796342400-0", "v1-1796342400-1"])
    // An older app can transcribe a schema 1 session again; the ids must then differ, or an edit would lock other speech.
    let again = Data(String(decoding: stored, as: UTF8.self).replacingOccurrences(of: "2026-12-04T00:00:00Z", with: "2026-12-04T00:10:00Z").utf8)
    #expect(Set(try decoder.decode(SegmentsFile.self, from: again).segments.map(\.id)).isDisjoint(with: file.segments.map(\.id)))

    var current = file; current.schemaVersion = 2; current.segments[1].id = "kept"
    #expect(try decoder.decode(SegmentsFile.self, from: encoder.encode(current)).segments.map(\.id) == ["v1-1796342400-0", "kept"])
    // From schema 2 on the ids are part of the file: one without them, or with the same id twice, is corrupt.
    let withoutIDs = Data(String(decoding: stored, as: UTF8.self).replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2"#).utf8)
    #expect(throws: DecodingError.self) { try decoder.decode(SegmentsFile.self, from: withoutIDs) }
    current.segments[1].id = current.segments[0].id
    let duplicated = try encoder.encode(current)
    #expect(throws: DecodingError.self) { try decoder.decode(SegmentsFile.self, from: duplicated) }
}

@Test func savedEditReachesMarkdownExportAndSurvivesRetranscription() async throws {
    let (store, ref, lease) = try await editSession(); defer { try? FileManager.default.removeItem(at: ref.folder.url.deletingLastPathComponent()) }
    lease.release()
    try await store.saveTranscription(ref, editFile(conversation))
    let target = try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" })
    try await store.saveEdit(ref, replacing: target, text: "  今日は\n晴れです ")
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("[00:00:03 自分] 今日は 晴れです\n"))

    try await store.saveTranscription(ref, editFile([spoken("n", 3.5, 4, "きょうは")]))
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["今日は 晴れです"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("今日は 晴れです"))

    let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: destination) }
    let exported = try await store.exportNote(ref, to: destination)
    let note = try String(contentsOfFile: exported.path, encoding: .utf8)
    #expect(note.contains("今日は 晴れです") && !note.contains("きょうは"))

    let edit = try #require(try await store.transcriptLines(of: ref)?.first?.editID)
    try await store.revertEdit(ref, edit)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("[00:00:03 自分] きょうは\n"))
}

@Test func editIsRefusedWhileTheSessionIsBeingCaptured() async throws {
    let (store, ref, lease) = try await editSession(); defer { lease.release(); try? FileManager.default.removeItem(at: ref.folder.url.deletingLastPathComponent()) }
    let line = TranscriptLine(start: 0, end: 1, speaker: .me, text: "a", segmentIDs: ["a"])
    await #expect(throws: CocoaError.self) { try await store.saveEdit(ref, replacing: line, text: "b") }
    await #expect(throws: CocoaError.self) { try await store.revertEdit(ref, UUID()) }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.edits.path))
}

@Test func editsBeforeALineCutShortByACrashAreKept() async throws {
    let (store, ref, lease) = try await editSession(); defer { try? FileManager.default.removeItem(at: ref.folder.url.deletingLastPathComponent()) }
    lease.release()
    try await store.saveTranscription(ref, editFile(conversation))
    let target = try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" })
    try await store.saveEdit(ref, replacing: target, text: "今日は")
    let handle = try FileHandle(forWritingTo: ref.folder.edits)
    try handle.seekToEnd(); try handle.write(contentsOf: Data(#"{"id":"1B4E28BA-2FA1-11D2-883F-0016D3CCA427","at":"2026"#.utf8)); try handle.close()
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["おはよう", "今日は", "はい", "以上です"])
    // The next edit starts on its own line even though the file does not end with a newline.
    let last = try #require(try await store.transcriptLines(of: ref)?.last)
    try await store.saveEdit(ref, replacing: last, text: "以上")
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["おはよう", "今日は", "はい", "以上"])
}

@Test func editOfALineThatANewTranscriptionReplacedIsRefused() async throws {
    let (store, ref, lease) = try await editSession(); defer { try? FileManager.default.removeItem(at: ref.folder.url.deletingLastPathComponent()) }
    lease.release()
    try await store.saveTranscription(ref, editFile([spoken("a", 0, 2, "きょうわ")]))
    let shown = try #require(try await store.transcriptLines(of: ref)?.first)
    // The same speech is now one longer segment; an edit of the old line would show beside it.
    try await store.saveTranscription(ref, editFile([spoken("n", 0, 5, "きょうは晴れです")]))
    await #expect(throws: TranscriptEditError.lineChanged) { try await store.saveEdit(ref, replacing: shown, text: "今日は") }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.edits.path))
}

@Test func editWhoseMarkdownWriteFailedIsKeptAndRepairable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let blocker = root.appendingPathComponent("block-markdown")
    let store = SessionStore(root: root, atomicWrite: { data, url in
        if url.lastPathComponent == "transcript.md", FileManager.default.fileExists(atPath: blocker.path) { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
    })
    let (ref, lease) = try await store.create(.init(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
        remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    lease.release()
    try await store.saveTranscription(ref, editFile(conversation))
    #expect(await !store.transcriptIsBehindEdits(ref))
    let target = try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" })

    try Data().write(to: blocker)
    await #expect(throws: TranscriptEditError.markdownNotUpdated) { try await store.saveEdit(ref, replacing: target, text: "今日は") }
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["おはよう", "今日は", "はい", "以上です"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("きょうわ"))
    #expect(await store.transcriptIsBehindEdits(ref))

    try FileManager.default.removeItem(at: blocker)
    try await store.repairTranscript(ref)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("今日は"))
    #expect(await !store.transcriptIsBehindEdits(ref))
    // A session whose transcript.md is gone is behind as well, so the page can offer to write it again.
    try FileManager.default.removeItem(at: ref.folder.transcript)
    #expect(await store.transcriptIsBehindEdits(ref))
}

@Test func firstEditKeepsAHandEditedMarkdownAsThePreviousOne() async throws {
    let (store, ref, lease) = try await editSession(); defer { try? FileManager.default.removeItem(at: ref.folder.url.deletingLastPathComponent()) }
    lease.release()
    try await store.saveTranscription(ref, editFile(conversation))
    let target = try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" })
    let byHand = Data("# 手で書き足したメモ\n".utf8)
    try byHand.write(to: ref.folder.transcript)
    try await store.saveEdit(ref, replacing: target, text: "今日は")
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == byHand)
    // An edit of the transcript.md this app wrote does not push the hand-edited one out.
    let last = try #require(try await store.transcriptLines(of: ref)?.last)
    try await store.saveEdit(ref, replacing: last, text: "以上")
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == byHand)

    // A hand-edited file put back with its old date, as a restore from a backup does, is older than the edits and
    // must be kept all the same.
    let restored = Data("# バックアップから戻したメモ\n".utf8)
    try restored.write(to: ref.folder.transcript)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: ref.folder.transcript.path)
    let first = try #require(try await store.transcriptLines(of: ref)?.first)
    try await store.saveEdit(ref, replacing: first, text: "おはようございます")
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == restored)

    // The same file found at launch, where it looks like one that is behind the edits, is kept before it is rewritten.
    try restored.write(to: ref.folder.transcript)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: ref.folder.transcript.path)
    try FileManager.default.removeItem(at: ref.folder.transcriptBackup)
    #expect(await store.transcriptIsBehindEdits(ref))
    try await store.repairTranscript(ref)
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == restored)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("おはようございます"))
}
