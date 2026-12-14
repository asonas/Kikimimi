import Foundation
import Testing
@testable import RecorderCore

@Test func referenceURLSettingDefaultsForOldSettingsAndPersistsOptOut() throws {
    let data = Data(#"{"language":"ja","modelVariant":"test","screenCaptureRequested":false}"#.utf8)
    var settings = try JSONDecoder().decode(Settings.self, from: data)
    #expect(settings.fetchReferenceURLs)
    settings.fetchReferenceURLs = false
    #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).fetchReferenceURLs == false)
}

@Test func recordingNoteClassification() {
    #expect(SessionNote.classify(" https://example.com/a ") == .url(URL(string: "https://example.com/a")!))
    let bare = SessionNote.classify("example.com")
    let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let detected = detector.firstMatch(in: "example.com", range: NSRange(location: 0, length: 11))!.url!
    #expect(bare == .url(detected))
    #expect(SessionNote.classify("https://example.com 説明") == .memo("https://example.com 説明"))
    #expect(SessionNote.classify("mailto:a@example.com") == .memo("mailto:a@example.com"))
    #expect(SessionNote.classify(" \n ") == nil)
    #expect(SessionNote.classify(" 日本語のメモ ") == .memo("日本語のメモ"))
}

private func recordingMeta() -> SessionMeta {
    SessionMeta(id: UUID(), company: "test", title: nil, timeZone: "UTC", startedAt: Date(timeIntervalSince1970: 100),
                app: .init(version: "1", build: "1", os: "test"), tracks: .init(me: .init(source: .allSystemAudio)))
}

@Test func recordingNoteTimelineAndEncoding() throws {
    var meta = recordingMeta()
    let note = SessionNote(kind: .memo("memo"), at: Date(timeIntervalSince1970: 112), clock: { 45 })
    #expect(note.timelineSeconds(in: meta) == 12)
    meta.tracks.me?.firstSampleHostSeconds = 40
    #expect(note.timelineSeconds(in: meta) == 5)
    meta.tracks.remote = .init(source: .allSystemAudio, firstSampleHostSeconds: 30)
    #expect(note.timelineSeconds(in: meta) == 15)
    meta.tracks.me?.firstSampleHostSeconds = 60
    meta.tracks.remote = nil
    #expect(note.timelineSeconds(in: meta) == 0)
    meta.tracks.me?.firstSampleHostSeconds = nil
    meta.startedAt = note.at.addingTimeInterval(1)
    #expect(note.timelineSeconds(in: meta) == 0)
    let json = try JSONEncoder().encode(note)
    #expect(try JSONDecoder().decode(SessionNote.self, from: json) == note)
    let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let kind = try #require(object["kind"] as? [String: String])
    #expect(kind == ["kind": "memo", "text": "memo"])
}

@Test func recordingNotesPersistUnderLeaseAndIgnoreTruncation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(.init(company: "test", remote: .allSystemAudio), mic: .allSystemAudio,
                                            remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
    defer { lease.release() }
    #expect(try await store.notes(of: ref).isEmpty)
    let url = URL(string: "https://example.com")!
    let first = SessionNote(kind: .url(url), clock: { 10 })
    let second = SessionNote(kind: .memo("メモ"), clock: { 20 })
    try await store.appendNote(ref, first)
    try await store.appendNote(ref, second)
    #expect(try await store.notes(of: ref) == [first, second])
    let handle = try FileHandle(forWritingTo: ref.folder.notes)
    try handle.seekToEnd(); try handle.write(contentsOf: Data("{broken".utf8)); try handle.close()
    #expect(try await store.notes(of: ref) == [first, second])
    #expect(try await store.state(of: ref) == .capturing)
    try await store.appendNote(ref, second)
    #expect(try await store.notes(of: ref) == [first, second, second])
    lease.release()
    let record = ReferenceRecord(url: url, title: "title", oneLine: "line", noteID: first.id)
    try await store.saveReferences(ref, [record])
    #expect(try await store.references(of: ref) == [record])
    #expect(ref.folder.exportInputs == [ref.folder.transcript, ref.folder.edits, ref.folder.summary, ref.folder.issueMap, ref.folder.notes, ref.folder.references, ref.folder.chat, ref.folder.replacements])
}

@Test func recordingReferenceMarkdown() {
    let segments = SegmentsFile(schemaVersion: 1, createdAt: Date(), transcriber: .init(engine: "test", engineVersion: nil, model: "test", language: "ja", chunking: "none"), tracks: .init(), segments: [])
    let meta = recordingMeta(), now = Date()
    let original = SessionNoteRenderer.render(meta: meta, segments: segments, summary: nil, now: now)
    #expect(original == SessionNoteRenderer.render(meta: meta, segments: segments, summary: nil, now: now, references: []))
    let output = SessionNoteRenderer.render(meta: meta, segments: segments, summary: nil, now: now, references: [
        .init(url: URL(string: "https://example.com")!, title: "[Title]", oneLine: "説明", timelineSeconds: 65),
        .init(url: URL(string: "https://example.org")!, timelineSeconds: 0)
    ])
    #expect(output.hasSuffix("\n## 参照URL\n\n- [\\[Title\\]](https://example.com) — 説明 (00:01:05)\n- [https://example.org](https://example.org) (00:00:00)\n"))
}

@Test func detailRowsKeepEntryOrderAndTakeFetchedTitles() {
    let meta = recordingMeta()
    let url = URL(string: "https://example.com")!, other = URL(string: "https://example.org")!
    let first = SessionNote(kind: .url(url), at: Date(timeIntervalSince1970: 105), clock: { 0 })
    let memo = SessionNote(kind: .memo("ここ深掘り"), at: Date(timeIntervalSince1970: 110), clock: { 0 })
    let again = SessionNote(kind: .url(url), at: Date(timeIntervalSince1970: 120), clock: { 0 })
    let unfetched = SessionNote(kind: .url(other), at: Date(timeIntervalSince1970: 130), clock: { 0 })
    let records = [ReferenceRecord(url: url, title: "Example", oneLine: "説明", noteID: first.id)]
    let rows = SessionNoteRow.rows(notes: [first, memo, again, unfetched], references: records, meta: meta)
    #expect(rows.map(\.id) == [first.id, memo.id, again.id, unfetched.id])
    #expect(rows.map(\.timelineSeconds) == [5, 10, 20, 30])
    #expect(rows[0].content == .url(url, title: "Example", oneLine: "説明"))
    #expect(rows[1].content == .memo("ここ深掘り"))
    // The same URL entered twice is fetched once; both entries show what was fetched.
    #expect(rows[2].content == .url(url, title: "Example", oneLine: "説明"))
    #expect(rows[3].content == .url(other, title: nil, oneLine: nil))
}
