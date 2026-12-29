import Foundation
import Testing
@testable import RecorderCore

private let start = Date(timeIntervalSince1970: 1_794_234_600) // 2026-11-09 23:30 JST
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
private let app = AppInfo(version: "0.1", build: "1", os: "test")
private let mic = TrackSource.mic(deviceUID: "uid", deviceName: "Mic", channel: 1, deviceChannels: 2)

private func temporaryRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func store(_ root: URL) -> SessionStore {
    SessionStore(root: root, now: { start }, timeZone: { tokyo })
}

private func create(_ store: SessionStore, company: String = "Acme") async throws -> (ref: SessionRef, lease: CaptureLease) {
    try await store.create(.init(company: company, remote: .allSystemAudio), mic: mic, remote: .allSystemAudio, app: app)
}

private func meta() -> SessionMeta {
    SessionMeta(id: UUID(), company: "Acme", title: nil, timeZone: tokyo.identifier, startedAt: start,
                app: app, tracks: .init(me: .init(source: mic), remote: .init(source: .allSystemAudio)))
}

@Test func saveRemoteSpeakersPreservesOtherMetadataAndRejectsCaptureLease() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store)
    defer { lease.release() }
    let before = try await store.meta(of: ref)
    await #expect(throws: (any Error).self) { try await store.saveRemoteSpeakers(ref, 3) }
    #expect(try await store.meta(of: ref) == before)
    lease.release()
    var expected = before
    for count in [3, 0] {
        try await store.saveRemoteSpeakers(ref, count)
        expected.remoteSpeakers = count
        #expect(try await store.meta(of: ref) == expected)
    }
}

@Test func listingThroughASymlinkKeepsTheLiveRecordingAndItsMemoKey() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
    let link = root.appendingPathComponent("Shortcut", isDirectory: false)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: recordings)
    let store = store(link.appendingPathComponent("Sessions", isDirectory: true))
    let (ref, lease) = try await create(store)
    defer { lease.release() }
    let listing = try #require(try await store.list().first)
    #expect(listing.ref == ref)
    #expect(listing.state == .capturing)
}

@Test func sessionStorePersistsEventSnapshotAndNamesFolderFromEventTitle() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let event = CalendarEvent(id: "event/occurrence", title: "会社A / 二次面接", start: start,
                              end: start.addingTimeInterval(3600), calendarID: "work", calendarTitle: "仕事",
                              meetingURL: URL(string: "https://zoom.us/j/123"),
                              eventIdentifier: "occurrence", externalIdentifier: "series",
                              notes: "Tsukimino の二次面接", attendees: ["月見野 ひかり", "hikari@tsukimino.example"])
    let snapshot = SessionEvent(event)
    let draft = SessionDraft(company: event.title, remote: .allSystemAudio, event: snapshot)
    let (ref, lease) = try await store.create(draft, mic: mic, remote: .allSystemAudio, app: app)
    defer { lease.release() }
    let saved = try await store.meta(of: ref)
    #expect(saved.company == event.title)
    #expect(saved.title == nil)
    #expect(saved.event == snapshot)
    let listing = try #require(try await store.list().first)
    #expect(listing.occurrence == Agenda.Occurrence("occurrence", start: start))
    #expect(Agenda(events: [event], sessions: [listing]).rows.map(\.id) == [.event(event.id)])
    #expect(saved.event?.notes == "Tsukimino の二次面接")
    #expect(saved.event?.attendees == ["月見野 ひかり", "hikari@tsukimino.example"])
    #expect(ref.folder.url.lastPathComponent == "2026-11-09_2330_会社A_-_二次面接")
}

private func write<T: Encodable>(_ value: T, to url: URL) throws {
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(value).write(to: url, options: .atomic)
}

private func segments(version: Int = 1) -> SegmentsFile {
    SegmentsFile(schemaVersion: version, createdAt: start,
                 transcriber: .init(engine: "fake", engineVersion: nil, model: "test", language: "ja", chunking: "none"),
                 tracks: .init(remote: .transcribed), segments: [])
}

@Test func retryNotePreservesTheOriginalAndDoesNotDuplicateACompletedWrite() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root), (ref, lease) = try await create(store)
    defer { lease.release() }
    let memo = SessionNote(kind: .memo("確認する"), at: start, clock: { 10 })
    try await store.retryNote(ref, memo)
    try await store.retryNote(ref, memo)
    #expect(try await store.notes(of: ref) == [memo])
}

