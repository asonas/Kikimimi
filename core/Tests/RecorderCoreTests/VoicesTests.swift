import Foundation
import Testing
@testable import RecorderCore

private func voiceSegment(_ id: String, _ start: Double, _ end: Double, _ voice: Int? = nil, track: Track = .remote) -> TimelineSegment {
    .init(voice: voice, id: id, start: start, end: end, speaker: track, text: "発言" + id,
          avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)
}

private func voiceFile(_ segments: [TimelineSegment]) -> SegmentsFile {
    .init(schemaVersion: 2, createdAt: Date(timeIntervalSince1970: 0),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "test", language: "ja", chunking: "none"),
          tracks: .init(remote: .transcribed), segments: segments,
          voices: .init(separator: .init(engine: "fake", engineVersion: nil, model: "test")))
}

@Test func voiceAssignmentUsesTotalOverlapThenFirstSpeechAndRenumbers() {
    let segments = [(0.0, 2.0), (2, 4), (8, 9), (10, 12)].map {
        EngineSegment(start: $0.0, end: $0.1, text: "speech", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)
    }
    let turns: [SpeakerTurn] = [.init(start: 1, end: 4, voice: 1), .init(start: 0, end: 1, voice: 9),
        .init(start: 10, end: 10.7, voice: 8), .init(start: 11, end: 12, voice: 8), .init(start: 10, end: 11.5, voice: 7),
        .init(start: .nan, end: 100, voice: 4), .init(start: 0, end: -1, voice: 4)]
    #expect(VoiceAssignment.assign(turns, to: segments) == [0, 1, nil, 2])
    #expect(VoiceLabel.text(0) == "相手A")
    #expect(VoiceLabel.text(25) == "相手Z")
    #expect(VoiceLabel.text(26) == "相手AA")
    #expect(VoiceLabel.text(701) == "相手ZZ")
}

@Test func voicesSeparateLinesAndEditsKeepTheirTextAndCurrentLocks() throws {
    let segments = [voiceSegment("a", 0, 2, 0), voiceSegment("b", 2, 5, 1)]
    let file = voiceFile(segments)
    #expect(TranscriptReader.lines(from: file).map(\.speakerLabel) == ["相手A", "相手B"])
    var without = file; without.segments = segments.map { var s = $0; s.voice = nil; return s }
    #expect(TranscriptReader.lines(from: without).count == 1)
    let replace = TranscriptEdit(id: UUID(), at: Date(), replace: .init(speaker: .remote, start: 0, end: 5,
        text: "手修正", segmentIDs: ["a", "b"]))
    let change = TranscriptEdit(id: UUID(), at: Date(), voice: .init(segmentIDs: ["a", "b"], voice: 2))
    let overlay = TranscriptOverlay(edits: [replace, change])
    let line = try #require(TranscriptReader.lines(from: file, overlay: overlay).first)
    #expect(line.text == "手修正" && line.voice == 2 && line.voicedSegmentIDs == ["a", "b"])
    #expect(TranscriptEdits.active(overlay.edits).map(\.id) == [replace.id])
    var again = file
    again.segments = [voiceSegment("new-a", 0, 1, 0), voiceSegment("new-b", 1, 5, 1)]
    let renewed = try #require(TranscriptReader.lines(from: again, overlay: overlay).first)
    #expect(renewed.text == "手修正" && renewed.voice == 1)
    #expect(renewed.voicedSegmentIDs == ["new-a", "new-b"] && renewed.segmentIDs == ["a", "b"])
    let reverted = TranscriptOverlay(edits: [replace, change, .init(id: UUID(), at: Date(), revert: change.id)])
    #expect(TranscriptReader.lines(from: file, overlay: reverted).first?.voice == 1)
}

