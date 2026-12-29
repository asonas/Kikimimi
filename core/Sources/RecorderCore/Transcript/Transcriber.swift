import Foundation
import Observation
import OSLog

// MARK: - The engine port (WhisperKit adapter lives in RecorderWhisper; a SpeechAnalyzer engine would be a sibling target)

/// One session's worth of work. Core has already decided which tracks to run (silent and missing tracks are skipped
/// and their status recorded by Core), so every present entry must be transcribed.
public struct TranscribeRequest: Sendable {
    /// Final .m4a per track to transcribe. Sparse: an absent track is not run.
    public var audio: PerTrack<URL>
    public var language: String         // "ja"; explicit, never auto-detected
    /// Terms to expect, the most important last: the recording's own words, then the vocabulary's terms oldest first.
    /// Engines with a prompt slot (Whisper) may use them; others ignore them.
    public var hint: [String]
    /// Who speaks when, in the remote track's own time. Empty when unknown; engines that do not cut at voices ignore it.
    public var remoteTurns: [SpeakerTurn]
    public init(audio: PerTrack<URL>, language: String, hint: [String] = [], remoteTurns: [SpeakerTurn] = []) {
        self.audio = audio; self.language = language; self.hint = hint; self.remoteTurns = remoteTurns
    }
}

public enum TranscriberError: Error, Sendable, Equatable {
    case modelNotInstalled
    /// The engine is installing or transcribing, so it cannot delete its model.
    case modelInUse
    case cancelled
    case engine(String)
}

/// Session-level port. Model load, track order, sequential vs parallel, and unload are engine policy and live in the
/// adapter: WhisperKit loads once per call, runs remote then self one at a time, and unloads before returning (also on
/// throw and cancel). Core never sees an engine type and never decides engine resource use.
public protocol Transcriber: Sendable {
    /// Whether `transcribe` cuts the remote track where `remoteTurns` change voice. Core then separates voices first.
    var cutsAtVoices: Bool { get }
    /// Provenance of this request's output, which can depend on `remoteTurns`. Pure; no model load.
    func identity(for request: TranscribeRequest) -> TranscriberIdentity
    /// Provenance written into segments.json. Pure; no model load.
    func identity(language: String) -> TranscriberIdentity
    /// Returns the engine's segments for every track in `request.audio`, each in that track file's own time
    /// (seconds from the file's first sample). A present track with no speech returns `[]`, never nil.
    /// Honors Task cancellation (throws `.cancelled`); nothing is returned for a partial session.
    /// `progress(track, fraction)`: per-track 0...1, may be sparse, the adapter reports (t, 1) when a track finishes.
    /// Core turns it into one monotone session fraction (`TranscriptionProgress`). Never touches the network.
    func transcribe(_ request: TranscribeRequest,
                    progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]>
}

public extension Transcriber {
    var cutsAtVoices: Bool { false }
    func identity(for request: TranscribeRequest) -> TranscriberIdentity { identity(language: request.language) }
}

/// What a model takes: bytes to fetch, and bytes left on disk once the install is done.
public struct ModelSize: Sendable, Equatable {
    public let downloadBytes: Int64
    public let diskBytes: Int64
    public init(downloadBytes: Int64, diskBytes: Int64) { self.downloadBytes = downloadBytes; self.diskBytes = diskBytes }
}

/// Model install is explicit and user-initiated (the only network use in the app). Download + prewarm.
public protocol ModelProvider: Sendable {
    /// Fixed by the model's spec; known before it is installed.
    nonisolated var size: ModelSize { get }
    func status() async -> ModelStatus
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws
    /// Deletes this model's files and no other model's. Idempotent: also deletes what a removal cut short or an install
    /// that did not finish left. Throws `.modelInUse` while this engine installs or transcribes. Waits for the app's
    /// `ModelSlot`, so no loaded model loses its files, then calls `check` while holding it, before deleting anything:
    /// the caller's rules may have changed while this waited, and `check` throws to call the removal off.
    func remove(check: @Sendable () async throws -> Void) async throws
    /// Whether this model's own folder holds anything, installed or not.
    func hasFiles() async -> Bool
}

/// One model's engine: installs and reports its model, transcribes finished sessions, makes live transcribers.
/// Built with the app's one `ModelSlot`; every load it does, install-time loads included, holds that slot.
public protocol TranscriptionEngine: Transcriber, ModelProvider {
    /// A transcriber for one recording. Loads nothing until `load()`.
    nonisolated func liveTranscriber() -> any LiveTranscriber
}