@Test func sessionStoreExportMergesReferencesAndKeepsFirstURLTime() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let store = store(root), (ref, lease) = try await create(store)
    let url = URL(string: "https://example.com")!, other = URL(string: "https://example.org")!
    let first = SessionNote(kind: .url(url), at: start.addingTimeInterval(5), clock: { 10 })
    try await store.appendNote(ref, first)
    try await store.appendNote(ref, .init(kind: .memo("memo"), clock: { 11 }))
    try await store.appendNote(ref, .init(kind: .url(other), at: start.addingTimeInterval(7), clock: { 12 }))
    try await store.appendNote(ref, .init(kind: .url(url), at: start.addingTimeInterval(9), clock: { 14 }))
    lease.release()
    try await store.saveReferences(ref, [.init(url: url, title: "Example", oneLine: "説明", noteID: first.id)])
    try await store.saveTranscription(ref, segments())
    let export = try await store.exportNote(ref, to: destination)
    let markdown = try String(contentsOfFile: export.path, encoding: .utf8)
    #expect(markdown.hasSuffix("\n## 参照URL\n\n- [Example](https://example.com) — 説明 (00:00:05)\n- [https://example.org](https://example.org) (00:00:07)\n"))
}

@Test func sessionStoreExportsManuallyOverwritesSameNoteAndRecordsHistory() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let store = store(root), (ref, lease) = try await create(store)
    lease.release()
    try await store.saveTranscription(ref, segments())
    try await store.saveSummary(ref, markdown: "## 概要\nfirst")
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    let originalSegments = try Data(contentsOf: ref.folder.segments)
    let originalTranscript = try Data(contentsOf: ref.folder.transcript)
    let first = try await store.exportNote(ref, to: destination)
    #expect(first.path == destination.appendingPathComponent(ref.folder.url.lastPathComponent + ".md").path)
    #expect(try String(contentsOf: URL(fileURLWithPath: first.path), encoding: .utf8).contains("### 概要\nfirst"))
    #expect(try await store.meta(of: ref).export == first)
    try await store.saveSummary(ref, markdown: "## 概要\nsecond")
    let second = try await store.exportNote(ref, to: destination)
    #expect(first.path == second.path)
    #expect(try String(contentsOf: URL(fileURLWithPath: first.path), encoding: .utf8).contains("### 概要\nsecond"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 1)
    #expect(try Data(contentsOf: ref.folder.segments) == originalSegments)
    #expect(try Data(contentsOf: ref.folder.transcript) == originalTranscript)
}

@Test func exportPreservesExternalChangesAndCopiesWithoutTouchingTheOriginal() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let store = store(root)
    let ref = try await transcribedSession(store)
    let first = try await store.exportNote(ref, to: destination)
    let original = URL(fileURLWithPath: first.path)
    let edited = try Data(contentsOf: original) + Data("利用者の追記".utf8)
    try edited.write(to: original)
    await #expect(throws: SessionExportError.noteChanged(path: first.path)) {
        try await store.exportNote(ref, to: destination)
    }
    #expect(try await store.meta(of: ref).export == first)
    let copy = try await store.exportNote(ref, to: destination, asCopy: true)
    #expect(copy.path != first.path)
    #expect(try await store.exportNote(ref, to: destination).path == copy.path)
    #expect(try Data(contentsOf: original) == edited)
}

@Test(arguments: [false, true]) func clearingExportedChatRequiresAnotherExport(legacy: Bool) async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let store = store(root)
    let ref = try await transcribedSession(store)
    try await store.appendExchange(ref, .init(id: UUID(), askedAt: start, answeredAt: start,
                                              question: "質問文", pages: [], answer: "回答文", model: "test"))
    let first = try await store.exportNote(ref, to: destination)
    #expect(!first.isOutdated(in: ref.folder))
    if legacy { try await store.update(ref) { $0.export = SessionExport(path: first.path, at: first.at) } }
    try await store.clearChat(ref)
    let current = try #require(try await store.meta(of: ref).export)
    #expect(current.isOutdated(in: ref.folder))
    #expect(try String(contentsOfFile: first.path, encoding: .utf8).contains("回答文"))
    if legacy {
        await #expect(throws: SessionExportError.noteChanged(path: first.path)) {
            try await store.exportNote(ref, to: destination)
        }
    }
    let next = try await store.exportNote(ref, to: destination, asCopy: legacy)
    #expect(!next.isOutdated(in: ref.folder))
    #expect(try !String(contentsOfFile: next.path, encoding: .utf8).contains("回答文"))
}

