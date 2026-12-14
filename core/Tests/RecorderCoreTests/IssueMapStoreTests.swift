import Foundation
import Testing
@testable import RecorderCore

private let start = Date(timeIntervalSince1970: 1_794_234_600) // 2026-11-09 23:30 JST
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
private let mic = TrackSource.mic(deviceUID: "uid", deviceName: "Mic", channel: 1, deviceChannels: 2)

private final class TrashRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var moved: [URL] { lock.withLock { urls.map(\.standardizedFileURL) } }
    func move(_ url: URL) { lock.withLock { urls.append(url) } }
}

/// Fails one coming write into the export folder, as a full disk would.
private final class WriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: (suffix: String, skip: Int)?
    /// Fails the write after `skip` more writes to a file whose name ends with `suffix`.
    func arm(_ suffix: String, skip: Int = 0) { lock.withLock { armed = (suffix, skip) } }
    func fails(_ url: URL) -> Bool {
        lock.withLock {
            guard let current = armed, url.lastPathComponent.hasSuffix(current.suffix) else { return false }
            if current.skip > 0 { armed = (current.suffix, current.skip - 1); return false }
            armed = nil
            return true
        }
    }
}

/// A session folder and an export folder, both removed when the test ends.
private struct Fixture {
    let root: URL, destination: URL, trash = TrashRecorder(), failure = WriteFailure()
    let store: SessionStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for url in [root, destination] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let trash = self.trash, failure = self.failure
        store = SessionStore(root: root, now: { start }, timeZone: { tokyo },
                             atomicWrite: { data, url in
                                 if failure.fails(url) { throw CocoaError(.fileWriteOutOfSpace) }
                                 try data.write(to: url, options: .atomic)
                             },
                             moveToTrash: { trash.move($0) })
    }

    func remove() { for url in [root, destination] { try? FileManager.default.removeItem(at: url) } }

    func summarized(company: String = "Acme", map: Bool = true) async throws -> SessionRef {
        let (ref, lease) = try await store.create(.init(company: company, remote: .allSystemAudio), mic: mic,
                                                  remote: .allSystemAudio, app: AppInfo(version: "0.1", build: "1", os: "test"))
        lease.release()
        try await store.update(ref) { $0.capture = .finished(endedAt: start, reason: .user) }
        try await store.saveTranscription(ref, SegmentsFile(
            schemaVersion: 1, createdAt: start,
            transcriber: .init(engine: "fake", engineVersion: nil, model: "test", language: "ja", chunking: "none"),
            tracks: .init(remote: .transcribed), segments: []))
        try await store.saveSummary(ref, markdown: "## 概要\n延期した")
        if map { try await store.saveIssueMap(ref, IssueGraph.parse(issueGraphFixture())) }
        return ref
    }

    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() }
    func text(_ name: String) throws -> String { try String(contentsOf: destination.appendingPathComponent(name), encoding: .utf8) }
    func data(_ name: String) throws -> Data { try Data(contentsOf: destination.appendingPathComponent(name)) }
}

@Test func aNewSummaryTakesTheMapOfTheOldOneAway() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    #expect(try IssueGraph.parse(Data(contentsOf: ref.folder.issueMap)) == IssueGraph.parse(issueGraphFixture()))
    try await fixture.store.saveSummary(ref, markdown: "## 概要\n作り直した")
    #expect(!FileManager.default.fileExists(atPath: ref.folder.issueMap.path))
}

@Test func theExportWritesTheMapBesideTheNoteAndTheNoteEmbedsIt() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let exported = try await fixture.store.exportNote(ref, to: fixture.destination)
    let stem = ref.folder.url.lastPathComponent
    #expect(try fixture.files() == [stem + ".canvas", stem + ".md"])
    #expect(try fixture.data(stem + ".canvas") == IssueCanvas.render(IssueGraph.parse(issueGraphFixture())))
    let note = try fixture.text(stem + ".md")
    #expect(note.contains("## 要約\n\n### 概要\n延期した\n\n## 論点マップ\n\n![[\(stem).canvas]]\n\n## 書き起こし"))
    #expect(exported.canvas?.path == fixture.destination.appendingPathComponent(stem + ".canvas").path)
    #expect(try await fixture.store.exportedCanvas(of: ref)?.lastPathComponent == stem + ".canvas")
}

@Test func aSummaryWithoutAMapExportsANoteWithoutOne() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized(map: false)
    try await fixture.store.exportNote(ref, to: fixture.destination)
    let stem = ref.folder.url.lastPathComponent
    #expect(try fixture.files() == [stem + ".md"])
    #expect(try !fixture.text(stem + ".md").contains("論点マップ"))
    #expect(try await fixture.store.exportedCanvas(of: ref) == nil)
}