/// Exactly one engine per model, made once at launch. One instance per model is what keeps a model's install and
/// its running work from being duplicated.
public struct TranscriptionEngines: Sendable {
    private let engines: [TranscriptionModel: any TranscriptionEngine]
    /// `make` is the composition root's exhaustive switch, called once for each of `TranscriptionModel.allCases`.
    public init(_ make: (TranscriptionModel) -> any TranscriptionEngine) {
        engines = Dictionary(uniqueKeysWithValues: TranscriptionModel.allCases.map { ($0, make($0)) })
    }
    /// Core only: the app reaches engines through `TranscriptionService`. Total, as `init` made one per case.
    subscript(model: TranscriptionModel) -> any TranscriptionEngine { engines[model]! }
}

// MARK: - Progress (pure)

/// Combines the adapter's per-track fractions into one session fraction for the menu bar.
/// Weighted by track duration (Core knows them from meta.json), independent of the order the adapter runs tracks in,
/// and monotone: a fraction that goes backwards or is NaN is ignored. Tracks not in `durations` are ignored.
struct TranscriptionProgress: Sendable, Equatable {
    private let durations: PerTrack<Double>
    private var done = PerTrack<Double>()

    /// `durations`: the tracks being transcribed and their audio duration in seconds.
    init(durations: PerTrack<Double>) { self.durations = durations }

    /// 0...1 over the whole session.
    var fraction: Double {
        let present = durations.present
        guard !present.isEmpty else { return 0 }
        let total = present.reduce(0) { $0 + max($1.1, 0) }
        // All durations zero (or negative): weigh tracks equally rather than divide by zero.
        let weight: (Double) -> Double = total > 0 ? { max($0, 0) / total } : { _ in 1 / Double(present.count) }
        return present.reduce(0) { sum, entry in sum + weight(entry.1) * (done[entry.0] ?? 0) }
    }

    /// Records one adapter callback and returns the new session fraction.
    @discardableResult
    mutating func update(_ track: Track, fraction: Double) -> Double {
        guard durations[track] != nil, fraction.isFinite else { return self.fraction }
        let clamped = min(max(fraction, 0), 1)
        done[track] = max(done[track] ?? 0, clamped)
        return self.fraction
    }
}

// MARK: - Jobs

public enum TranscriptionJobState: Sendable, Equatable {
    case queued
    case waiting(WaitReason)           // cannot run now; resumes by itself when the reason clears
    case running(fraction: Double)
    case failed(String)                // user can retry; never auto-retried
    case done

    public enum WaitReason: Sendable, Equatable {
        case recordingInProgress
        /// The after-recording model, as chosen when the job was last scheduled, is not installed.
        case modelNotReady(TranscriptionModel)
    }
}

/// Why a job was enqueued. Only a just-finished recording may start the automatic summary and export; a re-transcribe
/// must not resend the transcript or replace a summary and note the user already has.
public enum TranscriptionOrigin: Sendable, Equatable {
    case newRecording
    case manual
}

public struct TranscriptionJob: Sendable, Equatable, Identifiable {
    public var ref: SessionRef
    public var id: UUID { ref.id }
    public var state: TranscriptionJobState
    public var origin: TranscriptionOrigin = .manual
}

/// Pure scheduling policy: which job runs next, given the world. One job (= one session) at a time (see design.md:
/// memory, ANE contention). Cancelling cancels the whole session call; nothing partial is ever written.
enum TranscriptionSchedule {
    enum Decision: Equatable { case run(UUID), idle, wait(TranscriptionJobState.WaitReason), cancelRunning }
    /// Rules: recording active => cancelRunning (if one runs) else wait(.recordingInProgress);
    /// `model` (the after-recording model) not ready => wait(.modelNotReady(model)); else first `.queued`/`.waiting`
    /// job in FIFO order => run.
    static func next(jobs: [TranscriptionJob], recordingActive: Bool,
                     model: TranscriptionModel, modelReady: Bool) -> Decision {
        let running = jobs.contains { if case .running = $0.state { return true }; return false }
        if recordingActive { return running ? .cancelRunning : .wait(.recordingInProgress) }
        if !modelReady { return .wait(.modelNotReady(model)) }
        if running { return .idle }
        if let first = jobs.first(where: { $0.state.isPending }) { return .run(first.id) }
        return .idle
    }
}