@Test func sessionStoreNumbersSeparateRecordingsForOneCalendarEvent() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let event = SessionEvent(title: "定例", start: start, end: start.addingTimeInterval(3600),
                             meetingURL: nil, calendarTitle: "仕事")
    let draft = SessionDraft(title: event.title, remote: .allSystemAudio, event: event)
    let firstStore = store(root)
    let secondStore = SessionStore(root: root, now: { start.addingTimeInterval(120) }, timeZone: { tokyo })
    let (first, firstLease) = try await firstStore.create(draft, mic: mic, remote: .allSystemAudio, app: app)
    firstLease.release()
    let (second, secondLease) = try await secondStore.create(draft, mic: mic, remote: .allSystemAudio, app: app)
    secondLease.release()

    try await firstStore.saveTranscription(first, segments())
    try await secondStore.saveTranscription(second, segments())
    let existing = destination.appendingPathComponent("2026-11-09_2330_定例.md")
    let original = Data("既存ノート".utf8)
    try original.write(to: existing)
    let firstExport = try await firstStore.exportNote(first, to: destination)
    let secondExport = try await secondStore.exportNote(second, to: destination)
    #expect(try Data(contentsOf: existing) == original)
    #expect(URL(fileURLWithPath: firstExport.path).lastPathComponent == "2026-11-09_2330_定例-2.md")
    #expect(URL(fileURLWithPath: secondExport.path).lastPathComponent == "2026-11-09_2330_定例-3.md")
    #expect(try await secondStore.exportedNote(of: second)?.path == secondExport.path)

    try await secondStore.saveSummary(second, markdown: "更新された要約")
    let updated = try await secondStore.exportNote(second, to: destination)
    #expect(updated.path == secondExport.path)
    #expect(try String(contentsOfFile: updated.path, encoding: .utf8).contains("更新された要約"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 3)
}

@Test func sessionStoreExportDoesNotCreateMissingFolderOrRecordFailedWrites() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let store = SessionStore(root: root, now: { start }, timeZone: { tokyo }, atomicWrite: { data, url in
        if url.deletingLastPathComponent().path == destination.path { throw CocoaError(.fileWriteNoPermission) }
        try data.write(to: url, options: .atomic)
    })
    let (ref, lease) = try await create(store); lease.release()
    try await store.saveTranscription(ref, segments())
    let absent = destination.appendingPathComponent("missing")
    await #expect(throws: SessionExportError.folderMissing) { try await store.exportNote(ref, to: absent) }
    #expect(!FileManager.default.fileExists(atPath: absent.path))
    await #expect(throws: CocoaError.self) { try await store.exportNote(ref, to: destination) }
    #expect(try await store.meta(of: ref).export == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
}

@Test func sessionStoreSavesCompleteSummaryAndKeepsOnePreviousVersion() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store)
    await #expect(throws: CocoaError.self) { try await store.saveSummary(ref, markdown: "locked") }
    lease.release()
    let metaBefore = try Data(contentsOf: ref.folder.meta)
    try await store.saveSummary(ref, markdown: "first")
    #expect(!FileManager.default.fileExists(atPath: ref.folder.summaryBackup.path))
    try await store.saveSummary(ref, markdown: "second")
    #expect(try String(contentsOf: ref.folder.summaryBackup, encoding: .utf8) == "first")
    try await store.saveSummary(ref, markdown: "third")
    #expect(try String(contentsOf: ref.folder.summaryBackup, encoding: .utf8) == "second")
    #expect(try String(contentsOf: ref.folder.summary, encoding: .utf8) == "third")
    #expect(try Data(contentsOf: ref.folder.meta) == metaBefore)
}

@Test func folderNamerSanitizesAndPreservesGraphemeClusters() {
    let family = "👨‍👩‍👧‍👦"
    let rows: [(String, String)] = [
        ("A/B:C", "A-B-C"), ("A\\B*?\"<>|C", "A-B------C"),
        ("..", "untitled"), (".hidden", "hidden"), ("--_...Acme..._--", "Acme"),
        ("  \t\n ", "untitled"), ("A   B", "A_B"), ("A\u{0000}B", "A-B"),
        ("Cafe\u{301}", "Café"),
        (String(repeating: "社", count: 41), String(repeating: "社", count: 40)),
        (String(repeating: "社", count: 39) + family + "後", String(repeating: "社", count: 39) + family),
    ]
    for (company, expected) in rows {
        let name = FolderNamer.name(company: company, startedAt: start, timeZone: tokyo, taken: [])
        #expect(name == "2026-11-09_2330_" + expected)
    }
    let utc = FolderNamer.name(company: "Acme", startedAt: start, timeZone: TimeZone(secondsFromGMT: 0)!, taken: [])
    #expect(utc == "2026-11-09_1430_Acme")
}

@Test func folderNamerResolvesCaseInsensitiveAndManyCollisions() {
    let base = "2026-11-09_2330_Acme"
    #expect(FolderNamer.name(company: "Acme", startedAt: start, timeZone: tokyo, taken: [base.lowercased()]) == base + "-2")
    var taken = Set((2...1000).map { base + "-\($0)" }); taken.insert(base)
    #expect(FolderNamer.name(company: "Acme", startedAt: start, timeZone: tokyo, taken: taken) == base + "-1001")
}

