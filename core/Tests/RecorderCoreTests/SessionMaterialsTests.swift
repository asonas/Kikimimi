import Foundation
@testable import RecorderCore
import Testing

private let startedAt = Date(timeIntervalSince1970: 1000)

private func spoken(_ id: String, _ start: Double, _ end: Double, _ text: String, speaker: Track = .me) -> TimelineSegment {
    .init(id: id, start: start, end: end, speaker: speaker, text: text, avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
}

private let conversation = [spoken("a", 0, 1, "おはよう"), spoken("b", 3.5, 4, "きょうわ"), spoken("c", 6.5, 7, "以上です")]

private func transcription() -> SegmentsFile {
    .init(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(timeIntervalSince1970: 1000),
          transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
          tracks: .init(me: .transcribed, remote: .transcribed), segments: conversation)
}

/// `blockedMarkdown`: while that file exists, writing transcript.md fails.
private func transcribedSession(blockedMarkdown: URL? = nil) async throws -> (store: SessionStore, ref: SessionRef, root: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root, now: { startedAt }, atomicWrite: { data, url in
        if let blockedMarkdown, url.lastPathComponent == "transcript.md",
           FileManager.default.fileExists(atPath: blockedMarkdown.path) { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
    })
    let (ref, lease) = try await store.create(.init(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
        remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    lease.release()
    try await store.saveTranscription(ref, transcription())
    return (store, ref, root)
}

private func note(_ kind: SessionNote.Kind, atSecond second: Double) -> SessionNote {
    SessionNote(kind: kind, at: startedAt.addingTimeInterval(second), clock: { 0 })
}

private func link(_ number: Int) -> URL { URL(string: "https://example.com/\(number)")! }

@Test func materialsNeverCarryALineAnEditHidWhileTranscriptMarkdownWasBehind() async throws {
    let blocker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let (store, ref, root) = try await transcribedSession(blockedMarkdown: blocker)
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: blocker) }
    let hidden = try #require(try await store.transcriptLines(of: ref)?.first { $0.text == "きょうわ" })

    try Data().write(to: blocker)
    await #expect(throws: TranscriptEditError.markdownNotUpdated) { try await store.saveEdit(ref, replacing: hidden, text: "") }
    try FileManager.default.removeItem(at: blocker)
    // The state the test is about: the edit is saved, and transcript.md on disk still shows the line.
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("きょうわ"))
    #expect(await store.transcriptIsBehindOverlay(ref))

    let materials = try await store.materials(of: ref)
    #expect(!materials.transcript.contains("きょうわ"))
    #expect(materials.transcript.contains("おはよう") && materials.transcript.contains("以上です"))
    #expect(materials.transcript == (try String(contentsOf: ref.folder.transcript, encoding: .utf8)))
}

@Test func materialsReadTranscriptMarkdownAsItIsOnDisk() async throws {
    let (store, ref, root) = try await transcribedSession()
    defer { try? FileManager.default.removeItem(at: root) }
    let byHand = "# 手で直した文字起こし\n\n[00:00:01] 自分: おはようございます\n"
    try Data(byHand.utf8).write(to: ref.folder.transcript)

    #expect(try await store.materials(of: ref).transcript == byHand)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.transcriptBackup.path))
}

@Test func materialsKeepEveryMemoAndTheFirstTenDistinctLinks() async throws {
    let (store, ref, root) = try await transcribedSession()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = note(.url(link(1)), atSecond: 10)
    try await store.appendNote(ref, note(.memo("最初のメモ"), atSecond: 5))
    try await store.appendNote(ref, first)
    try await store.appendNote(ref, note(.memo("二つ目のメモ"), atSecond: 65))
    try await store.appendNote(ref, note(.url(link(1)), atSecond: 70))
    for number in 2...12 { try await store.appendNote(ref, note(.url(link(number)), atSecond: Double(100 + number))) }
    try await store.appendNote(ref, note(.memo("リンクの後のメモ"), atSecond: 3725))

    let materials = try await store.materials(of: ref)
    #expect(materials.memos == [.init(time: "00:00:05", text: "最初のメモ"), .init(time: "00:01:05", text: "二つ目のメモ"),
                                .init(time: "01:02:05", text: "リンクの後のメモ")])
    #expect(materials.links.map(\.url) == (1...10).map(link))
    #expect(materials.links.first?.noteID == first.id)
    #expect(materials.links.first?.time == "00:00:10")
    #expect(materials.summary == nil)
}

@Test func materialsTakeLinkTitlesFromReferencesAndTheSummaryFromSummaryMarkdown() async throws {
    let (store, ref, root) = try await transcribedSession()
    defer { try? FileManager.default.removeItem(at: root) }
    let described = note(.url(link(1)), atSecond: 10)
    try await store.appendNote(ref, described)
    try await store.appendNote(ref, note(.url(link(2)), atSecond: 20))
    try await store.saveReferences(ref, [ReferenceRecord(url: link(1), title: "仕様書", oneLine: "仕様の概要", noteID: described.id)])
    try await store.saveSummary(ref, markdown: "## 概要\n本文")

    let materials = try await store.materials(of: ref)
    #expect(materials.links.map(\.title) == ["仕様書", nil])
    #expect(materials.links.map(\.oneLine) == ["仕様の概要", nil])
    #expect(materials.summary == "## 概要\n本文")
}

@Test func unreadableSummaryAndReferencesCountAsAbsentSoASummaryRunCanReplaceThem() async throws {
    let (store, ref, root) = try await transcribedSession()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.appendNote(ref, note(.url(link(1)), atSecond: 10))
    try Data(#"{"schemaVersion":2,"references":[]}"#.utf8).write(to: ref.folder.references)
    try Data([0xFF, 0xFE, 0x00]).write(to: ref.folder.summary)

    let materials = try await store.materials(of: ref)
    #expect(materials.links.map(\.url) == [link(1)])
    #expect(materials.links.first?.title == nil)
    #expect(materials.summary == nil)
}
