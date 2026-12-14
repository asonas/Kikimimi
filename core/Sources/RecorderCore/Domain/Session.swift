import Foundation

/// What the user types in the "new recording" window.
public struct SessionDraft: Sendable, Equatable {
    public var company: String?        // supplied by the legacy headless command
    public var title: String?          // nil or empty: named by the minute the recording started
    public var remote: RemoteSource
    public var event: SessionEvent?
    public init(company: String? = nil, title: String? = nil, remote: RemoteSource, event: SessionEvent? = nil) {
        self.company = company; self.title = title; self.remote = remote
        self.event = event
    }
}

/// Snapshot of the scheduled event at recording start; independent of later calendar edits.
public struct SessionEvent: Sendable, Equatable, Codable {
    public let title: String
    public let start: Date
    public let end: Date
    public let meetingURL: URL?
    public let calendarTitle: String
    public let eventIdentifier: String?
    public let externalIdentifier: String?
    /// The event's description and attendees, kept for the words a transcription offers Whisper (ADR-0013).
    /// nil in meta.json written before they were kept.
    public let notes: String?
    public let attendees: [String]?

    public init(title: String, start: Date, end: Date, meetingURL: URL?, calendarTitle: String,
                eventIdentifier: String? = nil, externalIdentifier: String? = nil,
                notes: String? = nil, attendees: [String]? = nil) {
        self.title = title; self.start = start; self.end = end
        self.meetingURL = meetingURL; self.calendarTitle = calendarTitle
        self.eventIdentifier = eventIdentifier; self.externalIdentifier = externalIdentifier
        self.notes = notes; self.attendees = attendees
    }

    /// An event without attendees writes the same meta.json as before they were kept.
    public init(_ event: CalendarEvent) {
        self.init(title: event.title, start: event.start, end: event.end,
                  meetingURL: event.meetingURL, calendarTitle: event.calendarTitle,
                  eventIdentifier: event.eventIdentifier, externalIdentifier: event.externalIdentifier,
                  notes: event.notes, attendees: event.attendees.isEmpty ? nil : event.attendees)
    }
}

/// Which audio is "the remote side". Persisted in Settings (last choice) and meta.json.
public enum RemoteSource: Sendable, Equatable, Codable {
    case app(bundleID: String, name: String)
    case allSystemAudio   // everything except this process; leaks other apps' sounds (documented)
}

/// The single place that knows the files inside a session folder.
/// Every other module asks for a URL here; no string literals for file names anywhere else.
public struct SessionFolder: Sendable, Hashable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public var meta: URL { url.appendingPathComponent("meta.json") }
    public var segments: URL { url.appendingPathComponent("segments.json") }
    public var transcript: URL { url.appendingPathComponent("transcript.md") }
    public var transcriptBackup: URL { url.appendingPathComponent("transcript.prev.md") }
    public var summary: URL { url.appendingPathComponent("summary.md") }
    /// The issue map of summary.md (ADR-0017), written after it. Saving another summary removes it, so a map here always
    /// belongs to the summary beside it.
    public var issueMap: URL { url.appendingPathComponent("issue-map.json") }
    public var notes: URL { url.appendingPathComponent("notes.jsonl") }
    /// Manual edits of transcript lines, appended one per line. segments.json stays what the engine produced.
    public var edits: URL { url.appendingPathComponent("edits.jsonl") }
    public var references: URL { url.appendingPathComponent("references.json") }
    /// Lines transcribed while recording, appended one per line. For display only: segments.json stays the transcript.
    public var live: URL { url.appendingPathComponent("live.jsonl") }
    public var liveSummary: URL { url.appendingPathComponent("live-summary.md") }
    /// The chat about this recording, one completed question and answer per line. Appended only by `SessionStore`.
    public var chat: URL { url.appendingPathComponent("chat.jsonl") }
    /// The chat beside the recording while it records. Appended only by `SessionStore`: an input when it is sent, and
    /// the exchange when its reply is complete.
    public var liveChat: URL { url.appendingPathComponent("live-chat.jsonl") }
    /// This recording's copy of the vocabulary's replacement rules (ADR-0011): read with segments.json, so a change to the
    /// global vocabulary never changes how a recording reads until the copy is replaced.
    public var replacements: URL { url.appendingPathComponent("replacements.json") }
    public var exportInputs: [URL] { [transcript, edits, summary, issueMap, notes, references, chat, replacements] }
    public var summaryBackup: URL { url.appendingPathComponent("summary.prev.md") }
    /// Advisory flock held by the capturing process for the whole capture (see CaptureLease). Liveness is a kernel fact.
    public var lock: URL { url.appendingPathComponent("capture.lock") }

    /// Crash-safe PCM spool written during capture (CAF, LPCM int16, mono). Deleted after finalize.
    public func spool(_ t: Track) -> URL { url.appendingPathComponent("audio-\(t.rawValue).spool.caf") }
    /// Final AAC artifact. Appears atomically (written as `.m4a.part`, then renamed).
    public func audio(_ t: Track) -> URL { url.appendingPathComponent("audio-\(t.rawValue).m4a") }
    public func audioPart(_ t: Track) -> URL { url.appendingPathComponent("audio-\(t.rawValue).m4a.part") }
}

/// Stable identity of a recorded session. `id` lives in meta.json; the folder name is a label only
/// (the user may rename the folder in Finder and nothing breaks).
public struct SessionRef: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let folder: SessionFolder
    public init(id: UUID, folder: SessionFolder) { self.id = id; self.folder = folder }
}

/// Why a capture ended. `recovered` is only ever written by finalize-on-launch.
public enum EndReason: String, Codable, Sendable, Equatable {
    case user, quit, captureLost, recovered
}

/// A failure of one track. The other track keeps recording.
public struct TrackFailure: Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable {
        case deviceLost, formatChanged, targetAppQuit, streamStopped, writeFailed, noAudioEver
    }
    public var code: Code
    public var message: String
    /// Seconds on the track's own file timeline when it happened (nil if unknown).
    public var atSeconds: Double?
    public init(code: Code, message: String, atSeconds: Double? = nil) {
        self.code = code; self.message = message; self.atSeconds = atSeconds
    }
}