@Test func sessionClassifierExhaustiveEvidenceTable() {
    for finished in [false, true] {
        for held in [false, true] {
            for spoolMask in 0..<4 {
                for audioMask in 0..<4 {
                    // Which tracks meta.json has the audio's facts of
                    for factsMask in 0..<4 {
                        for validSegments in [false, true] {
                            var value = meta()
                            if finished { value.capture = .finished(endedAt: start, reason: .user) }
                            // A track that was starting when the app died has a time and no audio, and never will
                            value.tracks.me?.firstSampleHostSeconds = 100
                            let facts = TrackAudio(file: "a.m4a", sampleRate: 48_000, frames: 48_000, peakDBFS: -6)
                            value.tracks.me?.audio = factsMask & 1 != 0 ? facts : nil
                            value.tracks.remote?.audio = factsMask & 2 != 0 ? facts : nil
                            let inventory = FolderInventory(meta: .success(value), lockHeld: held,
                                spoolExists: .init(me: spoolMask & 1 != 0, remote: spoolMask & 2 != 0),
                                finalAudioExists: .init(me: audioMask & 1 != 0, remote: audioMask & 2 != 0),
                                segmentsDecodes: validSegments)
                            let expected: SessionState
                            if held { expected = .capturing }
                            else if !finished || spoolMask != 0 || (audioMask & ~factsMask) != 0 { expected = .needsFinalize }
                            else if audioMask == 0 { expected = .unusable("no audio") }
                            else { expected = validSegments ? .transcribed : .readyToTranscribe }
                            #expect(SessionClassifier.classify(inventory) == expected)
                        }
                    }
                }
            }
        }
    }
}

@Test func sessionClassifierRejectsBadMetaBeforeHeldLock() {
    for problem in [InventoryProblem.missing, .undecodable("bad"), .newerSchema(2)] {
        for held in [false, true] {
            let inventory = FolderInventory(meta: .failure(problem), lockHeld: held,
                spoolExists: .init(me: true), finalAudioExists: .init(me: true), segmentsDecodes: true)
            guard case .unusable = SessionClassifier.classify(inventory) else {
                Issue.record("invalid meta must take precedence over a lock"); continue
            }
        }
    }
}

@Test func sessionStoreCreatesTwentyConcurrentFoldersWithHeldLeases() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let shared = store(root)
    let results = try await withThrowingTaskGroup(of: (SessionRef, CaptureLease).self) { group in
        for _ in 0..<20 { group.addTask { try await create(shared) } }
        var results: [(SessionRef, CaptureLease)] = []
        for try await value in group { results.append(value) }
        return results
    }
    defer { results.forEach { $0.1.release() } }
    #expect(Set(results.map { $0.0.folder }).count == 20)
    #expect(Set(results.map { $0.0.id }).count == 20)
    for (ref, _) in results {
        #expect(CaptureLease.isHeld(ref.folder.lock))
        #expect(CaptureLease.acquire(ref.folder.lock) == nil)
        #expect(try await shared.state(of: ref) == .capturing)
        let value = try await shared.meta(of: ref)
        #expect(value.id == ref.id)
        #expect(value.startedAt == start)
        #expect(value.timeZone == "Asia/Tokyo")
        #expect(value.tracks.me?.source == mic)
        #expect(value.tracks.remote?.source == .allSystemAudio)
        #expect(value.capture == .inProgress)
    }
}

@Test func sessionStoreReservesNamesAcrossIndependentStores() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let results = try await withThrowingTaskGroup(of: (SessionRef, CaptureLease).self) { group in
        for _ in 0..<20 { group.addTask { try await create(store(root)) } }
        var results: [(SessionRef, CaptureLease)] = []
        for try await value in group { results.append(value) }
        return results
    }
    defer { results.forEach { $0.1.release() } }
    #expect(Set(results.map { $0.0.folder }).count == 20)
    #expect(results.allSatisfy { CaptureLease.isHeld($0.0.folder.lock) })
}

@Test func sessionStoreAtomicUpdatesNeverExposePartialMeta() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store); defer { lease.release() }
    try await store.update(ref) { $0.company = "initial"; $0.title = "initial" }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            for _ in 0..<1000 {
                let value = try decoder.decode(SessionMeta.self, from: Data(contentsOf: ref.folder.meta))
                #expect(value.company == value.title)
                await Task.yield()
            }
        }
        group.addTask {
            for index in 0..<200 {
                let text = "\(index)" + String(repeating: "社", count: index % 2 == 0 ? 1 : 10000)
                try await store.update(ref) { $0.company = text; $0.title = text }
                await Task.yield()
            }
        }
        try await group.waitForAll()
    }
}