/// Why a model cannot be deleted now, for the one that matters most. A recording or a job blocks every model, not just
/// the one it uses: that keeps the rule independent of which model a running load holds, and the app already refuses
/// to start a download while recording.
public enum ModelRemovalBlock: Error, Sendable, Equatable {
    case removing
    case installing
    /// A role's setting names the model.
    case chosen(live: Bool, after: Bool)
    case recording
    case transcribing
}

/// Tells the service when `load` finds the model missing, before rethrowing, with the model's install generation when
/// the load started.
private struct MissingModelReporter: LiveTranscriber {
    let wrapped: any LiveTranscriber
    let generation: @MainActor @Sendable () -> Int
    let missing: @MainActor @Sendable (Int) -> Void

    func identity(language: String) -> TranscriberIdentity { wrapped.identity(language: language) }
    var timesSegmentsWithinInput: Bool { wrapped.timesSegmentsWithinInput }
    func load() async throws {
        let started = await generation()
        do { try await wrapped.load() } catch TranscriberError.modelNotInstalled {
            await missing(started)
            throw TranscriberError.modelNotInstalled
        }
    }
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        try await wrapped.transcribe(samples, language: language)
    }
    func unload() async { await wrapped.unload() }
}

private extension TranscriptionJobState {
    var isPending: Bool { switch self { case .queued, .waiting: true; default: false } }
    var isRunning: Bool { if case .running = self { true } else { false } }
}

/// Owns every model's status, the job list and the whole session -> transcript.md pipeline.
/// UI surface: `status(of:)`, `size(of:)`, `hasFiles(of:)`, `jobs`, `enqueue`, `cancel`, `installModel`, `removalBlock(of:)`, `removeModel`,
/// `liveTranscriber(for:)`, `setRecordingActive`.
/// Everything else is hidden.
@MainActor @Observable
public final class TranscriptionService {
    private let voices: SpeakerSeparation?
    private let store: SessionStore
    private let engines: TranscriptionEngines
    private let liveModel: @MainActor () -> LiveModelChoice
    private let afterModel: @MainActor () -> TranscriptionModel
    private let language: @MainActor () -> String
    private let vocabulary: @MainActor () -> Vocabulary
    private var statuses: [TranscriptionModel: ModelStatus] = [:]
    private var filesOnDisk: [TranscriptionModel: Bool] = [:]
    public private(set) var jobs: [TranscriptionJob] = []
    /// Called once per job that saved its transcript and is still in `jobs`. Not called on failure, or when the user
    /// cancelled the job (it is removed even if the save had already committed).
    public var onTranscribed: (@MainActor (SessionRef, TranscriptionOrigin) -> Void)?
    private var recordingActive = false
    private var initialized = false
    private var statusTask: Task<Void, Never>?
    private var installs: [TranscriptionModel: Task<Void, Never>] = [:]
    private var installTokens: [TranscriptionModel: UUID] = [:]
    private var removals: [TranscriptionModel: Task<Void, any Error>] = [:]
    /// Per model, how many installs have ended.
    private var installGenerations: [TranscriptionModel: Int] = [:]
    private var worker: Task<Void, Never>?
    private var currentID: UUID?
    private var currentToken: UUID?
    private var removeWhenCancelled = false
    private var progress: TranscriptionProgress?

    public init(store: SessionStore, engines: TranscriptionEngines,
                liveModel: @escaping @MainActor () -> LiveModelChoice,
                afterModel: @escaping @MainActor () -> TranscriptionModel,
                language: @escaping @MainActor () -> String,
                vocabulary: @escaping @MainActor () -> Vocabulary = { .empty },
                voices: SpeakerSeparation? = nil) {
        self.voices = voices
        self.store = store; self.engines = engines
        self.liveModel = liveModel; self.afterModel = afterModel; self.language = language; self.vocabulary = vocabulary
        statusTask = Task { [weak self, engines] in
            var read: [TranscriptionModel: ModelStatus] = [:], files: [TranscriptionModel: Bool] = [:]
            for model in TranscriptionModel.allCases {
                read[model] = await engines[model].status()
                files[model] = await engines[model].hasFiles()
            }
            guard let self else { return }
            self.statuses = read; self.filesOnDisk = files; self.initialized = true
            self.schedule()
        }
        followAfterModel()
    }

