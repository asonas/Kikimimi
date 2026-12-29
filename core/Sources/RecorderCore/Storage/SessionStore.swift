import CryptoKit
import Foundation

// MARK: - Folder naming (pure)

public enum FolderNamer {
    /// "2026-11-09_1500_Acme". Local time in `timeZone`.
    /// Sanitizing rules for the company part (all pure, all tested):
    ///  - NFC-normalize; replace `/ \ : * ? " < > |` and control chars with "-"; collapse whitespace runs to "_"
    ///  - trim leading/trailing "-", "_", "."  (no hidden or ".." names)
    ///  - Japanese and other non-ASCII letters are kept as is (APFS handles Unicode)
    ///  - truncate to 40 *characters* (grapheme clusters), never mid-cluster
    ///  - empty after sanitizing => "untitled"
    /// Collision: if `taken` contains the name, append "-2", "-3", ... (compare case-insensitively: APFS default).
    static func name(company: String, startedAt: Date, timeZone: TimeZone, taken: Set<String>) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var companyPart = ""
        var inWhitespace = false
        for character in company.precomposedStringWithCanonicalMapping {
            // Cc controls are forbidden; format scalars such as emoji ZWJ must survive.
            if character.unicodeScalars.contains(where: { forbidden.contains($0) || $0.properties.generalCategory == .control }) {
                companyPart.append("-"); inWhitespace = false
            } else if character.isWhitespace {
                if !inWhitespace { companyPart.append("_") }
                inWhitespace = true
            } else {
                companyPart.append(character); inWhitespace = false
            }
        }
        let edges = CharacterSet(charactersIn: "-_.")
        companyPart = String(companyPart.trimmingCharacters(in: edges).prefix(40))
            .trimmingCharacters(in: edges)
        if companyPart.isEmpty { companyPart = "untitled" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        let base = formatter.string(from: startedAt) + "_" + companyPart
        let occupied = Set(taken.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        var candidate = base
        var suffix = 2
        while occupied.contains(candidate.lowercased()) {
            candidate = base + "-\(suffix)"; suffix += 1
        }
        return candidate
    }

    /// 2026-12-05-07-25: the name of a recording started without one, from the minute it started.
    public static func untitled(startedAt: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HH-mm"
        return formatter.string(from: startedAt)
    }
}

// MARK: - What a folder is, derived from what is in it (never stored)

/// Exclusive advisory lock (flock) on `SessionFolder.lock`, held by the capturing process from `create` until the session
/// is finalized or the process dies. The kernel releases it on process death, so "lock acquirable" means exactly "nobody is
/// capturing this folder". This replaces any reliance on single-instance enforcement for crash detection: a second app
/// instance, an Xcode Debug run next to an installed copy, or a recovery pass can never finalize a live interview.
public final class CaptureLease: @unchecked Sendable {
    private let mutex = NSLock()
    private var fd: Int32
    private init(fd: Int32) { self.fd = fd }

    /// Creates the file if needed and takes LOCK_EX|LOCK_NB. nil if another descriptor (any process) holds it.
    public static func acquire(_ url: URL) -> CaptureLease? {
        let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return CaptureLease(fd: fd)
    }
    /// True iff some descriptor holds the lock right now (including this process).
    public static func isHeld(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }
    public func release() {
        mutex.lock(); defer { mutex.unlock() }
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN); close(fd); fd = -1
    }
    deinit { release() }
}

public enum SessionState: Sendable, Equatable {
    /// A process holds the capture lease: capture is live (possibly in another app instance). Never touched by recovery.
    case capturing
    /// Capture finished or crashed; spool files still exist or the m4a is missing. `finalize` fixes it.
    case needsFinalize
    /// Final audio present, no valid segments.json.
    case readyToTranscribe
    /// Valid segments.json for a supported schema (transcript.md is re-renderable from it).
    case transcribed
    /// Not ours to touch: unreadable meta, newer schema, or nothing recoverable.
    case unusable(String)
}

/// Observable facts about a folder, collected by `SessionStore` (the only code that touches the filesystem),
/// then classified by a pure function. This is what makes recovery and re-transcription testable without IO.
struct FolderInventory: Sendable, Equatable {
    var meta: Result<SessionMeta, InventoryProblem>
    var lockHeld: Bool                 // CaptureLease.isHeld(folder.lock)
    var spoolExists: PerTrack<Bool>
    var finalAudioExists: PerTrack<Bool>
    var segmentsDecodes: Bool          // exists and decodes at a supported schemaVersion
}
enum InventoryProblem: Error, Sendable, Equatable { case missing, undecodable(String), newerSchema(Int) }

enum SessionClassifier {
    /// Rules, in order:
    ///  1. meta unreadable/newer-schema                              -> .unusable
    ///  2. lockHeld                                                  -> .capturing   (live, whoever owns it)
    ///  3. meta.capture == .inProgress, or any spool exists, or a final audio that meta knows nothing of -> .needsFinalize
    ///     (lock is free, so whatever was capturing is dead: interrupted, or stopped with the encode deferred)
    ///  4. no final audio for any track                              -> .unusable("no audio")
    ///  5. segmentsDecodes                                           -> .transcribed
    ///  6. otherwise                                                 -> .readyToTranscribe
    ///     A track with firstSample but no file at all is not: the app died as the track was starting, and nothing can
    ///     bring its audio back. It must not keep the other track from being opened.
    /// "both spool and m4a exist" is .needsFinalize: the spool is deleted only after the m4a was renamed into place,
    /// so a surviving spool means the previous finalize did not finish; re-running it is idempotent.
    static func classify(_ inventory: FolderInventory) -> SessionState {
        let meta: SessionMeta
        switch inventory.meta {
        case .success(let value):
            guard value.schemaVersion <= SessionMeta.currentSchemaVersion else {
                return .unusable("newer schema: \(value.schemaVersion)")
            }
            meta = value
        case .failure(let problem): return .unusable(String(describing: problem))
        }
        if inventory.lockHeld { return .capturing }
        if meta.capture == .inProgress
            || inventory.spoolExists.present.contains(where: { $0.1 })
            || meta.tracks.present.contains(where: {
                $0.1.audio == nil && inventory.finalAudioExists[$0.0] == true
            }) {
            return .needsFinalize
        }
        guard inventory.finalAudioExists.present.contains(where: { $0.1 }) else { return .unusable("no audio") }
        return inventory.segmentsDecodes ? .transcribed : .readyToTranscribe
    }
}

public struct SessionListing: Sendable, Equatable, Identifiable {
    public var ref: SessionRef
    public var id: UUID { ref.id }
    public var company: String?
    public var title: String?
    public var displayName: String { [company, title].compactMap { $0 }.joined(separator: " / ") }
    public var startedAt: Date
    public var durationSeconds: Double?     // SessionTimeline.duration, nil until finalized
    public var state: SessionState
    public var hasSummary: Bool = false
    public var hasChat: Bool = false
    public var occurrence: Agenda.Occurrence?
    public var endedAt: Date?
    public var recovered = false
    public var inputStopped = false