@Test func sessionStoreConcurrentUpdatesDoNotLoseChanges() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store); defer { lease.release() }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<100 { group.addTask { try await store.update(ref) { $0.company = $0.company.map { $0 + "x" } } } }
        try await group.waitForAll()
    }
    #expect(try await store.meta(of: ref).company == "Acme" + String(repeating: "x", count: 100))
}

@Test func sessionStoreListsRenamedSessionsAndIgnoresGarbage() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store)
    lease.release()
    for name in ["unrelated", "broken"] {
        let folder = SessionFolder(url: root.appendingPathComponent(name))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        if name == "broken" { try Data("bad".utf8).write(to: folder.meta) }
    }
    try Data().write(to: root.appendingPathComponent("plain-file"))
    let renamed = root.appendingPathComponent("renamed")
    try FileManager.default.moveItem(at: ref.folder.url, to: renamed)
    let list = try await store.list()
    #expect(list.count == 1)
    #expect(list.first?.id == ref.id)
    #expect(list.first?.ref.folder.url.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
    #expect(list.first?.durationSeconds == nil)
    #expect(list.first?.state == .needsFinalize)
    #expect(list.first?.hasSummary == false)
    let summary = SessionFolder(url: renamed).summary
    try Data("## 要約\n面接の内容".utf8).write(to: summary)
    #expect(try await store.list().first?.hasSummary == true)
    try FileManager.default.removeItem(at: summary)
    #expect(try await store.list().first?.hasSummary == false)
}

@Test func sessionStoreLockAndAudioEvidenceDetermineState() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store)
    #expect(try await store.state(of: ref) == .capturing)
    lease.release()
    #expect(try await store.state(of: ref) == .needsFinalize)
    try await store.update(ref) { $0.capture = .finished(endedAt: start, reason: .user) }
    #expect(try await store.state(of: ref) == .unusable("no audio"))
    try Data().write(to: ref.folder.audio(.remote))
    // The app died before meta.json got the facts: transcribed now, the track would be skipped as one without audio
    #expect(try await store.state(of: ref) == .needsFinalize)
    try await store.update(ref) {
        $0.tracks.remote?.audio = .init(file: "audio-remote.m4a", sampleRate: 48_000, frames: 48_000, peakDBFS: -6)
    }
    #expect(try await store.state(of: ref) == .readyToTranscribe)
    try write(segments(), to: ref.folder.segments)
    #expect(try await store.state(of: ref) == .transcribed)
    #expect(try await store.segments(of: ref) == segments())
    try write(segments(version: SegmentsFile.currentSchemaVersion + 1), to: ref.folder.segments)
    #expect(try await store.state(of: ref) == .readyToTranscribe)
    try Data("bad".utf8).write(to: ref.folder.segments)
    #expect(try await store.state(of: ref) == .readyToTranscribe)
    try Data().write(to: ref.folder.spool(.me))
    #expect(try await store.state(of: ref) == .needsFinalize)
    let secondLease = try #require(CaptureLease.acquire(ref.folder.lock))
    #expect(try await store.state(of: ref) == .capturing)
    secondLease.release()
}

@Test func sessionStoreRefusesNewerSchemaWithoutWritingOrDeleting() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store); defer { lease.release() }
    let future = Data(#"{"schemaVersion":2,"future":"preserve me"}"#.utf8)
    try future.write(to: ref.folder.meta)
    guard case .unusable = try await store.state(of: ref) else { Issue.record("expected unusable"); return }
    await #expect(throws: SessionMetaError.newerThanSupported(found: 2, supported: 1)) {
        try await store.update(ref) { $0.company = "changed" }
    }
    await #expect(throws: SessionMetaError.self) { try await store.discardIfEmpty(ref) }
    #expect(try Data(contentsOf: ref.folder.meta) == future)
}

