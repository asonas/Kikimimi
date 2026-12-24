import Foundation
import Observation

public enum SummaryProvider: String, Sendable, Codable, CaseIterable {
    case apiKey, chatGPT
}

/// Which service judges, during a recording, whether the new lines change the summary.
public enum LiveSummaryJudge: String, Sendable, Codable, CaseIterable {
    /// TypeSafe's Jev, with its own API key.
    case jev
    /// OpenAI's Decisions API, with the OpenAI API key.
    case decisions
}

/// One Codable blob in UserDefaults under "settings.v1". Single schema, injectable suite for tests.
public struct Settings: Sendable, Equatable, Codable {
    /// nil until the user confirms a mic in onboarding. There is deliberately no "system default" mode:
    /// the built-in mic yields digital silence in clamshell mode (Phase 0 finding).
    public var mic: MicPreference?
    public var remote: RemoteSource?
    public var language = "ja"
    public var separateVoices = false
    /// The live transcript's model, or off. It holds a second model during the call, so a model that is not installed
    /// means no live transcript, not a recording that waits for the download.
    public var liveModel = LiveModelChoice.model(.cohereNano)
    /// The model of the transcription after a recording stops: segments.json, the transcript of record.
    public var afterModel = TranscriptionModel.whisperTurbo
    /// Written, never read. Builds from before per-role models require this key and reset every setting without it,
    /// and a build of the same bundle ID can still be opened next to this one.
    private var legacyModelVariant = "openai_whisper-large-v3-v20240930_turbo"
    /// Our own flag: CGPreflightScreenCaptureAccess cannot tell "never asked" from "denied".
    public var screenCaptureRequested = false
    /// nil = ~/Library/Application Support/Kikimimi/Recordings (no UI in Phase 1; plumbing only).
    public var recordingsRoot: URL?
    /// nil selects every calendar, including calendars added later.
    public var calendarIDs: Set<String>?
    public var promptToRecordEvents = true
    public var summaryModel = "gpt-6.1-sol"
    /// The model of the chat. Its own setting: a summary and a conversation about it can want different models.
    public var chatModel = "gpt-6.1-sol"
    public var summaryConsent = false
    public var summaryProvider = SummaryProvider.apiKey
    public var exportFolder: String?
    /// After a new recording is transcribed, summarize it and export the note. Turning it on is the consent to send.
    public var autoSummarizeAndExport = false
    public var fetchReferenceURLs = true
    /// How the pages are read while `fetchReferenceURLs` is on. One choice for the summary and the chat.
    public var referenceReader = ReferenceReader.direct
    public var liveSummary = false
    public var liveSummaryJudge = LiveSummaryJudge.jev
    /// Send the earlier summary of the same calendar event, as reference material, with both summaries (ADR-0015).
    public var includeEarlierSummary = false
    /// The recording window offers the chat with Claude Code beside the recording.
    public var liveChat = true
    /// The agreement to send the recording's content to Anthropic through Claude Code while chatting during a recording.
    /// Apart from `summaryConsent`: another destination, and the content goes as it is recorded.
    public var liveChatConsent = false
    public var liveChatModel = ClaudeCodeModel.sonnet
    /// Where the Claude Code that answers the chat runs.
    public var liveChatHost = LiveChatHost.headless
    /// The model of the Claude Code in Herdr's or Rex's terminal, as the user chose or typed it. See `TerminalModel`.
    public var liveChatTerminalModel: String?
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case mic, remote, language, screenCaptureRequested, recordingsRoot, calendarIDs, promptToRecordEvents, summaryModel, chatModel, summaryConsent, summaryProvider, exportFolder, autoSummarizeAndExport, fetchReferenceURLs, liveModel, afterModel, liveSummary, liveSummaryJudge, includeEarlierSummary
        case separateVoices
        case referenceReader
        case liveChat, liveChatConsent, liveChatModel, liveChatHost
        // Named before Rex could run the chat as well
        case liveChatTerminalModel = "liveChatHerdrModel"
        case legacyModelVariant = "modelVariant"
    }
    /// Read only, to derive the live model from a blob written before per-role models.
    private enum LegacyKeys: String, CodingKey { case liveTranscription }

    /// Missing or unreadable items fall back individually, so one incompatible value cannot reset the mic or consents.
    /// Non-object data still throws so SettingsStore starts from `Settings()`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        separateVoices = c.decodeReadable(Bool.self, forKey: .separateVoices) ?? false
        mic = c.decodeReadable(MicPreference.self, forKey: .mic)
        remote = c.decodeReadable(RemoteSource.self, forKey: .remote)
        language = c.decodeReadable(String.self, forKey: .language) ?? "ja"
        screenCaptureRequested = c.decodeReadable(Bool.self, forKey: .screenCaptureRequested) ?? false
        recordingsRoot = c.decodeReadable(URL.self, forKey: .recordingsRoot)
        calendarIDs = c.decodeReadable(Set<String>.self, forKey: .calendarIDs)
        promptToRecordEvents = c.decodeReadable(Bool.self, forKey: .promptToRecordEvents) ?? true
        summaryModel = c.decodeReadable(String.self, forKey: .summaryModel) ?? "gpt-6.1-sol"
        // A blob saved before the chat existed starts it on the model the user already chose for summaries.
        chatModel = c.decodeReadable(String.self, forKey: .chatModel) ?? summaryModel
        summaryConsent = c.decodeReadable(Bool.self, forKey: .summaryConsent) ?? false
        summaryProvider = c.decodeReadable(SummaryProvider.self, forKey: .summaryProvider) ?? .apiKey
        exportFolder = c.decodeReadable(String.self, forKey: .exportFolder)
        autoSummarizeAndExport = c.decodeReadable(Bool.self, forKey: .autoSummarizeAndExport) ?? false
        fetchReferenceURLs = c.decodeReadable(Bool.self, forKey: .fetchReferenceURLs) ?? true
        if c.contains(.liveModel) {
            liveModel = c.decodeReadable(LiveModelChoice.self, forKey: .liveModel) ?? .model(.cohereNano)
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let wasOn = legacy.decodeReadable(Bool.self, forKey: .liveTranscription)
            liveModel = wasOn == true ? .model(.cohereNano) : .off
        }
        afterModel = c.decodeReadable(TranscriptionModel.self, forKey: .afterModel) ?? .whisperTurbo
        liveSummary = c.decodeReadable(Bool.self, forKey: .liveSummary) ?? false
        liveSummaryJudge = c.decodeReadable(LiveSummaryJudge.self, forKey: .liveSummaryJudge) ?? .jev
        includeEarlierSummary = c.decodeReadable(Bool.self, forKey: .includeEarlierSummary) ?? false
        referenceReader = c.decodeReadable(ReferenceReader.self, forKey: .referenceReader) ?? .direct
        liveChat = c.decodeReadable(Bool.self, forKey: .liveChat) ?? true
        liveChatConsent = c.decodeReadable(Bool.self, forKey: .liveChatConsent) ?? false
        liveChatModel = c.decodeReadable(ClaudeCodeModel.self, forKey: .liveChatModel) ?? .sonnet
        liveChatHost = c.decodeReadable(LiveChatHost.self, forKey: .liveChatHost) ?? .headless
        liveChatTerminalModel = c.decodeReadable(String.self, forKey: .liveChatTerminalModel)
    }
}