    /// The lease has been acquired and capture has started, even if a full listing is still in flight.
    public static func recording(_ ref: SessionRef, startedAt: Date, title: String) -> Self {
        Self(ref: ref, title: title.isEmpty ? FolderNamer.untitled(startedAt: startedAt, timeZone: .current) : title,
             startedAt: startedAt, state: .capturing)
    }
}

/// The summary of an earlier recording of the same calendar event, as it is sent: cut to `SessionStore.earlierSummaryLimit`.
public struct EarlierSummary: Sendable, Equatable {
    public let meeting: EarlierMeeting
    public let text: String
    public init(meeting: EarlierMeeting, text: String) { self.meeting = meeting; self.text = text }
}

public enum TranscriptEditError: Error, Sendable, Equatable {
    /// The line to edit is not in the transcript any more. Nothing was saved.
    case lineChanged
    /// The edit is saved, but transcript.md still has the text from before it.
    case markdownNotUpdated
}

/// What `applyRules` does with a transcript.md that is not what the recording's current copy renders: edited by hand,
/// or left behind by a failed write (the two cannot be told apart).
public enum HandEditedTranscript: Sendable, Equatable {
    /// Write nothing, replacements.json included. A new copy alone would make transcript.md read as behind it, and the
    /// next `materials(of:)` would move the hand-edited file to transcript.prev.md after all. For an approval in chat.
    case skip
    /// Keep it as transcript.prev.md, then write, as an edit does (ADR-0004). For the user's 反映.
    case keepAsPrevious
}

public enum RulesOutcome: Sendable, Equatable { case applied, unchanged, skippedHandEdited }

// MARK: - SessionStore