@Test func sessionStoreDiscardRefusesEveryAudioArtifactAndWhatTheUserWrote() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    for track in Track.allCases {
        for kind in 0..<3 {
            let (ref, lease) = try await create(store); defer { lease.release() }
            let file = [ref.folder.spool(track), ref.folder.audio(track), ref.folder.audioPart(track)][kind]
            let bytes = Data([1, 2, 3]); try bytes.write(to: file)
            await #expect(throws: CocoaError.self) { try await store.discardIfEmpty(ref) }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }
    for kind in 0..<2 {
        let (ref, lease) = try await create(store); defer { lease.release() }
        if kind == 0 { try await store.appendNote(ref, SessionNote(kind: .memo("決めたこと"), at: start)) }
        else { try await store.appendLiveChat(ref, .input(LiveChatInput(text: "締め切りは？", at: start))) }
        await #expect(throws: CocoaError.self) { try await store.discardIfEmpty(ref) }
        #expect(FileManager.default.fileExists(atPath: (kind == 0 ? ref.folder.notes : ref.folder.liveChat).path))
    }
    let (empty, lease) = try await create(store); defer { lease.release() }
    try await store.discardIfEmpty(empty)
    #expect(!FileManager.default.fileExists(atPath: empty.folder.url.path))
}

@Test func sessionStoreRejectsUpdateIntroducingNewerSchema() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store); defer { lease.release() }
    let before = try Data(contentsOf: ref.folder.meta)
    await #expect(throws: SessionMetaError.newerThanSupported(found: 2, supported: 1)) {
        try await store.update(ref) { $0.schemaVersion = 2 }
    }
    #expect(try Data(contentsOf: ref.folder.meta) == before)
}

@Test func sessionStoreHandlesMissingRootMetaAndSegments() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let missing = store(root.appendingPathComponent("absent"))
    #expect(try await missing.list().isEmpty)
    let ref = SessionRef(id: UUID(), folder: .init(url: root.appendingPathComponent("not-a-session")))
    #expect(try await missing.segments(of: ref) == nil)
    guard case .unusable = try await missing.state(of: ref) else { Issue.record("expected unusable"); return }
}

@Test func sessionStoreCreatePreservesExistingCaseInsensitiveCollision() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let existing = root.appendingPathComponent("2026-11-09_2330_acme")
    let bytes = Data("keep".utf8)
    try bytes.write(to: existing)
    let (ref, lease) = try await create(store(root)); defer { lease.release() }
    #expect(ref.folder.url.lastPathComponent == "2026-11-09_2330_Acme-2")
    #expect(try Data(contentsOf: existing) == bytes)
}

@Test func sessionTimelineOffsetsAndDurationIncludeLateStartingTrack() {
    var value = meta()
    #expect(SessionTimeline.offsets(of: value.tracks) == .init())
    #expect(SessionTimeline.duration(of: value) == 0)
    value.tracks.remote?.firstSampleHostSeconds = 100
    value.tracks.remote?.audio = .init(file: "remote", sampleRate: 48_000, frames: 96_000, peakDBFS: -1)
    #expect(SessionTimeline.offsets(of: value.tracks) == .init(remote: 0))
    #expect(SessionTimeline.duration(of: value) == 2)
    value.tracks.me?.firstSampleHostSeconds = 100.5
    value.tracks.me?.audio = .init(file: "self", sampleRate: 44_100, frames: 132_300, peakDBFS: -1)
    #expect(SessionTimeline.offsets(of: value.tracks) == .init(me: 0.5, remote: 0))
    #expect(SessionTimeline.duration(of: value) == 3.5)
    value.tracks.me?.firstSampleHostSeconds = 100
    #expect(SessionTimeline.offsets(of: value.tracks) == .init(me: 0, remote: 0))
}

@Test func sessionStoreListingDurationComesFromFinalizedAudio() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = store(root)
    let (ref, lease) = try await create(store); defer { lease.release() }
    try await store.update(ref) {
        $0.capture = .finished(endedAt: start.addingTimeInterval(9), reason: .user)
        $0.tracks.remote?.firstSampleHostSeconds = 100
        $0.tracks.remote?.audio = .init(file: "remote", sampleRate: 48_000, frames: 96_000, peakDBFS: -1)
        $0.tracks.me?.firstSampleHostSeconds = 100.5
        $0.tracks.me?.audio = .init(file: "self", sampleRate: 48_000, frames: 144_000, peakDBFS: -1)
    }
    #expect(try await store.list().first?.durationSeconds == 3.5)
}

private final class TrashRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var moved: [URL] { lock.withLock { urls } }
    func move(_ url: URL) { lock.withLock { urls.append(url) } }
}

private func transcribedSession(_ store: SessionStore) async throws -> SessionRef {
    let (ref, lease) = try await create(store)
    lease.release()
    try await store.update(ref) { $0.capture = .finished(endedAt: start, reason: .user) }
    try Data().write(to: ref.folder.audio(.remote))
    try await store.saveTranscription(ref, segments())
    return ref
}

@Test func sessionStoreTrashMovesTheExportedNoteThenTheFolder() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let trash = TrashRecorder()
    let store = SessionStore(root: root, now: { start }, timeZone: { tokyo }, atomicWrite: { try $0.write(to: $1, options: .atomic) },
                             moveToTrash: { trash.move($0) })
    let ref = try await transcribedSession(store)
    let note = try await store.exportNote(ref, to: destination)
    try await store.trash(ref, confirmedNote: URL(fileURLWithPath: note.path), confirmedCanvas: nil)
    #expect(trash.moved.map(\.standardizedFileURL) == [URL(fileURLWithPath: note.path), ref.folder.url].map(\.standardizedFileURL))
}

