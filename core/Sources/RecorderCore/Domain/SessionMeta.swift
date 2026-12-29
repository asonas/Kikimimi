import Foundation

public enum SessionMetaError: Error, Sendable, Equatable {
    case newerThanSupported(found: Int, supported: Int)
}

/// meta.json. Capture facts only. Written by `SessionStore` (the single writer).
/// Transcription provenance lives in segments.json, never here.
public struct SessionMeta: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var company: String?
    public var title: String?
    public var event: SessionEvent?
    public var export: SessionExport?
    /// The earlier recording whose summary went into this recording's summary. nil when none was sent.
    public var summaryEarlier: EarlierMeeting?
    /// The number of people on the remote side as the user chose it; 0 lets the separation find out.
    /// nil when the user has not chosen (ADR-0027).
    public var remoteSpeakers: Int?
    /// IANA identifier at capture time, so local date and folder name are re-derivable.
    public var timeZone: String
    public var startedAt: Date
    public var capture: CaptureStatus
    public var app: AppInfo
    /// Always "mach-host-seconds": `firstSampleHostSeconds` values are comparable only within one boot.
    public var clock: String
    public var tracks: PerTrack<TrackMeta>

    public init(id: UUID, company: String?, title: String?, timeZone: String, startedAt: Date,
                app: AppInfo, tracks: PerTrack<TrackMeta>, event: SessionEvent? = nil) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id; self.company = company; self.title = title; self.timeZone = timeZone
        self.startedAt = startedAt; self.capture = .inProgress; self.app = app
        self.clock = "mach-host-seconds"; self.tracks = tracks
        self.event = event
        self.export = nil
    }

    public static let remoteSpeakerRange = 1...10

    /// What the voice separation is told, nil to let it find out. Without a choice, an event with exactly two
    /// attendees is the user and one other. Three or more give no number: not everyone invited comes,
    /// and a wrong number separates worse than none.
    public var remoteSpeakerCount: Int? {
        if let remoteSpeakers {
            if remoteSpeakers == 0 { return nil }
            if Self.remoteSpeakerRange.contains(remoteSpeakers) { return remoteSpeakers }
        }
        return event?.attendees?.count == 2 ? 1 : nil
    }
}

public struct SessionExport: Sendable, Equatable, Codable {
    public let path: String
    public let at: Date
    /// Absent for exports from versions that didn't record the file's contents.
    var contentHash: Data?
    var inputDates: [String: Double]?
    /// The issue map written beside the note. nil when the export had none, and for exports from versions without maps.
    public var canvas: ExportedCanvas?
    public init(path: String, at: Date) { self.path = path; self.at = at }

    public struct ExportedCanvas: Sendable, Equatable, Codable {
        public let path: String
        /// What was written, so a canvas edited in Obsidian since is never replaced, as with the note.
        let contentHash: Data
    }

    static func dates(in folder: SessionFolder) -> [String: Double] {
        var dates: [String: Double] = [:]
        for file in folder.exportInputs {
            dates[file.lastPathComponent] = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970
        }
        return dates
    }

    /// Removing an input (especially the chat) matters just as much as modifying one.
    public func isOutdated(in folder: SessionFolder) -> Bool {
        let current = Self.dates(in: folder)
        if let inputDates { return current != inputDates }
        return SessionExportFreshness.isOutdated(exportedAt: at, modifiedAt: current.values.map { Date(timeIntervalSince1970: $0) })
    }
}

public struct AppInfo: Sendable, Equatable, Codable {
    public var version: String
    public var build: String
    public var os: String
    public init(version: String, build: String, os: String) { self.version = version; self.build = build; self.os = os }
}

/// `endedAt` and `endReason` are both present or both absent in JSON. Decoding rejects half-states.
public enum CaptureStatus: Sendable, Equatable {
    case inProgress
    case finished(endedAt: Date, reason: EndReason)
}
extension CaptureStatus {
    // Flattened into the parent object, see SessionMeta's custom keys below.
}

/// Everything known about one track. `source` is set at start (the plan); `audio` is filled by finalize.
public struct TrackMeta: Sendable, Equatable, Codable {
    public var source: TrackSource
    /// Host-clock time of the first sample ever written to the spool. Written to meta.json
    /// *before* the first spool append (write-ahead), so a crash never leaves audio without its anchor.
    public var firstSampleHostSeconds: Double?
    public var audio: TrackAudio?
    /// Only known on the live stop path (the in-memory TrackClock). nil after crash recovery. Diagnostics, not truth.
    public var diagnostics: ClockDiagnostics?
    public var failure: TrackFailure?
    /// When the source stopped and was opened again. nil: never. The first `interruptionLimit` are kept.
    public var interruptions: [TrackInterruption]?
    public static let interruptionLimit = 50
    public init(source: TrackSource, firstSampleHostSeconds: Double? = nil, audio: TrackAudio? = nil,
                diagnostics: ClockDiagnostics? = nil, failure: TrackFailure? = nil) {
        self.source = source; self.firstSampleHostSeconds = firstSampleHostSeconds; self.audio = audio
        self.diagnostics = diagnostics; self.failure = failure
    }
}

/// A stretch in which a track had no source.
public struct TrackInterruption: Sendable, Equatable, Codable {
    public var at: Date
    public var reason: TrackFailure
    /// nil: the audio had not come back when the recording ended.
    public var resumedAt: Date?
    public init(at: Date, reason: TrackFailure, resumedAt: Date? = nil) { self.at = at; self.reason = reason; self.resumedAt = resumedAt }
}

