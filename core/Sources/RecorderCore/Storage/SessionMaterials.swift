import Foundation

/// What a recording sends to the provider. Read only through `SessionStore.materials(of:)`.
public struct SessionMaterials: Sendable, Equatable {
    public struct Memo: Sendable, Equatable {
        public let time: String
        public let text: String

        public init(time: String, text: String) { self.time = time; self.text = text }
    }

    public struct Link: Sendable, Equatable {
        public let url: URL
        /// The first note that carried this URL.
        public let noteID: UUID
        /// From references.json, written by the last summary run; nil before one.
        public let title: String?
        public let oneLine: String?
        public let time: String

        public init(url: URL, noteID: UUID, title: String?, oneLine: String?, time: String) {
            self.url = url; self.noteID = noteID; self.title = title; self.oneLine = oneLine; self.time = time
        }
    }

    public static let maxLinks = 10

    /// transcript.md as it is on disk: the user may have edited it by hand.
    public let transcript: String
    public let summary: String?
    public let memos: [Memo]
    /// The first `maxLinks` distinct URLs of the memos, in note order.
    public let links: [Link]

    /// Public so that tests of a module that depends only on RecorderSummary can build what a recording sends by hand.
    public init(transcript: String, summary: String?, memos: [Memo], links: [Link]) {
        self.transcript = transcript; self.summary = summary; self.memos = memos; self.links = links
    }
}

extension SessionStore {
    /// A line the user hid must not be sent because transcript.md missed the edit, so a transcript.md that is behind the
    /// edits is brought up to date first. If that fails, so does this.
    ///
    /// summary.md and references.json are derived from the rest, and a summary run does not read them. They must not be
    /// able to fail one: a run is how the user replaces a broken one, so a file that cannot be read counts as absent.
    public func materials(of ref: SessionRef) throws -> SessionMaterials {
        if transcriptIsBehindOverlay(ref) { try repairTranscript(ref) }
        let transcript = try String(contentsOf: ref.folder.transcript, encoding: .utf8)
        let notes = try self.notes(of: ref)
        let meta = try self.meta(of: ref)
        let references = (try? self.references(of: ref)) ?? []
        let summary = FileManager.default.fileExists(atPath: ref.folder.summary.path)
            ? try? String(contentsOf: ref.folder.summary, encoding: .utf8) : nil

        var memos: [SessionMaterials.Memo] = []
        var links: [SessionMaterials.Link] = []
        var seen = Set<String>()
        for row in SessionNoteRow.rows(notes: notes, references: references, meta: meta) {
            let time = TranscriptTimestamp.format(row.timelineSeconds)
            switch row.content {
            case .memo(let text):
                memos.append(.init(time: time, text: text))
            case .url(let url, let title, let oneLine):
                guard links.count < SessionMaterials.maxLinks, seen.insert(url.absoluteString).inserted else { continue }
                links.append(.init(url: url, noteID: row.id, title: title, oneLine: oneLine, time: time))
            }
        }
        return SessionMaterials(transcript: transcript, summary: summary, memos: memos, links: links)
    }
}