@Test func sessionStoreTrashLeavesFilesThatAreNotThisSessionsNote() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let trash = TrashRecorder()
    let store = SessionStore(root: root, now: { start }, timeZone: { tokyo }, atomicWrite: { try $0.write(to: $1, options: .atomic) },
                             moveToTrash: { trash.move($0) })
    // A file of the note's name that another session (or the user) wrote in its place
    let replaced = try await transcribedSession(store)
    let replacedNote = URL(fileURLWithPath: try await store.exportNote(replaced, to: destination).path)
    try Data("---\nsession: \(UUID().uuidString)\n---\n".utf8).write(to: replacedNote)
    // The confirmation showed it before it was replaced
    await #expect(throws: SessionTrashError.noteChanged) { try await store.trash(replaced, confirmedNote: replacedNote, confirmedCanvas: nil) }
    #expect(try await store.exportedNote(of: replaced) == nil)
    try await store.trash(replaced, confirmedNote: nil, confirmedCanvas: nil)

    // This session's id, under a name exportNote would not give it
    let renamed = try await transcribedSession(store)
    let other = destination.appendingPathComponent("someone-else.md")
    try Data("---\nsession: \(renamed.id.uuidString)\n---\n".utf8).write(to: other)
    try await store.update(renamed) { $0.export = SessionExport(path: other.path, at: start) }
    await #expect(throws: SessionTrashError.noteChanged) { try await store.trash(renamed, confirmedNote: other, confirmedCanvas: nil) }
    #expect(try await store.exportedNote(of: renamed) == nil)
    try await store.trash(renamed, confirmedNote: nil, confirmedCanvas: nil)

    #expect(trash.moved.map(\.standardizedFileURL) == [replaced.folder.url, renamed.folder.url].map(\.standardizedFileURL))
}

@Test func sessionStoreTrashMovesNothingWhenTheNoteIsNotTheConfirmedOne() async throws {
    let root = try temporaryRoot(), destination = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: destination) }
    let trash = TrashRecorder()
    let store = SessionStore(root: root, now: { start }, timeZone: { tokyo }, atomicWrite: { try $0.write(to: $1, options: .atomic) },
                             moveToTrash: { trash.move($0) })
    // Exported after the confirmation said there was no note
    let ref = try await transcribedSession(store)
    _ = try await store.exportNote(ref, to: destination)
    await #expect(throws: SessionTrashError.noteChanged) { try await store.trash(ref, confirmedNote: nil, confirmedCanvas: nil) }
    #expect(trash.moved.isEmpty)
}

@Test func sessionStoreTrashRefusesACapturingOrNewerSession() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let trash = TrashRecorder()
    let store = SessionStore(root: root, now: { start }, timeZone: { tokyo }, atomicWrite: { try $0.write(to: $1, options: .atomic) },
                             moveToTrash: { trash.move($0) })
    let (capturing, lease) = try await create(store); defer { lease.release() }
    await #expect(throws: SessionTrashError.inUse) { try await store.trash(capturing, confirmedNote: nil, confirmedCanvas: nil) }

    let newer = try await transcribedSession(store)
    try Data(#"{"schemaVersion":2}"#.utf8).write(to: newer.folder.meta)
    await #expect(throws: SessionMetaError.self) { try await store.trash(newer, confirmedNote: nil, confirmedCanvas: nil) }

    // The folder the user chose now holds another session's meta.json
    let chosen = try await transcribedSession(store), other = try await transcribedSession(store)
    try Data(contentsOf: other.folder.meta).write(to: chosen.folder.meta)
    await #expect(throws: SessionTrashError.replaced) { try await store.trash(chosen, confirmedNote: nil, confirmedCanvas: nil) }
    #expect(trash.moved.isEmpty)
}

// The name and the folder must show the same minute: both come from the one start time the store took.
@Test func anUntitledRecordingIsNamedByTheMinuteItStarted() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let (ref, lease) = try await store(root).create(.init(title: nil, remote: .allSystemAudio), mic: mic, remote: .allSystemAudio, app: app)
    defer { lease.release() }
    #expect(try await store(root).meta(of: ref).title == "2026-11-09-23-30")
    #expect(ref.folder.url.lastPathComponent == "2026-11-09_2330_2026-11-09-23-30")
}

// MARK: earlier summary