/// What `TrackClock` did during capture. Useful for tuning `tolerance` with real recordings.
public struct ClockDiagnostics: Sendable, Equatable, Codable {
    public var gapFillFrames: Int64
    public var gapCount: Int
    public var overlapDroppedFrames: Int64
    public var maxAbsDriftSeconds: Double
    public init(gapFillFrames: Int64, gapCount: Int, overlapDroppedFrames: Int64, maxAbsDriftSeconds: Double) {
        self.gapFillFrames = gapFillFrames; self.gapCount = gapCount
        self.overlapDroppedFrames = overlapDroppedFrames; self.maxAbsDriftSeconds = maxAbsDriftSeconds
    }
}

/// Where a track's audio comes from. Explicit `kind` discriminator in JSON.
public enum TrackSource: Sendable, Equatable {
    case mic(deviceUID: String, deviceName: String, channel: Int?, deviceChannels: Int)
    case app(bundleID: String, name: String)
    case allSystemAudio
}

/// Facts derived from the finished audio by `finalize` (never hand-edited, always recomputable from the files).
public struct TrackAudio: Sendable, Equatable, Codable {
    public var file: String            // "audio-self.m4a"
    public var sampleRate: Double      // rate of the encoded m4a: the spool's rate, or 48 kHz if the spool was above 48 kHz
    public var frames: Int64           // frames in the m4a at `sampleRate` = timeline length of this track
    public var peakDBFS: Double        // overall peak; <= -70 means the track is effectively silent
    public init(file: String, sampleRate: Double, frames: Int64, peakDBFS: Double) {
        self.file = file; self.sampleRate = sampleRate; self.frames = frames; self.peakDBFS = peakDBFS
    }
    public var durationSeconds: Double { Double(frames) / sampleRate }
    public var isEffectivelySilent: Bool { peakDBFS <= -70 }
}

// MARK: Codable (custom shapes)

extension TrackSource: Codable {
    private enum Keys: String, CodingKey { case kind, deviceUID, deviceName, channel, deviceChannels, bundleID, name }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "mic":
            self = .mic(deviceUID: try c.decode(String.self, forKey: .deviceUID),
                        deviceName: try c.decode(String.self, forKey: .deviceName),
                        channel: try c.decodeIfPresent(Int.self, forKey: .channel),
                        deviceChannels: try c.decode(Int.self, forKey: .deviceChannels))
        case "app":
            self = .app(bundleID: try c.decode(String.self, forKey: .bundleID), name: try c.decode(String.self, forKey: .name))
        case "allSystemAudio": self = .allSystemAudio
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown track source kind \(other)")
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .mic(uid, name, channel, deviceChannels):
            try c.encode("mic", forKey: .kind); try c.encode(uid, forKey: .deviceUID); try c.encode(name, forKey: .deviceName)
            try c.encodeIfPresent(channel, forKey: .channel); try c.encode(deviceChannels, forKey: .deviceChannels)
        case let .app(bundleID, name):
            try c.encode("app", forKey: .kind); try c.encode(bundleID, forKey: .bundleID); try c.encode(name, forKey: .name)
        case .allSystemAudio: try c.encode("allSystemAudio", forKey: .kind)
        }
    }
}

extension SessionMeta {
    private enum Keys: String, CodingKey {
        case schemaVersion, id, company, title, event, export, summaryEarlier, remoteSpeakers, timeZone, startedAt, endedAt, endReason, app, clock, tracks
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw SessionMetaError.newerThanSupported(found: schemaVersion, supported: Self.currentSchemaVersion)
        }
        id = try c.decode(UUID.self, forKey: .id)
        company = try c.decodeIfPresent(String.self, forKey: .company)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        event = try c.decodeIfPresent(SessionEvent.self, forKey: .event)
        export = try c.decodeIfPresent(SessionExport.self, forKey: .export)
        summaryEarlier = try c.decodeIfPresent(EarlierMeeting.self, forKey: .summaryEarlier)
        remoteSpeakers = try c.decodeIfPresent(Int.self, forKey: .remoteSpeakers)
        timeZone = try c.decode(String.self, forKey: .timeZone)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        let endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        let reason = try c.decodeIfPresent(EndReason.self, forKey: .endReason)
        switch (endedAt, reason) {
        case (nil, nil): capture = .inProgress
        case let (e?, r?): capture = .finished(endedAt: e, reason: r)
        default: throw DecodingError.dataCorruptedError(forKey: .endedAt, in: c, debugDescription: "endedAt and endReason must be both present or both absent")
        }
        app = try c.decode(AppInfo.self, forKey: .app)
        clock = try c.decode(String.self, forKey: .clock)
        tracks = try c.decode(PerTrack<TrackMeta>.self, forKey: .tracks)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion); try c.encode(id, forKey: .id)
        try c.encodeIfPresent(company, forKey: .company); try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(event, forKey: .event)
        try c.encodeIfPresent(export, forKey: .export)
        try c.encodeIfPresent(summaryEarlier, forKey: .summaryEarlier)
        try c.encodeIfPresent(remoteSpeakers, forKey: .remoteSpeakers)
        try c.encode(timeZone, forKey: .timeZone); try c.encode(startedAt, forKey: .startedAt)
        if case let .finished(endedAt, reason) = capture {
            try c.encode(endedAt, forKey: .endedAt); try c.encode(reason, forKey: .endReason)
        }
        try c.encode(app, forKey: .app); try c.encode(clock, forKey: .clock); try c.encode(tracks, forKey: .tracks)
    }
}

/// An earlier recording of the same calendar event, whose summary is sent as reference material.
public struct EarlierMeeting: Sendable, Equatable, Codable {
    public let id: UUID
    public let startedAt: Date
    public let title: String?
    public init(id: UUID, startedAt: Date, title: String?) { self.id = id; self.startedAt = startedAt; self.title = title }
}