/// Single owner of everything in a session folder except the audio files:
/// meta.json, segments.json, transcript.md (+ transcript.prev.md), folder creation, listing.
/// All writes are atomic (temp file in the same directory + rename). All reads validate at this boundary and
/// return domain types; no JSON or file URL leaks out except through `SessionFolder`.
public actor SessionStore {
    private let now: @Sendable () -> Date
    private let timeZone: @Sendable () -> TimeZone
    private let atomicWrite: @Sendable (Data, URL) throws -> Void
    private let moveToTrash: @Sendable (URL) throws -> Void
    public let root: URL
    public init(root: URL, now: @escaping @Sendable () -> Date = { Date() }, timeZone: @escaping @Sendable () -> TimeZone = { .current }) {
        self.init(root: root, now: now, timeZone: timeZone, atomicWrite: { try $0.write(to: $1, options: .atomic) })
    }

    init(root: URL, now: @escaping @Sendable () -> Date = { Date() }, timeZone: @escaping @Sendable () -> TimeZone = { .current },
         atomicWrite: @escaping @Sendable (Data, URL) throws -> Void,
         moveToTrash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.root = root; self.now = now; self.timeZone = timeZone
        self.atomicWrite = atomicWrite; self.moveToTrash = moveToTrash
    }

    // Directory enumeration can resolve symlinks in the recordings root. Use the same
    // URL as create so a refresh cannot change the SessionRef used by capture and notes.
    private func sessionFolder(named name: String) -> SessionFolder {
        SessionFolder(url: root.appendingPathComponent(name, isDirectory: true))
    }

    /// Allocates the folder (FolderNamer + collision handling), writes the initial meta.json
    /// (`capture: .inProgress`, tracks[*].source set, no audio) atomically. Idempotency: the folder name is
    /// reserved with `createDirectory(withIntermediateDirectories: false)`; on EEXIST pick the next suffix.
    /// Takes the CaptureLease BEFORE writing meta.json (so a folder never looks dead while it is being set up) and returns it;
    /// the caller keeps it until the session is finalized, then calls `release()`.
    public func create(_ draft: SessionDraft, mic: TrackSource, remote: TrackSource, app: AppInfo) throws -> (ref: SessionRef, lease: CaptureLease) {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let startedAt = Date(timeIntervalSince1970: floor(now().timeIntervalSince1970))
        let zone = timeZone()
        var taken = Set(try manager.contentsOfDirectory(atPath: root.path))
        var draft = draft
        if draft.company == nil, (draft.title ?? "").isEmpty {
            draft.title = FolderNamer.untitled(startedAt: startedAt, timeZone: zone)
        }
        while true {
            let name = FolderNamer.name(company: draft.company ?? draft.title ?? "", startedAt: startedAt, timeZone: zone, taken: taken)
            let folder = sessionFolder(named: name)
            // FileManager accepts an existing directory; mkdir reserves the name exclusively.
            guard mkdir(folder.url.path, 0o755) == 0 else {
                if errno == EEXIST {
                    taken.formUnion(try manager.contentsOfDirectory(atPath: root.path))
                    taken.insert(name)
                    continue
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            do {
                guard let lease = CaptureLease.acquire(folder.lock) else { throw CocoaError(.fileWriteUnknown) }
                let meta = SessionMeta(id: UUID(), company: draft.company, title: draft.title,
                                       timeZone: zone.identifier, startedAt: startedAt, app: app,
                                       tracks: .init(me: .init(source: mic), remote: .init(source: remote)), event: draft.event)
                try writeMeta(meta, to: folder)
                return (SessionRef(id: meta.id, folder: folder), lease)
            } catch {
                try? manager.removeItem(at: folder.url)
                throw error
            }
        }
    }

    public func meta(of ref: SessionRef) throws -> SessionMeta {
        try decoder().decode(SessionMeta.self, from: Data(contentsOf: ref.folder.meta))
    }

    public func appendNote(_ ref: SessionRef, _ note: SessionNote) throws {
        try appendLine(JSONEncoder().encode(note), to: ref.folder.notes)
    }

    /// A write can fail during synchronization even after the complete line reached the file.
    public func retryNote(_ ref: SessionRef, _ note: SessionNote) throws {
        guard try !notes(of: ref).contains(where: { $0.id == note.id }) else { return }
        try appendNote(ref, note)
    }

    /// Written while the capture lease is held, like `appendNote`. One object per line: `LiveLine`'s keys plus
    /// `transcriber`. Lines from before the model was recorded have none; they came from Whisper large-v3-turbo.
    public func appendLiveLine(_ ref: SessionRef, _ line: LiveLine, transcriber: TranscriberIdentity) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try appendLine(encoder.encode(SavedLiveLine(line: line, transcriber: transcriber)), to: ref.folder.live)
    }

    private struct SavedLiveLine: Encodable {
        let line: LiveLine
        let transcriber: TranscriberIdentity
        private enum CodingKeys: String, CodingKey { case transcriber }
        func encode(to encoder: any Encoder) throws {
            try line.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(transcriber, forKey: .transcriber)
        }
    }

    /// The lines of live.jsonl in the order they were first written; a later line with the same id replaces the earlier
    /// one, except that a line not edited by hand never replaces an edited one: an edit and a rewrite of the same line
    /// may be written in either order. A line that does not decode is skipped, as in edits.jsonl.
    func liveLines(of ref: SessionRef) throws -> [LiveLine] {
        guard FileManager.default.fileExists(atPath: ref.folder.live.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var lines: [LiveLine] = []
        for data in try Data(contentsOf: ref.folder.live).split(separator: 10) {
            guard let line = try? decoder.decode(LiveLine.self, from: Data(data)) else { continue }
            if let index = lines.firstIndex(where: { $0.id == line.id }) {
                if line.edit != nil || lines[index].edit == nil { lines[index] = line }
            } else {
                lines.append(line)
            }
        }
        return lines
    }

    /// Seconds the live and the after-recording transcriptions may time the same cut apart. A guess, not measured.
    static let liveEditSlack = 1.0

    /// Lines edited by hand while recording become edits of `file`, once: an edit whose id is in edits.jsonl, reverted
    /// or not, is not added again. An edit holds the segments of its speaker whose midpoint is in its range, so editing
    /// it again after the recording replaces it (ADR-0004); once a new transcription drops them, it locks by range.
    /// A line waits for a later transcription while a shown segment of its speaker runs across either of its ends, by more
    /// than `liveEditSlack` on both sides of that end: as an edit it would either hide the rest of that segment or repeat
    /// its own words beside it. Returns the edits appended after `existing`.
    private func importLiveEdits(_ ref: SessionRef, meta: SessionMeta, into file: SegmentsFile,
                                 existing: [TranscriptEdit]) throws -> [TranscriptEdit] {
        let edited = try liveLines(of: ref).filter { $0.edit != nil }
        guard !edited.isEmpty else { return [] }
        let known = Set(existing.map(\.id)), hint = ReadingHint(file.hint)
        // A segment belongs to one edit at most: edits sharing a segment replace each other
        var claimed = Set(TranscriptEdits.active(existing).flatMap(\.replacement.segmentIDs))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var added: [TranscriptEdit] = []
        for line in edited {
            guard let id = line.edit, !known.contains(id) else { continue }
            let start = line.timelineSeconds(in: meta), end = start + (line.end - line.start)
            guard !file.segments.contains(where: { segment in
                segment.speaker == line.track && !ReadingPolicy.standard.excludes(segment, hint: hint) && [start, end].contains {
                    segment.start < $0 - Self.liveEditSlack && $0 + Self.liveEditSlack < segment.end
                }
            }) else { continue }
            let covered = file.segments.filter {
                let middle = ($0.start + $0.end) / 2
                return $0.speaker == line.track && start <= middle && middle < end && !claimed.contains($0.id)
            }.map(\.id)
            claimed.formUnion(covered)
            let edit = TranscriptEdit(id: id, at: now(), replace: .init(
                speaker: line.track, start: start, end: end, text: line.text, segmentIDs: covered))
            try appendLine(encoder.encode(edit), to: ref.folder.edits)
            added.append(edit)
        }
        return added
    }

    /// Like `appendLiveLine`, writable while the capture lease is held.
    public func saveLiveSummary(_ ref: SessionRef, markdown: String) throws {
        try atomicWrite(Data(markdown.utf8), ref.folder.liveSummary)
    }

    private func appendLine(_ line: Data, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            let last = try handle.read(upToCount: 1)
            try handle.seekToEnd()
            if last != Data([10]) { try handle.write(contentsOf: Data([10])) }
        }
        try handle.write(contentsOf: line + Data([10]))
        try handle.synchronize()
    }

    public func notes(of ref: SessionRef) throws -> [SessionNote] {
        guard FileManager.default.fileExists(atPath: ref.folder.notes.path) else { return [] }
        return try Data(contentsOf: ref.folder.notes).split(separator: 10).compactMap {
            try? JSONDecoder().decode(SessionNote.self, from: Data($0))
        }
    }

    private struct ReferencesFile: Codable {
        var schemaVersion = 1
        let references: [ReferenceRecord]
    }

    public func saveReferences(_ ref: SessionRef, _ refs: [ReferenceRecord]) throws {
        _ = try writableMeta(ref)
        try atomicWrite(JSONEncoder().encode(ReferencesFile(references: refs)), ref.folder.references)
    }

    public func references(of ref: SessionRef) throws -> [ReferenceRecord] {
        guard FileManager.default.fileExists(atPath: ref.folder.references.path) else { return [] }
        let file = try JSONDecoder().decode(ReferencesFile.self, from: Data(contentsOf: ref.folder.references))
        guard file.schemaVersion == 1 else { throw CocoaError(.fileReadCorruptFile) }
        return file.references
    }

    /// Read-modify-write of meta.json inside the actor => no lost updates between the controller, finalize and recovery.
    /// Refuses to write a file whose schemaVersion is newer than the app supports.
    @discardableResult
    public func update(_ ref: SessionRef, _ mutate: @Sendable (inout SessionMeta) -> Void) throws -> SessionMeta {
        var value = try meta(of: ref)
        mutate(&value)
        try writeMeta(value, to: ref.folder)
        return value
    }

    public func list() throws -> [SessionListing] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return [] }
        let folders = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        var listings: [SessionListing] = []
        for url in folders {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let folder = sessionFolder(named: url.lastPathComponent)
            guard let value = try? decoder().decode(SessionMeta.self, from: Data(contentsOf: folder.meta)) else { continue }
            let ref = SessionRef(id: value.id, folder: folder)
            let hasAudio = value.tracks.present.contains { $0.1.audio != nil }
            var listing = SessionListing(ref: ref, company: value.company, title: value.title,
                                         startedAt: value.startedAt,
                                         durationSeconds: hasAudio ? SessionTimeline.duration(of: value) : nil,
                                         state: classify(ref, meta: .success(value)),
                                         hasSummary: manager.fileExists(atPath: folder.summary.path),
                                         hasChat: manager.fileExists(atPath: folder.chat.path),
                                         occurrence: value.event.flatMap { Agenda.Occurrence($0.eventIdentifier, start: $0.start) },
                                         inputStopped: value.tracks.present.contains { $0.1.failure != nil })
            if case let .finished(end, reason) = value.capture {
                listing.endedAt = end
                listing.recovered = reason == .recovered
            }
            listings.append(listing)
        }
        return listings.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt > $1.startedAt }
            return $0.ref.folder.url.path < $1.ref.folder.url.path
        }
    }

    /// Most characters of an earlier summary that are sent, the note that it was cut included.
    static let earlierSummaryLimit = 6_000

    /// The summary of the latest earlier recording of the same calendar event, or nil. Matches on the external
    /// identifier (the same for every occurrence of a recurring event), or on the event identifier when the event
    /// has no external one, and always within the same calendar: EventKit allows one external identifier in several
    /// calendars. A recording without a usable identifier never matches, so another meeting's summary is never chosen.
    /// A summary that cannot be read counts as absent, and the next earlier recording is tried.
    public func earlierSummary(of ref: SessionRef) throws -> EarlierSummary? {
        let current = try meta(of: ref)
        guard let event = current.event else { return nil }
        func usable(_ identifier: String?) -> String? {
            guard let identifier, !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return identifier
        }
        let identifiers: [KeyPath<SessionEvent, String?>] = [\.externalIdentifier, \.eventIdentifier]
        guard let (identifier, value) = identifiers.lazy.compactMap({ path in usable(event[keyPath: path]).map { (path, $0) } }).first
        else { return nil }
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return nil }
        let candidates = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .compactMap { url -> (SessionMeta, SessionFolder)? in
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
                let folder = SessionFolder(url: url)
                guard let other = try? decoder().decode(SessionMeta.self, from: Data(contentsOf: folder.meta)),
                      other.id != current.id, other.startedAt < current.startedAt,
                      other.event?.calendarTitle == event.calendarTitle,
                      other.event.flatMap({ usable($0[keyPath: identifier]) }) == value else { return nil }
                return (other, folder)
            }
            .sorted { $0.0.startedAt > $1.0.startedAt }
        for (other, folder) in candidates {
            guard let text = try? String(contentsOf: folder.summary, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let note = "\n(長いため、ここから先は省略しました)"
            let sent = text.count > Self.earlierSummaryLimit ? String(text.prefix(Self.earlierSummaryLimit - note.count)) + note : text
            return EarlierSummary(meeting: EarlierMeeting(id: other.id, startedAt: other.startedAt, title: other.title ?? other.event?.title),
                                  text: sent)
        }
        return nil
    }

    public func state(of ref: SessionRef) throws -> SessionState {
        let result: Result<SessionMeta, InventoryProblem>
        do { result = .success(try meta(of: ref)) }
        catch SessionMetaError.newerThanSupported(let found, _) { result = .failure(.newerSchema(found)) }
        catch {
            result = .failure(FileManager.default.fileExists(atPath: ref.folder.meta.path)
                ? .undecodable(String(describing: error)) : .missing)
        }
        return classify(ref, meta: result)
    }

    private func classify(_ ref: SessionRef, meta result: Result<SessionMeta, InventoryProblem>) -> SessionState {
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
        return SessionClassifier.classify(.init(
            meta: result, lockHeld: CaptureLease.isHeld(ref.folder.lock),
            spoolExists: .init(me: exists(ref.folder.spool(.me)), remote: exists(ref.folder.spool(.remote))),
            finalAudioExists: .init(me: exists(ref.folder.audio(.me)), remote: exists(ref.folder.audio(.remote))),
            segmentsDecodes: (try? segments(of: ref)) != nil))
    }

    public func segments(of ref: SessionRef) throws -> SegmentsFile? {
        guard FileManager.default.fileExists(atPath: ref.folder.segments.path) else { return nil }
        let file = try decoder().decode(SegmentsFile.self, from: Data(contentsOf: ref.folder.segments))
        guard file.schemaVersion <= SegmentsFile.currentSchemaVersion else { throw CocoaError(.fileReadCorruptFile) }
        return file
    }

    /// Read-only presentation of segments and the overlay using the same filtering/coalescing policy as Markdown.
    /// Unlike Markdown, a line that an edit emptied is included, with empty text, so that it can be restored.
    /// nil means no segments file; malformed or unsupported files throw. Never parses or rewrites Markdown.
    public func transcriptLines(of ref: SessionRef) throws -> [TranscriptLine]? {
        guard let file = try segments(of: ref) else { return nil }
        return TranscriptReader.lines(from: file, overlay: try overlay(of: ref), includeHidden: true)
    }

    /// The one place the overlay is read, from the folder each time: `appendEdit` renders with the overlay from before
    /// the append and then with the one after it, so callers must not hold on to one.
    /// A line of edits.jsonl that does not decode is skipped: a crash can cut the last line short, and the edits before
    /// it must survive. A replacements.json that cannot be read, or that a newer app wrote, throws, so nothing that
    /// reads the overlay before writing ever replaces it.
    private func overlay(of ref: SessionRef) throws -> TranscriptOverlay {
        var edits: [TranscriptEdit] = []
        if FileManager.default.fileExists(atPath: ref.folder.edits.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            edits = try Data(contentsOf: ref.folder.edits).split(separator: 10).compactMap {
                try? decoder.decode(TranscriptEdit.self, from: Data($0))
            }
        }
        var rules = ReplacementRules.none
        if FileManager.default.fileExists(atPath: ref.folder.replacements.path) {
            rules = try ReplacementsFile.decode(Data(contentsOf: ref.folder.replacements))
        }
        return TranscriptOverlay(edits: edits, rules: rules)
    }

    private struct ReplacementsFile: Codable {
        static let currentSchemaVersion = 1
        var schemaVersion = currentSchemaVersion
        let rules: [ReplacementRules.Rule]
        let protected: [String]

        static func encode(_ rules: ReplacementRules) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(ReplacementsFile(rules: rules.rules, protected: rules.protected))
        }

        /// The version is read first, so a newer file whose rules have another shape is still refused as newer.
        static func decode(_ data: Data) throws -> ReplacementRules {
            struct Header: Decodable { let schemaVersion: Int }
            guard try JSONDecoder().decode(Header.self, from: data).schemaVersion == currentSchemaVersion else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let file = try JSONDecoder().decode(ReplacementsFile.self, from: data)
            return ReplacementRules(rules: file.rules, protected: file.protected)
        }
    }

    /// Makes `rules` this recording's copy (ADR-0011) and writes transcript.md with it, in the order of an edit and with
    /// its refusals: not while the capture lease is held, and transcript.md is first compared with what the copy being
    /// replaced renders. Equal rules write nothing. Throws `TranscriptEditError.markdownNotUpdated` when only the last
    /// write failed; the copy is saved, and `repairTranscript` can redo that write.
    public func applyRules(_ ref: SessionRef, _ rules: ReplacementRules,
                           whenHandEdited: HandEditedTranscript) throws -> RulesOutcome {
        let meta = try writableMeta(ref)
        guard let file = try segments(of: ref) else { throw CocoaError(.fileNoSuchFile) }
        let old = try overlay(of: ref)
        guard old.rules != rules else { return .unchanged }
        if let existing = try transcriptUnlikeRender(ref, meta: meta, segments: file, overlay: old) {
            switch whenHandEdited {
            case .skip: return .skippedHandEdited
            case .keepAsPrevious: try atomicWrite(existing, ref.folder.transcriptBackup)
            }
        }
        try atomicWrite(ReplacementsFile.encode(rules), ref.folder.replacements)
        let overlay = TranscriptOverlay(edits: old.edits, rules: rules)
        do { try atomicWrite(Data(TranscriptRenderer.render(meta: meta, segments: file, overlay: overlay).utf8), ref.folder.transcript) }
        catch { throw TranscriptEditError.markdownNotUpdated }
        return .applied
    }

    /// Whether reading this recording with `current` instead of its own copy would change a line. Rules never change a
    /// line the user edited, so a vocabulary that differs only there is not ahead. False before there is a transcript.
    public func vocabularyIsBehind(_ ref: SessionRef, current: ReplacementRules) throws -> Bool {
        guard let file = try segments(of: ref) else { return false }
        let overlay = try overlay(of: ref)
        guard overlay.rules != current else { return false }
        return TranscriptReader.lines(from: file, overlay: overlay)
            != TranscriptReader.lines(from: file, overlay: TranscriptOverlay(edits: overlay.edits, rules: current))
    }

    /// A line that does not decode is skipped, as for edits.jsonl: a crash can cut the last line short, and a newer build may
    /// have written a shape this one cannot read. The exchanges before it must survive.
    public func exchanges(of ref: SessionRef) throws -> [ChatExchange] {
        guard FileManager.default.fileExists(atPath: ref.folder.chat.path) else { return [] }
        let reader = decoder()
        return try Data(contentsOf: ref.folder.chat).split(separator: 10).compactMap {
            try? reader.decode(ChatExchange.self, from: Data($0))
        }
    }

    /// Refused while the capture lease is held. Called only with an answer received to the end: this is the one line a
    /// question ever gets.
    public func appendExchange(_ ref: SessionRef, _ exchange: ChatExchange) throws {
        _ = try writableMeta(ref)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try appendLine(encoder.encode(exchange), to: ref.folder.chat)
    }

    /// Written while the capture lease is held, like `appendNote`: the chat beside a recording runs while it records.
    public func appendLiveChat(_ ref: SessionRef, _ record: LiveChatRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try appendLine(encoder.encode(record), to: ref.folder.liveChat)
    }

    /// A line that does not decode is skipped, as in chat.jsonl.
    public func liveChat(of ref: SessionRef) throws -> [LiveChatRecord] {
        guard FileManager.default.fileExists(atPath: ref.folder.liveChat.path) else { return [] }
        let reader = decoder()
        return try Data(contentsOf: ref.folder.liveChat).split(separator: 10).compactMap {
            try? reader.decode(LiveChatRecord.self, from: Data($0))
        }
    }

    /// Removes the whole chat. Succeeds when there is none.
    public func clearChat(_ ref: SessionRef) throws {
        var meta = try writableMeta(ref)
        guard FileManager.default.fileExists(atPath: ref.folder.chat.path) else { return }
        // Older exports have no input snapshot. Remember the chat before removing it.
        if meta.export != nil, meta.export?.inputDates == nil {
            meta.export?.inputDates = SessionExport.dates(in: ref.folder)
            try writeMeta(meta, to: ref.folder)
        }
        try FileManager.default.removeItem(at: ref.folder.chat)
    }

    /// Replaces `line`, as `transcriptLines` returned it, with `text` and locks it. Empty text hides the line.
    /// Throws `TranscriptEditError.lineChanged` when the transcript no longer has that line, as after a new transcription:
    /// the edit would lock the range of a line the user is not looking at.
    public func saveEdit(_ ref: SessionRef, replacing line: TranscriptLine, text: String) throws {
        _ = try writableMeta(ref)
        guard try transcriptLines(of: ref)?.contains(where: { $0.id == line.id && $0.segmentIDs == line.segmentIDs }) == true else {
            throw TranscriptEditError.lineChanged
        }
        // transcript.md holds one line per utterance
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        try appendEdit(ref, TranscriptEdit(id: UUID(), at: now(), replace: .init(
            speaker: line.speaker, start: line.start, end: line.end, text: text, segmentIDs: line.segmentIDs)))
    }

    public func assignVoice(_ ref: SessionRef, line: TranscriptLine, to voice: Int) throws {
        _ = try writableMeta(ref)
        guard voice >= 0, line.speaker == .remote, !line.voicedSegmentIDs.isEmpty,
              try transcriptLines(of: ref)?.contains(where: {
                  $0.speaker == .remote && $0.id == line.id && $0.segmentIDs == line.segmentIDs
                      && $0.voicedSegmentIDs == line.voicedSegmentIDs && $0.voice == line.voice
              }) == true else { throw TranscriptEditError.lineChanged }
        guard voice != line.voice else { return }
        try appendEdit(ref, TranscriptEdit(id: UUID(), at: now(), voice: .init(segmentIDs: line.voicedSegmentIDs, voice: voice)))
    }

    public func mergeVoice(_ ref: SessionRef, _ voice: Int, into other: Int) throws {
        _ = try writableMeta(ref)
        guard voice >= 0, other >= 0 else { throw TranscriptEditError.lineChanged }
        guard voice != other else { return }
        guard let file = try segments(of: ref) else { throw TranscriptEditError.lineChanged }
        let values = EffectiveVoices.values(file.segments, edits: try overlay(of: ref).edits)
        let ids = file.segments.filter { values[$0.id] == voice }.map(\.id)
        guard !ids.isEmpty else { return }
        guard values.values.contains(other) else { throw TranscriptEditError.lineChanged }
        try appendEdit(ref, TranscriptEdit(id: UUID(), at: now(), voice: .init(segmentIDs: ids, voice: other)))
    }

    public func voices(of ref: SessionRef) throws -> SessionVoices? {
        guard let file = try segments(of: ref), let separation = file.voices else { return nil }
        let edits = try overlay(of: ref).edits
        let values = EffectiveVoices.values(file.segments, edits: edits)
        let reserved = Set(file.segments.compactMap(\.voice) + edits.compactMap { $0.voice?.voice })
        var next = 0
        while reserved.contains(next) { next += 1 }
        let remote = Set(file.segments.filter { $0.speaker == .remote }.map(\.id))
        let last = EffectiveVoices.changes(edits).last { edit in
            edit.voice?.segmentIDs.contains(where: remote.contains) == true
        }
        return SessionVoices(voices: Set(values.values).sorted(), next: next, lastChange: last?.id, failure: separation.failure)
    }

    /// Withdraws an edit, so the line shows the transcription again.
    public func revertEdit(_ ref: SessionRef, _ id: UUID) throws {
        try appendEdit(ref, TranscriptEdit(id: UUID(), at: now(), revert: id))
    }

    private func appendEdit(_ ref: SessionRef, _ edit: TranscriptEdit) throws {
        let meta = try writableMeta(ref)
        guard let file = try segments(of: ref) else { throw CocoaError(.fileNoSuchFile) }
        try keepTranscriptUnlessRendered(ref, meta: meta, segments: file)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try appendLine(encoder.encode(edit), to: ref.folder.edits)
        // From here on the edit is saved. transcript.md is derived from it, and `repairTranscript` can redo this step.
        do { try atomicWrite(Data(TranscriptRenderer.render(meta: meta, segments: file, overlay: try overlay(of: ref)).utf8), ref.folder.transcript) }
        catch { throw TranscriptEditError.markdownNotUpdated }
    }

    /// transcript.md may have been edited by hand, which nothing here can bring back. Before the app replaces one that is
    /// not exactly what the saved segments and edits render to, it goes to transcript.prev.md, as a new transcription
    /// does with the one before it. A transcript.md left behind by a failed write is kept the same way: the two cannot be
    /// told apart, and the hand-edited one is the one that cannot be made again. A file that cannot be read throws.
    private func keepTranscriptUnlessRendered(_ ref: SessionRef, meta: SessionMeta, segments: SegmentsFile) throws {
        if let existing = try transcriptUnlikeRender(ref, meta: meta, segments: segments, overlay: overlay(of: ref)) {
            try atomicWrite(existing, ref.folder.transcriptBackup)
        }
    }

    /// The bytes of transcript.md when they are not what `overlay` renders to; nil when they are, or when there is none.
    private func transcriptUnlikeRender(_ ref: SessionRef, meta: SessionMeta, segments: SegmentsFile,
                                        overlay: TranscriptOverlay) throws -> Data? {
        guard FileManager.default.fileExists(atPath: ref.folder.transcript.path) else { return nil }
        let existing = try Data(contentsOf: ref.folder.transcript)
        return existing == Data(TranscriptRenderer.render(meta: meta, segments: segments, overlay: overlay).utf8) ? nil : existing
    }

    /// Brings a transcript.md that is behind the overlay up to date, keeping the one it replaces as transcript.prev.md.
    public func repairTranscript(_ ref: SessionRef) throws {
        let meta = try writableMeta(ref)
        guard let file = try segments(of: ref) else { throw CocoaError(.fileNoSuchFile) }
        try keepTranscriptUnlessRendered(ref, meta: meta, segments: file)
        try atomicWrite(Data(TranscriptRenderer.render(meta: meta, segments: file, overlay: try overlay(of: ref)).utf8), ref.folder.transcript)
    }

    /// True when the overlay has a file and transcript.md is missing or was written before the newest of them, which
    /// happens when the write of transcript.md after an edit or a new copy of the rules failed. By modification time,
    /// not by content: transcript.md may have been edited by hand.
    public func transcriptIsBehindOverlay(_ ref: SessionRef) -> Bool {
        func modified(_ url: URL) -> Date? { try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        guard let overlay = [ref.folder.edits, ref.folder.replacements].compactMap(modified).max() else { return false }
        guard let transcript = modified(ref.folder.transcript) else { return true }
        return overlay > transcript
    }

    /// Writes `rules`, the copy of the vocabulary taken when the job started, then the lines edited while recording as
    /// edits (ADR-0014), then segments.json, then renders and writes transcript.md (existing transcript.md moves to
    /// transcript.prev.md first).
    /// The order matters: transcript.md is derived, so a crash between the writes leaves a stale-but-valid state
    /// that `rerender` (same function, same inputs) repairs; old segments read with the new rules are valid too.
    /// A copy equal to the folder's is not written again, so a recording transcribed with an empty vocabulary has none.
    public func saveTranscription(_ ref: SessionRef, _ file: SegmentsFile, rules: ReplacementRules = .none) throws {
        let meta = try writableMeta(ref)
        guard file.schemaVersion <= SegmentsFile.currentSchemaVersion else { throw CocoaError(.fileReadCorruptFile) }
        try refuseNewerSegments(ref)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let segments = try encoder.encode(file)
        let current = try overlay(of: ref)
        let previous = FileManager.default.fileExists(atPath: ref.folder.transcript.path)
            ? try Data(contentsOf: ref.folder.transcript) : nil
        try Task.checkCancellation()
        // Once this synchronous commit begins, finish even if capture starts concurrently.
        if rules != current.rules { try atomicWrite(ReplacementsFile.encode(rules), ref.folder.replacements) }
        let imported = try importLiveEdits(ref, meta: meta, into: file, existing: current.edits)
        let overlay = TranscriptOverlay(edits: current.edits + imported, rules: rules)
        let markdown = Data(TranscriptRenderer.render(meta: meta, segments: file, overlay: overlay).utf8)
        try atomicWrite(segments, ref.folder.segments)
        if let previous { try atomicWrite(previous, ref.folder.transcriptBackup) }
        try atomicWrite(markdown, ref.folder.transcript)
    }

    /// Re-renders transcript.md from the existing segments.json + meta.json with the current ReadingPolicy. No engine involved.
    /// Used by LaunchRecovery for `.transcribed` folders whose transcript.md is missing, and after a ReadingPolicy change.
    public func rerenderTranscript(_ ref: SessionRef) throws {
        let meta = try writableMeta(ref)
        guard let file = try segments(of: ref) else { throw CocoaError(.fileNoSuchFile) }
        let markdown = Data(TranscriptRenderer.render(meta: meta, segments: file, overlay: try overlay(of: ref)).utf8)
        try Task.checkCancellation()
        try atomicWrite(markdown, ref.folder.transcript)
    }

    /// Used from the next transcription onward; 0 means automatic detection.
    public func saveRemoteSpeakers(_ ref: SessionRef, _ count: Int) throws {
        var meta = try writableMeta(ref)
        meta.remoteSpeakers = count
        try writeMeta(meta, to: ref.folder)
    }

    private func writableMeta(_ ref: SessionRef) throws -> SessionMeta {
        guard !CaptureLease.isHeld(ref.folder.lock) else { throw CocoaError(.fileWriteNoPermission) }
        return try meta(of: ref)
    }

    /// Only complete summaries reach this method; preserve one previous result before atomic replacement.
    /// `earlier` is the recording whose summary this one was written with. It is recorded even when nil, so a rerun
    /// that sent no earlier summary does not leave the mark of the last one.
    public func saveSummary(_ ref: SessionRef, markdown: String, earlier: EarlierMeeting? = nil) throws {
        var meta = try writableMeta(ref)
        let previous = FileManager.default.fileExists(atPath: ref.folder.summary.path)
            ? try Data(contentsOf: ref.folder.summary) : nil
        try Task.checkCancellation()
        if let previous { try atomicWrite(previous, ref.folder.summaryBackup) }
        // Before the new summary: a failure in between leaves the old summary without a map, never the new one with
        // the old map
        if FileManager.default.fileExists(atPath: ref.folder.issueMap.path) { try FileManager.default.removeItem(at: ref.folder.issueMap) }
        try atomicWrite(Data(markdown.utf8), ref.folder.summary)
        guard meta.summaryEarlier != earlier else { return }
        meta.summaryEarlier = earlier
        try writeMeta(meta, to: ref.folder)
    }

    /// The map of the summary saved last. The caller saves it after `saveSummary` and before another summary can start.
    public func saveIssueMap(_ ref: SessionRef, _ graph: IssueGraph) throws {
        _ = try writableMeta(ref)
        try atomicWrite(graph.encoded(), ref.folder.issueMap)
    }

    /// The canvas of the saved map. A map that is missing or no longer reads leaves the note without one: it never
    /// fails the export.
    private func issueCanvas(of ref: SessionRef) -> Data? {
        guard let data = try? Data(contentsOf: ref.folder.issueMap), let graph = try? IssueGraph.parse(data) else { return nil }
        return IssueCanvas.render(graph)
    }

    @discardableResult
    public func exportNote(_ ref: SessionRef, to destination: URL, asCopy: Bool = false) throws -> SessionExport {
        var meta = try writableMeta(ref)
        guard let segments = try segments(of: ref) else { throw CocoaError(.fileNoSuchFile) }
        var directory: ObjCBool = false
        guard destination.isFileURL,
              FileManager.default.fileExists(atPath: destination.path, isDirectory: &directory), directory.boolValue else {
            throw SessionExportError.folderMissing
        }
        let summary = FileManager.default.fileExists(atPath: ref.folder.summary.path)
            ? try String(contentsOf: ref.folder.summary, encoding: .utf8) : nil
        let date = now()
        let records = try references(of: ref)
        var seen = Set<String>()
        let lines: [NoteReferenceLine] = try notes(of: ref).compactMap { note in
            guard case .url(let url) = note.kind, seen.insert(url.absoluteString).inserted else { return nil }
            let record = records.first { $0.url.absoluteString == url.absoluteString }
            return NoteReferenceLine(url: url, title: record?.title, oneLine: record?.oneLine,
                                     timelineSeconds: note.timelineSeconds(in: meta))
        }
        let overlay = try overlay(of: ref), chat = try exchanges(of: ref)
        let canvas = issueCanvas(of: ref)
        /// The note embeds the canvas by its file name, which is known only once the name is taken.
        let render = { (canvasName: String?) in
            Data(SessionNoteRenderer.render(meta: meta, segments: segments, overlay: overlay, summary: summary, issueMap: canvasName,
                                            chat: chat, now: date, references: lines).utf8)
        }
        try Task.checkCancellation()
        let base = noteBaseName(for: ref, meta: meta)
        let written: (note: URL, data: Data, canvas: URL?)
        if !asCopy, let previous = exportedNote(of: ref, meta: meta),
           previous.deletingLastPathComponent().standardizedFileURL.path == destination.standardizedFileURL.path {
            guard let hash = meta.export?.contentHash,
                  let bytes = try? Data(contentsOf: previous), Data(SHA256.hash(data: bytes)) == hash else {
                throw SessionExportError.noteChanged(path: previous.path)
            }
            let canvasURL = Self.canvas(besideNote: previous)
            // Another note owns the name: this note goes without a map rather than touch that note's canvas
            let usable = !Self.belongsToAnotherNote(canvasURL, beside: previous)
            let present = FileManager.default.fileExists(atPath: canvasURL.path)
            let unchanged = usable && present && Self.isUnchanged(canvasURL, as: meta.export?.canvas)
            let mapCanvas = usable ? canvas : nil
            // Checked before anything is written, so a refusal leaves the note and the canvas as they were. The bytes
            // about to be written are no one's edit: a note write that failed after the canvas leaves exactly those.
            if let mapCanvas, present, !unchanged, (try? Data(contentsOf: canvasURL)) != mapCanvas {
                throw SessionExportError.noteChanged(path: canvasURL.path)
            }
            if let mapCanvas { try atomicWrite(mapCanvas, canvasURL) }
            // The summary now has no map. The canvas of the last one is this app's own bytes, untouched, so it goes to
            // the Trash rather than stay beside a note that no longer shows it.
            else if unchanged { try? moveToTrash(canvasURL) }
            let data = render(mapCanvas == nil ? nil : canvasURL.lastPathComponent)
            try atomicWrite(data, previous)
            written = (previous, data, mapCanvas == nil ? nil : canvasURL)
        } else {
            written = try writeNewNote(base: base, to: destination, canvas: canvas, render: render)
        }
        var exported = SessionExport(path: written.note.path, at: date)
        exported.contentHash = Data(SHA256.hash(data: written.data))
        if let url = written.canvas, let canvas {
            exported.canvas = .init(path: url.path, contentHash: Data(SHA256.hash(data: canvas)))
        }
        exported.inputDates = SessionExport.dates(in: ref.folder)
        meta.export = exported
        do { try writeMeta(meta, to: ref.folder) }
        catch { throw SessionExportError.metadataFailed(path: exported.path) }
        return exported
    }

    private func refuseNewerSegments(_ ref: SessionRef) throws {
        struct Header: Decodable { let schemaVersion: Int }
        guard FileManager.default.fileExists(atPath: ref.folder.segments.path) else { return }
        let data = try Data(contentsOf: ref.folder.segments)
        if let header = try? JSONDecoder().decode(Header.self, from: data), header.schemaVersion > SegmentsFile.currentSchemaVersion {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    /// Deletes a folder that has no audio at all (start failed after `create`) and nothing the user wrote. Refuses
    /// otherwise.
    public func discardIfEmpty(_ ref: SessionRef) throws {
        _ = try meta(of: ref)
        let hasAudio = Track.allCases.contains { track in
            [ref.folder.spool(track), ref.folder.audio(track), ref.folder.audioPart(track)]
                .contains { FileManager.default.fileExists(atPath: $0.path) }
        }
        let hasWriting = [ref.folder.notes, ref.folder.liveChat].contains { FileManager.default.fileExists(atPath: $0.path) }
        guard !hasAudio, !hasWriting else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: ref.folder.url)
    }

    /// Moves `confirmedCanvas`, `confirmedNote`, then the session folder, to the Trash. They are the `exportedCanvas(of:)`
    /// and `exportedNote(of:)` the user was shown; when either is no longer that, nothing moves, so what goes is always
    /// what the user confirmed. Refuses a session that is capturing or being finalized, and a meta.json from a newer app.
    /// A session left waiting for finalize can go: recovery would need the same lease. When the note cannot be moved, the
    /// folder stays.
    public func trash(_ ref: SessionRef, confirmedNote: URL?, confirmedCanvas: URL?) throws {
        // Capture, finalize and recovery hold this lease, so none of them can start on the folder while it is being moved
        guard let lease = CaptureLease.acquire(ref.folder.lock) else {
            // acquire also fails when the folder is gone, which waiting does not fix
            throw FileManager.default.fileExists(atPath: ref.folder.url.path) ? SessionTrashError.inUse : SessionTrashError.missing
        }
        defer { lease.release() }
        // The folder may have been replaced since the user chose it, so check what is there now, under the lease
        guard try meta(of: ref).id == ref.id else { throw SessionTrashError.replaced }
        guard try exportedNote(of: ref) == confirmedNote, try exportedCanvas(of: ref) == confirmedCanvas else {
            throw SessionTrashError.noteChanged
        }
        if let confirmedCanvas { try moveToTrash(confirmedCanvas) }
        if let confirmedNote { try moveToTrash(confirmedNote) }
        do { try moveToTrash(ref.folder.url) }
        catch { throw SessionTrashError.recordingNotMoved(noteMoved: confirmedNote != nil, reason: error.localizedDescription) }
    }

    private func noteBaseName(for ref: SessionRef, meta: SessionMeta) -> String {
        guard let event = meta.event else { return ref.folder.url.lastPathComponent }
        let zone = TimeZone(identifier: meta.timeZone) ?? TimeZone(secondsFromGMT: 0)!
        return FolderNamer.name(company: event.title, startedAt: event.start, timeZone: zone, taken: [])
    }

    /// Publishes the note, and the canvas when there is one, under the first name free for both, never replacing another
    /// writer's file. The canvas is taken first: the note that embeds it is rendered for the name it got.
    private func writeNewNote(base: String, to destination: URL, canvas: Data?,
                              render: (String?) -> Data) throws -> (note: URL, data: Data, canvas: URL?) {
        let temporary = destination.appendingPathComponent(".kikimimi-\(UUID().uuidString).tmp")
        let canvasTemporary = destination.appendingPathComponent(".kikimimi-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary); try? FileManager.default.removeItem(at: canvasTemporary) }

        var number = 1
        while true {
            try Task.checkCancellation()
            let name = number == 1 ? base : "\(base)-\(number)"
            number += 1
            let note = destination.appendingPathComponent(name + ".md")
            let canvasURL = destination.appendingPathComponent(IssueCanvas.fileName(forNoteStem: name))
            // Also without a map: a later export that has one must not find another writer's canvas at its name
            if FileManager.default.fileExists(atPath: canvasURL.path) || Self.belongsToAnotherNote(canvasURL, beside: note) { continue }
            var claimed: URL?
            if let canvas {
                try atomicWrite(canvas, canvasTemporary)
                guard try publish(canvasTemporary, at: canvasURL) else { continue }
                claimed = canvasURL
            }
            do {
                let data = render(claimed?.lastPathComponent)
                try atomicWrite(data, temporary)
                if try publish(temporary, at: note) { return (note, data, claimed) }
            } catch {
                if let claimed { try? FileManager.default.removeItem(at: claimed) }
                throw error
            }
            if let claimed { try? FileManager.default.removeItem(at: claimed) }
        }
    }

    /// Renames the complete file into place without replacing what is there. false when the name is taken.
    private func publish(_ temporary: URL, at url: URL) throws -> Bool {
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return false
    }

    private static func canvas(besideNote note: URL) -> URL {
        note.deletingLastPathComponent().appendingPathComponent(IssueCanvas.fileName(forNoteStem: note.deletingPathExtension().lastPathComponent))
    }

    /// A note whose name has `[ ] # ^ |` shares its canvas name with the note named as the canvas is. That note owns it.
    private static func belongsToAnotherNote(_ canvas: URL, beside note: URL) -> Bool {
        let stem = canvas.deletingPathExtension().lastPathComponent
        return stem != note.deletingPathExtension().lastPathComponent
            && FileManager.default.fileExists(atPath: canvas.deletingLastPathComponent().appendingPathComponent(stem + ".md").path)
    }

    /// The file is still the bytes the last export wrote there.
    private static func isUnchanged(_ url: URL, as exported: SessionExport.ExportedCanvas?) -> Bool {
        guard let exported, URL(fileURLWithPath: exported.path).standardizedFileURL == url.standardizedFileURL,
              let bytes = try? Data(contentsOf: url) else { return false }
        return Data(SHA256.hash(data: bytes)) == exported.contentHash
    }

    public func exportedNote(of ref: SessionRef) throws -> URL? {
        exportedNote(of: ref, meta: try meta(of: ref))
    }

    /// The canvas the last export wrote beside `exportedNote(of:)`, while a file is there, edited or not, as for the note.
    public func exportedCanvas(of ref: SessionRef) throws -> URL? {
        let meta = try meta(of: ref)
        guard let note = exportedNote(of: ref, meta: meta), let path = meta.export?.canvas?.path else { return nil }
        let canvas = Self.canvas(besideNote: note)
        guard URL(fileURLWithPath: path).standardizedFileURL == canvas.standardizedFileURL,
              !Self.belongsToAnotherNote(canvas, beside: note),
              let values = try? canvas.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        return canvas
    }

    private func exportedNote(of ref: SessionRef, meta: SessionMeta) -> URL? {
        guard let path = meta.export?.path else { return nil }
        let note = URL(fileURLWithPath: path)
        guard note.pathExtension == "md" else { return nil }
        let name = note.deletingPathExtension().lastPathComponent
        let base = noteBaseName(for: ref, meta: meta)
        let suffix = name.dropFirst(base.count + 1)
        let hasSerial = name.hasPrefix(base + "-") && Int(suffix).map { $0 >= 2 && String($0) == suffix } == true
        guard name == base || hasSerial || name == ref.folder.url.lastPathComponent,
              belongsToSession(note, id: ref.id) else { return nil }
        return note
    }

    private func belongsToSession(_ note: URL, id: UUID) -> Bool {
        guard let values = try? note.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let text = try? String(contentsOf: note, encoding: .utf8) else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return false }
        return lines[1..<end].contains("session: \(id.uuidString)")
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func writeMeta(_ meta: SessionMeta, to folder: SessionFolder) throws {
        guard meta.schemaVersion <= SessionMeta.currentSchemaVersion else {
            throw SessionMetaError.newerThanSupported(found: meta.schemaVersion, supported: SessionMeta.currentSchemaVersion)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(meta).write(to: folder.meta, options: .atomic)
    }
}