private extension KeyedDecodingContainer {
    func decodeReadable<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}

@MainActor @Observable
public final class SettingsStore {
    public nonisolated static let key = "settings.v1"
    private let defaults: UserDefaults
    public var settings: Settings {
        didSet {
            guard settings != oldValue, let data = try? JSONEncoder().encode(settings) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
    }
}

/// Pure silence/liveness tracking. The ONLY writer of a track's non-failure `TrackHealth`: it merges the 1 Hz level events
/// and the digital-silence signal, so the controller never combines two monitors itself. Emits only on change.
/// Level rule: waitingForAudio -> live when peak > -75 dBFS; live -> silent after `silentAfter` seconds below it; silent -> live when above.
/// After an interruption, quiet time starts at the next level unless the track was already silent.
/// Precedence: reconnecting (between `interrupted` and `resumed`) > digitallySilent (while the detector is active) > silent > live > waitingForAudio. When the detector clears,
/// the health falls back to what the level rule says at that moment.
struct SilenceMonitor: Sendable {
    var thresholdDBFS: Float = -75
    var silentAfter: TimeInterval = 20
    private var lastAbove: [Track: TimeInterval] = [:]
    private var digital: Set<Track> = []
    private var interrupted: Set<Track> = []
    private var current: [Track: TrackHealth] = [:]
    private var level: [Track: TrackHealth] = [:]
    /// `at` is any monotonic seconds value (host seconds). Returns the new health if it changed.
    mutating func ingest(_ track: Track, peakDBFS: Float, at: TimeInterval) -> TrackHealth? {
        guard at.isFinite, !peakDBFS.isNaN else { return nil }
        if peakDBFS > thresholdDBFS {
            lastAbove[track] = at
            level[track] = .live
        } else {
            if lastAbove[track] == nil { lastAbove[track] = at }
            if at - lastAbove[track]! >= silentAfter { level[track] = .silent }
        }
        return emitIfChanged(track)
    }
    /// From `CaptureEvent.digitalSilence`. Returns the new health if it changed.
    mutating func digitalSilence(_ track: Track, active: Bool) -> TrackHealth? {
        if active { digital.insert(track) } else { digital.remove(track) }
        return emitIfChanged(track)
    }

    /// From `CaptureEvent.interrupted` and `.resumed`. Returns the new health if it changed.
    mutating func interruption(_ track: Track, active: Bool) -> TrackHealth? {
        if active { interrupted.insert(track) }
        else if interrupted.remove(track) != nil, level[track] != .silent { lastAbove[track] = nil }
        return emitIfChanged(track)
    }

    private mutating func emitIfChanged(_ track: Track) -> TrackHealth? {
        let health: TrackHealth = interrupted.contains(track) ? .reconnecting : digital.contains(track) ? .digitallySilent : (level[track] ?? .waitingForAudio)
        guard health != (current[track] ?? .waitingForAudio) else { return nil }
        current[track] = health
        return health
    }
}