@Test func legacyVoiceKeysStayAbsentAndOldEditsDecode() throws {
    var file = voiceFile([voiceSegment("a", 0, 1)])
    file.voices = nil
    let data = try JSONEncoder().encode(file)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["voices"] == nil)
    let stored = try #require((json["segments"] as? [[String: Any]])?.first)
    #expect(stored["voice"] == nil)
    #expect(try JSONDecoder().decode(SegmentsFile.self, from: data) == file)
    let edit = TranscriptEdit(id: UUID(), at: Date(timeIntervalSince1970: 0), revert: UUID())
    let encoded = try JSONEncoder().encode(edit)
    #expect(!(String(decoding: encoded, as: UTF8.self).contains("voice")))
    #expect(try JSONDecoder().decode(TranscriptEdit.self, from: encoded) == edit)
    #expect(try JSONDecoder().decode(Settings.self, from: Data("{}".utf8)).separateVoices == false)
}

@Test func sessionVoiceSplitMergeUndoAndTextEditsReachMarkdownAndNote() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(.init(title: "会議", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    lease.release()
    let file = voiceFile([voiceSegment("a", 0, 2, 0), voiceSegment("b", 4, 6, 1)])
    try await store.saveTranscription(ref, file)
    let first = try #require(try await store.transcriptLines(of: ref)?.first)
    let before = try Data(contentsOf: ref.folder.transcript)
    try await store.assignVoice(ref, line: first, to: 0)
    try await store.mergeVoice(ref, 0, into: 0)
    try await store.mergeVoice(ref, 9, into: 1)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.edits.path))
    #expect(try Data(contentsOf: ref.folder.transcript) == before)
    await #expect(throws: TranscriptEditError.lineChanged) { try await store.assignVoice(ref, line: first, to: -1) }
    try await store.assignVoice(ref, line: first, to: 2)
    await #expect(throws: TranscriptEditError.lineChanged) { try await store.assignVoice(ref, line: first, to: 3) }
    let changed = try #require(try await store.transcriptLines(of: ref)?.first)
    try await store.saveEdit(ref, replacing: changed, text: "正しい文")
    let edited = try #require(try await store.transcriptLines(of: ref)?.first)
    #expect(edited.voice == 2 && edited.text == "正しい文")
    try await store.assignVoice(ref, line: edited, to: 3)
    let locked = try #require(try await store.transcriptLines(of: ref)?.first)
    #expect(locked.text == "正しい文" && locked.editID == edited.editID && locked.voicedSegmentIDs == ["a"])
    try await store.mergeVoice(ref, 3, into: 1)
    #expect(try await store.voices(of: ref)?.voices == [1])
    #expect(try await store.voices(of: ref)?.next == 4)
    let last = try #require(try await store.voices(of: ref)?.lastChange)
    let markdown = try String(contentsOf: ref.folder.transcript, encoding: .utf8)
    #expect(markdown.contains("相手B] 正しい文"))
    let destination = root.appendingPathComponent("export")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let note = try await store.exportNote(ref, to: destination)
    #expect(try String(contentsOfFile: note.path, encoding: .utf8).contains("相手B] 正しい文"))
    try await store.revertEdit(ref, last)
    #expect(try await store.transcriptLines(of: ref)?.first?.voice == 3)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("相手D] 正しい文"))
    var again = file; again.segments = [voiceSegment("fresh", 0, 2, 0), voiceSegment("fresh-b", 4, 6, 1)]
    try await store.saveTranscription(ref, again)
    #expect(try await store.transcriptLines(of: ref)?.first?.text == "正しい文")
    #expect(try await store.transcriptLines(of: ref)?.first?.voice == 0)
    #expect(try await store.voices(of: ref)?.lastChange == nil)
    #expect(try await store.voices(of: ref)?.next == 4)
    await #expect(throws: TranscriptEditError.lineChanged) { try await store.assignVoice(ref, line: locked, to: 4) }
    await #expect(throws: TranscriptEditError.lineChanged) { try await store.mergeVoice(ref, 0, into: 9) }
}