private func recorded(_ root: URL, at offset: TimeInterval, external: String? = nil, identifier: String? = nil,
                      title: String = "週次定例", calendar: String = "仕事", summary: String? = nil) async throws -> SessionRef {
    let begin = start.addingTimeInterval(offset)
    let store = SessionStore(root: root, now: { begin }, timeZone: { tokyo })
    let event = (external == nil && identifier == nil) ? nil
        : SessionEvent(title: title, start: begin, end: begin.addingTimeInterval(3600), meetingURL: nil, calendarTitle: calendar,
                       eventIdentifier: identifier, externalIdentifier: external)
    let (ref, lease) = try await store.create(.init(company: title, remote: .allSystemAudio, event: event),
                                              mic: mic, remote: .allSystemAudio, app: app)
    lease.release()
    if let summary { try await store.saveSummary(ref, markdown: summary) }
    return ref
}

@Test func earlierSummaryIsTheLatestEarlierRecordingOfTheSameEvent() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    _ = try await recorded(root, at: -4000, external: "weekly", summary: "古い要約")
    let previous = try await recorded(root, at: -3000, external: "weekly", summary: "前回の要約")
    _ = try await recorded(root, at: -2000, external: "weekly", summary: "  \n")
    _ = try await recorded(root, at: -1500, external: "weekly")
    _ = try await recorded(root, at: -1000, external: "other", summary: "別の予定の要約")
    _ = try await recorded(root, at: -500, summary: "予定の無い録音の要約")
    _ = try await recorded(root, at: 1000, external: "weekly", summary: "後の録音の要約")
    let current = try await recorded(root, at: 0, external: "weekly", summary: "今回の要約")
    let found = try #require(try await SessionStore(root: root).earlierSummary(of: current))
    #expect(found.text == "前回の要約")
    #expect(found.meeting.id == previous.id)
    #expect(found.meeting.title == "週次定例")
}

@Test func earlierSummaryNeverMatchesWithoutAnIdentifierInCommon() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    _ = try await recorded(root, at: -3000, summary: "予定の無い録音の要約")
    _ = try await recorded(root, at: -2000, external: "other", identifier: "shared", summary: "外部IDが違う録音の要約")
    _ = try await recorded(root, at: -1000, identifier: "other-occurrence", summary: "別の回の要約")
    _ = try await recorded(root, at: -900, external: "weekly", calendar: "私用", summary: "別のカレンダーの要約")
    _ = try await recorded(root, at: -800, external: " ", summary: "空白の外部IDの録音の要約")
    _ = try await recorded(root, at: -700, identifier: "", summary: "空のIDの録音の要約")
    let blankCurrent = try await recorded(root, at: -600, external: " ", identifier: "")
    let noEvent = try await recorded(root, at: 0)
    let withExternal = try await recorded(root, at: 1, external: "weekly", identifier: "shared")
    let store = SessionStore(root: root)
    #expect(try await store.earlierSummary(of: noEvent) == nil)
    #expect(try await store.earlierSummary(of: withExternal) == nil)
    #expect(try await store.earlierSummary(of: blankCurrent) == nil)
}

@Test func earlierSummaryFallsBackToTheEventIdentifierOnlyWithoutAnExternalOne() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let previous = try await recorded(root, at: -1000, identifier: "occurrence", summary: "前回の要約")
    let current = try await recorded(root, at: 0, identifier: "occurrence")
    let found = try #require(try await SessionStore(root: root).earlierSummary(of: current))
    #expect(found.meeting.id == previous.id)
}

@Test func earlierSummaryIsCutAtTheLimitAndSaysSo() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    _ = try await recorded(root, at: -1000, external: "weekly", summary: String(repeating: "あ", count: 7_000))
    let current = try await recorded(root, at: 0, external: "weekly")
    let found = try #require(try await SessionStore(root: root).earlierSummary(of: current))
    #expect(found.text.hasPrefix("あああ"))
    #expect(found.text.hasSuffix("省略しました)"))
    #expect(found.text.count <= SessionStore.earlierSummaryLimit)
}

@Test func aSummaryRecordsTheEarlierMeetingItWasWrittenWithAndAReRunClearsIt() async throws {
    let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let (ref, lease) = try await create(store(root)); lease.release()
    let earlier = EarlierMeeting(id: UUID(), startedAt: start, title: "週次定例")
    #expect(try await store(root).meta(of: ref).summaryEarlier == nil)
    try await store(root).saveSummary(ref, markdown: "1回目", earlier: earlier)
    #expect(try await store(root).meta(of: ref).summaryEarlier == earlier)
    try await store(root).saveSummary(ref, markdown: "2回目")
    #expect(try await store(root).meta(of: ref).summaryEarlier == nil)
    #expect(try String(contentsOf: ref.folder.summary, encoding: .utf8) == "2回目")
}