    /// Jobs waiting for one model follow a new after-recording choice at once. `onChange` runs before the new value is
    /// readable, so the schedule runs on the next turn of the main actor.
    private func followAfterModel() {
        withObservationTracking { _ = afterModel() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.followAfterModel()
                self?.schedule()
            }
        }
    }

    /// Every model's status, read from disk at init. `.notInstalled` until that read finished.
    public func status(of model: TranscriptionModel) -> ModelStatus { statuses[model] ?? .notInstalled }

    public func size(of model: TranscriptionModel) -> ModelSize { engines[model].size }

    /// Whether the model's folder holds files, as read at launch and when an install or a removal ends. A model that is
    /// not installed can have some: what a removal cut short or a failed install left, which `removeModel` deletes.
    public func hasFiles(of model: TranscriptionModel) -> Bool { filesOnDisk[model] ?? false }

    /// The transcriber for one recording, or nil when the choice is off or its model is not ready.
    /// nil means the recording runs without a live transcript.
    public func liveTranscriber(for choice: LiveModelChoice) -> (any LiveTranscriber)? {
        guard case .model(let model) = choice, status(of: model) == .ready else { return nil }
        return MissingModelReporter(wrapped: engines[model].liveTranscriber(),
                                    generation: { [weak self] in self?.installGenerations[model, default: 0] ?? 0 },
                                    missing: { [weak self] generation in
                                        self?.modelFoundMissing(model, generation: generation)
                                        self?.schedule()
                                    })
    }

    /// From a live load, as a model used only for the live transcript has no job to report it, or from a job, with the
    /// model's install generation when it started. Not while the model installs, nor after an install that ended since:
    /// the install reports its own status.
    private func modelFoundMissing(_ model: TranscriptionModel, generation: Int) {
        guard installs[model] == nil, installGenerations[model, default: 0] == generation else { return }
        statuses[model] = .notInstalled
    }

    /// Idempotent: enqueueing a session that is already queued/running is a no-op; one that is `.transcribed` re-transcribes
    /// (that is the "re-transcribe" button) and replaces segments.json/transcript.md only on success.
    /// Synchronous: when it returns, `jobs` already holds the ref as `.queued` (or `.waiting`), so a caller that wants to
    /// wait (the DEBUG headless runner) observes `jobs` until that ref is `.done` or `.failed`.
    public func enqueue(_ ref: SessionRef, origin: TranscriptionOrigin = .manual) {
        if jobs.contains(where: { $0.id == ref.id && ($0.state.isPending || $0.state.isRunning) }) { return }
        jobs.removeAll { $0.id == ref.id }
        jobs.append(.init(ref: ref, state: .queued, origin: origin))
        schedule()
    }
    public func cancel(_ ref: SessionRef) {
        if currentID == ref.id {
            removeWhenCancelled = true
            worker?.cancel()
        } else {
            jobs.removeAll { $0.id == ref.id }
            schedule()
        }
    }
    /// Per model and idempotent: a call while that model installs waits for it; an installed model returns at once.
    /// Installing one model never holds back jobs of another.
    public func installModel(_ model: TranscriptionModel) async {
        await statusTask?.value
        // The removal re-reads the status when it ends, which would overwrite the one an install had just set.
        if let removal = removals[model] { _ = try? await removal.value }
        if let install = installs[model] { await install.value; return }
        guard status(of: model) != .ready else { return }
        let token = UUID(), engine = engines[model]
        installTokens[model] = token
        statuses[model] = .downloading(fraction: 0)
        let task = Task { [weak self] in
            let service = self
            let outcome: ModelStatus
            do {
                try await engine.install { [weak service] status in
                    guard let service else { return }
                    Task { @MainActor [weak service = service] in
                        guard service?.installTokens[model] == token else { return }
                        service?.statuses[model] = status
                    }
                }
                outcome = await engine.status()
            } catch { outcome = .failed(String(describing: error)) }
            let files = await engine.hasFiles()
            // With no suspension from here, a progress report still queued cannot overwrite the final status.
            self?.installTokens[model] = nil
            self?.statuses[model] = outcome
            self?.filesOnDisk[model] = files
            self?.installs[model] = nil
            self?.installGenerations[model, default: 0] += 1
            self?.schedule()
        }
        installs[model] = task
        schedule()
        await task.value
    }
    /// Why `removeModel` would refuse now, or nil when the model can go. The UI shows the reason beside the control.
    public func removalBlock(of model: TranscriptionModel) -> ModelRemovalBlock? {
        removals[model] != nil ? .removing : blockBesidesRemoval(of: model)
    }

    private func blockBesidesRemoval(of model: TranscriptionModel) -> ModelRemovalBlock? {
        if installs[model] != nil { return .installing }
        let live = liveModel() == .model(model), after = afterModel() == model
        if live || after { return .chosen(live: live, after: after) }
        if recordingActive { return .recording }
        if worker != nil { return .transcribing }
        return nil
    }

    /// Deletes the model's files. Throws the `ModelRemovalBlock` when it cannot be done now, or the engine's error.
    /// `removalBlock` reads `.removing` from the call to the end. The rules are checked again once the engine holds the
    /// slot: while it waited, a role may have chosen the model, or a recording or a job may have started. Until then the
    /// model keeps its status, as its files are all there. Once the files go it reads `.notInstalled`, so nothing starts
    /// to use it, and the engine's own status after.
    public func removeModel(_ model: TranscriptionModel) async throws {
        await statusTask?.value
        if let block = removalBlock(of: model) { throw block }
        let engine = engines[model]
        let removal = Task { [weak self] in
            var failure: (any Error)?
            do { try await engine.remove(check: { [weak self] in try await self?.confirmRemoval(of: model) }) }
            catch { failure = error }
            let status = await engine.status(), files = await engine.hasFiles()
            self?.statuses[model] = status
            self?.filesOnDisk[model] = files
            self?.removals[model] = nil
            self?.schedule()
            if let failure { throw failure }
        }
        removals[model] = removal
        try await removal.value
    }

    private func confirmRemoval(of model: TranscriptionModel) throws {
        if let block = blockBesidesRemoval(of: model) { throw block }
        statuses[model] = .notInstalled
    }

    /// Called by the composition root from RecordingController's phase hook.
    public func setRecordingActive(_ active: Bool) {
        recordingActive = active
        if active { worker?.cancel() }
        schedule()
    }

    private func schedule() {
        if worker != nil {
            if recordingActive { setPending(.waiting(.recordingInProgress)) }
            return
        }
        let model = afterModel()
        guard initialized, installs[model] == nil else { setPending(.waiting(.modelNotReady(model))); return }
        switch TranscriptionSchedule.next(jobs: jobs, recordingActive: recordingActive,
                                          model: model, modelReady: status(of: model) == .ready) {
        case .idle: break
        case .cancelRunning: worker?.cancel()
        case .wait(let reason): setPending(.waiting(reason))
        case .run(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
            let ref = jobs[index].ref, token = UUID(), generation = installGenerations[model, default: 0]
            jobs[index].state = .running(fraction: 0)
            currentID = id; currentToken = token; removeWhenCancelled = false
            worker = Task { [weak self] in await self?.run(ref, model: model, generation: generation, token: token) }
        }
    }

    private func setPending(_ state: TranscriptionJobState) {
        for index in jobs.indices where jobs[index].state.isPending { jobs[index].state = state }
    }

    /// A job finishes on the model it started with, even if the after-recording model is changed meanwhile.
    private func run(_ ref: SessionRef, model: TranscriptionModel, generation: Int, token: UUID) async {
        let engine = engines[model]
        let separate = voices?.enabled() == true
        do {
            try Task.checkCancellation()
            let meta = try await store.meta(of: ref)
            guard case .finished = meta.capture, !CaptureLease.isHeld(ref.folder.lock) else { throw CocoaError(.fileWriteNoPermission) }
            var audio = PerTrack<URL>(), durations = PerTrack<Double>(), statuses = PerTrack<TrackTranscriptionStatus>()
            for track in Track.allCases {
                guard let facts = meta.tracks[track]?.audio else { statuses[track] = .skippedNoAudio; continue }
                guard FileManager.default.fileExists(atPath: ref.folder.audio(track).path) else { throw CocoaError(.fileNoSuchFile) }
                if facts.isEffectivelySilent { statuses[track] = .skippedSilent; continue }
                audio[track] = ref.folder.audio(track); durations[track] = facts.durationSeconds
            }
            progress = TranscriptionProgress(durations: durations)
            // One read gives the hint the engine is offered and the rules the transcript is read with (ADR-0011), so the
            // folder keeps both as they were, whatever the vocabulary becomes during the run.
            let language = language(), snapshot = vocabulary(), approved = snapshot.hint
            // The recording's own words go first, so a prompt that is too long drops them before an approved term
            // (ADR-0013). Unreadable memos give none.
            let sessionTerms = SessionTerms.extract(event: meta.event, notes: (try? await store.notes(of: ref)) ?? [])
                .filter { !approved.contains($0) }
            let hint = sessionTerms + approved
            try Task.checkCancellation()
            var request = TranscribeRequest(audio: audio, language: language, hint: hint)
            var separation: VoiceSeparation?
            var turns: [SpeakerTurn] = []
            let separateFirst = separate && engine.cutsAtVoices && audio.remote != nil
            if separateFirst, let remote = audio.remote {
                (separation, turns) = try await separateVoices(in: remote, speakers: meta.remoteSpeakerCount)
                request.remoteTurns = turns
            }
            try Task.checkCancellation()
            let raw: PerTrack<[EngineSegmentDTO]>
            if audio.present.isEmpty { raw = .init() }
            else {
                raw = try await engine.transcribe(request) { [weak self] track, fraction in
                    Task { @MainActor [weak self] in self?.progressChanged(ref, token: token, track: track, fraction: fraction) }
                }
            }
            try Task.checkCancellation()
            var normalized = PerTrack<[EngineSegment]>()
            for (track, _) in audio.present {
                guard let result = raw[track] else { throw TranscriberError.engine("Missing output for \(track.rawValue)") }
                normalized[track] = EngineOutput.normalize(result, audioDuration: durations[track]!)
                statuses[track] = .transcribed
            }
            if separate, let remote = normalized.remote, !remote.isEmpty, let audio = audio.remote {
                if !separateFirst { (separation, turns) = try await separateVoices(in: audio, speakers: meta.remoteSpeakerCount) }
                let assigned = VoiceAssignment.assign(turns, to: remote)
                normalized.remote = zip(remote, assigned).map { segment, voice in
                    var segment = segment; segment.voice = voice; return segment
                }
            } else { separation = nil }
            let segments = try TimelineBuilder.build(tracks: normalized, offsets: SessionTimeline.offsets(of: meta.tracks))
            let file = SegmentsFile(schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: Date(),
                transcriber: engine.identity(for: request), tracks: statuses, segments: segments,
                hint: approved.isEmpty ? nil : approved, sessionTerms: sessionTerms.isEmpty ? nil : sessionTerms, voices: separation)
            try Task.checkCancellation()
            try await store.saveTranscription(ref, file, rules: snapshot.rules)
            // Cancellation after the store's commit boundary cannot turn a completed save back into queued work.
            finish(ref, token: token, state: .done, remove: removeWhenCancelled)
        } catch {
            let cancelled = Task.isCancelled
            if cancelled { finish(ref, token: token, state: .queued, remove: removeWhenCancelled) }
            else if (error as? TranscriberError) == .modelNotInstalled {
                modelFoundMissing(model, generation: generation)
                finish(ref, token: token, state: .queued)
            } else { finish(ref, token: token, state: .failed(String(describing: error))) }
        }
    }

    private func separateVoices(in audio: URL, speakers: Int?) async throws -> (VoiceSeparation?, [SpeakerTurn]) {
        guard let voices else { return (nil, []) }
        var separation = VoiceSeparation(separator: voices.separator.identity)
        do {
            try Task.checkCancellation()
            guard await voices.separator.status() == .ready else { throw TranscriberError.engine("声のモデルは未導入です") }
            separation.speakers = speakers
            let turns = try await voices.separator.turns(in: audio, speakers: speakers)
            try Task.checkCancellation()
            return (separation, turns)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? TranscriberError) == .cancelled {
                throw CancellationError()
            }
            let reason = if case TranscriberError.engine(let message) = error { message } else { String(describing: error) }
            separation.failure = reason
            Logger(subsystem: "as.ason.Kikimimi", category: "Voices").error("Voice separation failed: \(reason, privacy: .public)")
            return (separation, [])
        }
    }

    private func progressChanged(_ ref: SessionRef, token: UUID, track: Track, fraction: Double) {
        guard currentToken == token, worker?.isCancelled == false,
              let index = jobs.firstIndex(where: { $0.id == ref.id }), let value = progress?.update(track, fraction: fraction) else { return }
        jobs[index].state = .running(fraction: value)
    }

    private func finish(_ ref: SessionRef, token: UUID, state: TranscriptionJobState, remove: Bool = false) {
        guard currentToken == token else { return }
        var transcribed: TranscriptionOrigin?
        if remove { jobs.removeAll { $0.id == ref.id } }
        else if let index = jobs.firstIndex(where: { $0.id == ref.id }) {
            jobs[index].state = state
            if state == .done { transcribed = jobs[index].origin }
        }
        worker = nil; currentID = nil; currentToken = nil; progress = nil
        schedule()
        if let transcribed { onTranscribed?(ref, transcribed) }
    }

}