@Test func aMapThatNoLongerReadsLeavesTheExportWithoutACanvas() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    try Data(#"{"nodes":"#.utf8).write(to: ref.folder.issueMap)
    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(try fixture.files() == [ref.folder.url.lastPathComponent + ".md"])
}

@Test func anotherExportReplacesTheCanvasItWroteAndTrashesItOnceTheMapIsGone() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let stem = ref.folder.url.lastPathComponent
    try await fixture.store.exportNote(ref, to: fixture.destination)

    let smaller = try IssueGraph.parse(Data(#"{"nodes":[{"id":"t1","kind":"topic","text":"告知"},{"id":"q1","kind":"open","topic":"t1","text":"事前に告知するか"}],"edges":[]}"#.utf8))
    try await fixture.store.saveSummary(ref, markdown: "## 概要\n二回目")
    try await fixture.store.saveIssueMap(ref, smaller)
    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(try fixture.files() == [stem + ".canvas", stem + ".md"])
    #expect(try fixture.data(stem + ".canvas") == IssueCanvas.render(smaller))

    try await fixture.store.saveSummary(ref, markdown: "## 概要\n三回目")
    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(fixture.trash.moved == [fixture.destination.appendingPathComponent(stem + ".canvas").standardizedFileURL])
    #expect(try !fixture.text(stem + ".md").contains("論点マップ"))
    #expect(try await fixture.store.meta(of: ref).export?.canvas == nil)
}

@Test func aCanvasEditedInObsidianIsNeverReplacedAndACopyGetsItsOwnPair() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let stem = ref.folder.url.lastPathComponent
    let first = try await fixture.store.exportNote(ref, to: fixture.destination)
    let canvas = fixture.destination.appendingPathComponent(stem + ".canvas")
    let edited = try fixture.data(stem + ".canvas") + Data(" ".utf8)
    try edited.write(to: canvas)
    let note = try fixture.data(stem + ".md")

    await #expect(throws: SessionExportError.noteChanged(path: canvas.path)) {
        try await fixture.store.exportNote(ref, to: fixture.destination)
    }
    #expect(try fixture.data(stem + ".canvas") == edited)
    #expect(try fixture.data(stem + ".md") == note)
    #expect(try await fixture.store.meta(of: ref).export == first)

    let copy = try await fixture.store.exportNote(ref, to: fixture.destination, asCopy: true)
    #expect(copy.path == fixture.destination.appendingPathComponent(stem + "-2.md").path)
    #expect(try fixture.text(stem + "-2.md").contains("![[\(stem)-2.canvas]]"))
    #expect(try fixture.files() == [stem + "-2.canvas", stem + "-2.md", stem + ".canvas", stem + ".md"])
    #expect(try fixture.data(stem + ".canvas") == edited)
}

/// A canvas of the note's name that this app did not write, with no note beside it.
@Test func aNameIsTakenOnlyWhenTheNoteAndItsCanvasAreBothFree() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let stem = ref.folder.url.lastPathComponent
    try Data("利用者のキャンバス".utf8).write(to: fixture.destination.appendingPathComponent(stem + ".canvas"))
    let exported = try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(exported.path == fixture.destination.appendingPathComponent(stem + "-2.md").path)
    #expect(try fixture.text(stem + "-2.md").contains("![[\(stem)-2.canvas]]"))
    #expect(try fixture.text(stem + ".canvas") == "利用者のキャンバス")
    #expect(try fixture.files() == [stem + "-2.canvas", stem + "-2.md", stem + ".canvas"])
}

@Test func aNoteNameAWikilinkCannotReachStillEmbedsItsMap() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized(company: "定例 #12")
    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(try fixture.files() == ["2026-11-09_2330_定例_#12.md", "2026-11-09_2330_定例_-12.canvas"].sorted())
    #expect(try fixture.text("2026-11-09_2330_定例_#12.md").contains("![[2026-11-09_2330_定例_-12.canvas]]"))
}

@Test func deletingTheRecordingMovesTheCanvasItShowedWithTheNote() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let note = URL(fileURLWithPath: try await fixture.store.exportNote(ref, to: fixture.destination).path)
    let canvas = try #require(try await fixture.store.exportedCanvas(of: ref))

    // The sheet showed the note alone: the canvas was written after it opened
    await #expect(throws: SessionTrashError.noteChanged) {
        try await fixture.store.trash(ref, confirmedNote: note, confirmedCanvas: nil)
    }
    #expect(fixture.trash.moved.isEmpty)

    try await fixture.store.trash(ref, confirmedNote: note, confirmedCanvas: canvas)
    #expect(fixture.trash.moved == [canvas, note, ref.folder.url].map(\.standardizedFileURL))
}

