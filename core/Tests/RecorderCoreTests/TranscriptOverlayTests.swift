import Foundation
@testable import RecorderCore
import Testing

private func spoken(_ id: String, _ start: Double, _ end: Double, _ text: String, speaker: Track = .me,
                    logprob: Double = -0.1) -> TimelineSegment {
    .init(id: id, start: start, end: end, speaker: speaker, text: text, avgLogprob: logprob, noSpeechProb: 0, compressionRatio: 1)
}

private func transcription(createdAt: Double, _ segments: [TimelineSegment]) -> SegmentsFile {
    .init(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(timeIntervalSince1970: createdAt),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: segments)
}

private func fixture(_ name: String, _ type: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: type, subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

private func shown(_ lines: [TranscriptLine]) -> [String] {
    lines.map { "\($0.timestamp) \($0.speaker == .me ? "自分" : "相手") \($0.text)" }
}

// What this test pins is what a recording with edits renders to, on every path that renders it. Its expected values were
// captured from the code before the overlay was introduced, so a change that moves one byte fails here.
@Test func everyRenderPathOfARecordingWithEditsKeepsItsBytes() async throws {
    let first = [spoken("a", 0, 1, "おはようございます"), spoken("a2", 1.5, 2.5, "今日はよろしくお願いします"),
                 spoken("r", 4, 6, "では始めましょう", speaker: .remote), spoken("r2", 6.5, 7, "…", speaker: .remote),
                 spoken("b", 9, 10, "きょうわ"), spoken("b2", 12.5, 13.5, "ですね"),
                 spoken("c", 12, 13, "ご視聴ありがとうございました", speaker: .remote),
                 spoken("d", 16, 17, "えっと"),
                 spoken("e", 18, 19, "以上です", speaker: .remote), spoken("e2", 19.5, 20, "ありがとうございました", speaker: .remote)]
    // A new transcription cuts the same speech elsewhere and gives every segment a new id, so the edits find their lines by time.
    let second = [spoken("n1", 0, 2.4, "おはようございます今日はよろしくお願いします"),
                  spoken("n2", 4, 7, "では始めましょう", speaker: .remote),
                  spoken("n3", 9.2, 10.4, "きょうは"), spoken("n4", 12.6, 13.4, "ですね"), spoken("n5", 16.2, 16.9, "えっと"),
                  spoken("n6", 18, 20, "以上ですありがとうございました", speaker: .remote)]

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let exported = Date(timeIntervalSince1970: 1_794_238_200)
    let store = SessionStore(root: root.appendingPathComponent("sessions"), now: { exported },
                             timeZone: { TimeZone(identifier: "Asia/Tokyo")! })
    let (ref, lease) = try await store.create(.init(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
        remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    lease.release()
    let markdown = { try String(contentsOf: ref.folder.transcript, encoding: .utf8) }

    try await store.saveTranscription(ref, transcription(createdAt: 1000, first))
    // A recording transcribed without a vocabulary has no copy of its rules, and reads exactly as before them.
    #expect(!FileManager.default.fileExists(atPath: ref.folder.replacements.path))
    try await store.saveEdit(ref, replacing: try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" }), text: "今日は")
    try await store.saveEdit(ref, replacing: try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "えっと" }), text: "")
    #expect(try markdown() == fixture("overlay-edited", "md"))
    #expect(!FileManager.default.fileExists(atPath: ref.folder.transcriptBackup.path))
    #expect(shown(try #require(try await store.transcriptLines(of: ref))) == [
        "00:00:00 自分 おはようございます 今日はよろしくお願いします", "00:00:04 相手 では始めましょう", "00:00:09 自分 今日は",
        "00:00:12 自分 ですね", "00:00:16 自分 ", "00:00:18 相手 以上です ありがとうございました",
    ])

    try await store.saveTranscription(ref, transcription(createdAt: 2000, second))
    #expect(try markdown() == fixture("overlay-retranscribed", "md"))
    #expect(try String(contentsOf: ref.folder.transcriptBackup, encoding: .utf8) == fixture("overlay-edited", "md"))
    #expect(shown(try #require(try await store.transcriptLines(of: ref))) == [
        "00:00:00 自分 おはようございます今日はよろしくお願いします", "00:00:04 相手 では始めましょう", "00:00:09 自分 今日は",
        "00:00:12 自分 ですね", "00:00:16 自分 ", "00:00:18 相手 以上ですありがとうございました",
    ])

    let folder = root.appendingPathComponent("export")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let note = try await store.exportNote(ref, to: folder)
    let session = try await store.meta(of: ref).id.uuidString
    #expect(try String(contentsOfFile: note.path, encoding: .utf8).replacingOccurrences(of: session, with: "<session>")
            == fixture("overlay-note", "md"))

    // The two ways transcript.md is made again, which read the overlay from the folder as saveEdit does.
    try FileManager.default.removeItem(at: ref.folder.transcript)
    #expect(try await store.materials(of: ref).transcript == fixture("overlay-retranscribed", "md"))
    #expect(try markdown() == fixture("overlay-retranscribed", "md"))
    try FileManager.default.removeItem(at: ref.folder.transcript)
    try await store.rerenderTranscript(ref)
    #expect(try markdown() == fixture("overlay-retranscribed", "md"))
}