@Test func aCanvasEditedAfterTheMapIsGoneStaysAndTheNoteNoLongerEmbedsIt() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let stem = ref.folder.url.lastPathComponent
    try await fixture.store.exportNote(ref, to: fixture.destination)
    let edited = try fixture.data(stem + ".canvas") + Data(" ".utf8)
    try edited.write(to: fixture.destination.appendingPathComponent(stem + ".canvas"))

    try await fixture.store.saveSummary(ref, markdown: "## 概要\n二回目")
    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(fixture.trash.moved.isEmpty)
    #expect(try fixture.data(stem + ".canvas") == edited)
    #expect(try !fixture.text(stem + ".md").contains("論点マップ"))
}

/// The canvas is written before the note. When the note then fails, the canvas holds this app's bytes, which are no
/// one's edit, so the next export goes through.
@Test func aNoteThatFailedAfterItsCanvasDoesNotBlockTheNextExport() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    let stem = ref.folder.url.lastPathComponent
    try await fixture.store.exportNote(ref, to: fixture.destination)
    let smaller = try IssueGraph.parse(Data(#"{"nodes":[{"id":"t1","kind":"topic","text":"告知"},{"id":"q1","kind":"open","topic":"t1","text":"事前に告知するか"}]}"#.utf8))
    try await fixture.store.saveSummary(ref, markdown: "## 概要\n二回目")
    try await fixture.store.saveIssueMap(ref, smaller)

    fixture.failure.arm(stem + ".md")
    await #expect(throws: CocoaError.self) { try await fixture.store.exportNote(ref, to: fixture.destination) }
    #expect(try fixture.data(stem + ".canvas") == IssueCanvas.render(smaller))

    try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(try fixture.text(stem + ".md").contains("二回目"))
    #expect(try fixture.files() == [stem + ".canvas", stem + ".md"])
}

@Test func aNewNoteThatFailsTakesItsCanvasBackOut() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized()
    // The canvas is staged first, then the note
    fixture.failure.arm(".tmp", skip: 1)
    await #expect(throws: CocoaError.self) { try await fixture.store.exportNote(ref, to: fixture.destination) }
    #expect(try fixture.files().isEmpty)
}

@Test func aNoteWithoutAMapStillLeavesAnotherWritersCanvasAlone() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ref = try await fixture.summarized(map: false)
    let stem = ref.folder.url.lastPathComponent
    try Data("利用者のキャンバス".utf8).write(to: fixture.destination.appendingPathComponent(stem + ".canvas"))
    let exported = try await fixture.store.exportNote(ref, to: fixture.destination)
    #expect(exported.path == fixture.destination.appendingPathComponent(stem + "-2.md").path)
}

/// 定例 #12 and 定例 -12 at the same minute: the first one's canvas name is the second one's own.
@Test func aCanvasNameTwoNotesShareStaysWithTheNoteNamedAsItIs() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let hash = try await fixture.summarized(company: "定例 #12")
    let dash = try await fixture.summarized(company: "定例 -12")
    let shared = "2026-11-09_2330_定例_-12.canvas"

    // The note named as the canvas came first: the other one takes the next name
    try await fixture.store.exportNote(dash, to: fixture.destination)
    try await fixture.store.exportNote(hash, to: fixture.destination)
    #expect(try fixture.files() == ["2026-11-09_2330_定例_#12-2.md", "2026-11-09_2330_定例_-12-2.canvas",
                                    "2026-11-09_2330_定例_-12.md", shared].sorted())

    // The other way round, after the canvas was deleted in Obsidian and the note named as it took the name
    let other = try Fixture(); defer { other.remove() }
    let first = try await other.summarized(company: "定例 #12")
    let second = try await other.summarized(company: "定例 -12")
    let note = URL(fileURLWithPath: try await other.store.exportNote(first, to: other.destination).path)
    try FileManager.default.removeItem(at: other.destination.appendingPathComponent(shared))
    try await other.store.exportNote(second, to: other.destination)
    let owned = try other.data(shared)

    #expect(try await other.store.exportedCanvas(of: first) == nil)
    try await other.store.exportNote(first, to: other.destination)
    #expect(try other.data(shared) == owned)
    #expect(try !other.text("2026-11-09_2330_定例_#12.md").contains("論点マップ"))
    try await other.store.trash(first, confirmedNote: note, confirmedCanvas: nil)
    #expect(other.trash.moved == [note, first.folder.url].map(\.standardizedFileURL))
}
