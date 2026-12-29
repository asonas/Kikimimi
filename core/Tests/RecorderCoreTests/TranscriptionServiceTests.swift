import Foundation
import Observation
import Testing
@testable import RecorderCore

private let transcriptDate = Date(timeIntervalSince1970: 1000)
private let identity = TranscriberIdentity(engine: "fake", engineVersion: "1", model: "fake", language: "ja", chunking: "vad")
private let defaultOutput = PerTrack<[EngineSegmentDTO]>(
    me: [.init(start: 1, end: 2, text: "<|ja|> はい、\n藤原です。", avgLogprob: -0.2, noSpeechProb: 0.01, compressionRatio: 1)],
    remote: [.init(start: 0, end: 1, text: "お願いします。", avgLogprob: -0.3, noSpeechProb: 0.01, compressionRatio: 1)])

private func savedSegments(_ text: String) -> SegmentsFile {
    .init(schemaVersion: 1, createdAt: transcriptDate, transcriber: identity, tracks: .init(me: .transcribed),
          segments: [.init(id: "id", start: 0, end: 1, speaker: .me, text: text, avgLogprob: -0.2, noSpeechProb: 0, compressionRatio: 1)])
}

private func transcriptionRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func finalizedSession(_ store: SessionStore) async throws -> SessionRef {
    let (ref, lease) = try await store.create(.init(company: "Acme", remote: .allSystemAudio),
        mic: .mic(deviceUID: "uid", deviceName: "Mic", channel: 1, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    try await store.update(ref) {
        $0.capture = .finished(endedAt: transcriptDate.addingTimeInterval(5), reason: .user)
        $0.tracks.me?.firstSampleHostSeconds = 100.5
        $0.tracks.remote?.firstSampleHostSeconds = 100
        $0.tracks.me?.audio = .init(file: ref.folder.audio(.me).lastPathComponent, sampleRate: 48_000, frames: 192_000, peakDBFS: -6)
        $0.tracks.remote?.audio = .init(file: ref.folder.audio(.remote).lastPathComponent, sampleRate: 48_000, frames: 96_000, peakDBFS: -6)
    }
    for track in Track.allCases { try Data([1]).write(to: ref.folder.audio(track)) }
    lease.release()
    return ref
}

private actor FakeModels: ModelProvider {
    var ready: Bool
    /// An install leaves files even when it fails; a removal deletes them.
    var files: Bool
    var installs = 0
    var removals = 0
    var delay = false
    var failure = false
    var holdsRemoval = false
    /// The next `hasFiles` after an install waits for `releaseFiles`.
    var holdsFilesAfterInstall = false
    private var holdsFiles = false
    var gate: CheckedContinuation<Void, Never>?
    var removalGate: CheckedContinuation<Void, Never>?
    var filesGate: CheckedContinuation<Void, Never>?
    private var progress: (@Sendable (ModelStatus) -> Void)?
    init(ready: Bool = true, files: Bool? = nil) { self.ready = ready; self.files = files ?? ready }
    nonisolated let size = ModelSize(downloadBytes: 1_000, diskBytes: 500)
    func status() async -> ModelStatus { ready ? .ready : .notInstalled }
    func hasFiles() async -> Bool {
        if holdsFiles { holdsFiles = false; await withCheckedContinuation { filesGate = $0 } }
        return files
    }
    func configure(delay: Bool = false, failure: Bool = false, holdsRemoval: Bool = false, holdsFilesAfterInstall: Bool = false) {
        self.delay = delay; self.failure = failure; self.holdsRemoval = holdsRemoval
        self.holdsFilesAfterInstall = holdsFilesAfterInstall
    }
    func release() { gate?.resume(); gate = nil }
    func releaseRemoval() { removalGate?.resume(); removalGate = nil }
    func releaseFiles() { filesGate?.resume(); filesGate = nil }
    /// A report the last install sent that reaches the service only now.
    func reportLate(_ status: ModelStatus) { progress?(status) }
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        installs += 1
        self.progress = progress
        holdsFiles = holdsFilesAfterInstall
        files = true
        progress(.downloading(fraction: 0.5))
        if delay { await withCheckedContinuation { gate = $0 } }
        progress(.optimizing)
        if failure { throw TranscriberError.engine("install failed") }
        ready = true
        progress(.ready)
    }
    /// `holdsRemoval` stands for waiting for the slot.
    func remove(check: @Sendable () async throws -> Void) async throws {
        removals += 1
        if holdsRemoval { await withCheckedContinuation { removalGate = $0 } }
        try await check()
        ready = false; files = false
    }
}

private actor FakeSessionTranscriber: Transcriber {
    let model: String
    var requests: [TranscribeRequest] = []
    var output = defaultOutput
    var failure: TranscriberError?
    var blocks = false
    var ignoresCancellation = false
    var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    var callbacks: [Int: @Sendable (Track, Double) -> Void] = [:]
    var active = 0
    var maxActive = 0
    init(model: String = "fake") { self.model = model }
    nonisolated func identity(language: String) -> TranscriberIdentity {
        .init(engine: "fake", engineVersion: "1", model: model, language: language, chunking: "vad")
    }
    func configure(blocks: Bool = false, ignoresCancellation: Bool = false, failure: TranscriberError? = nil,
                   output: PerTrack<[EngineSegmentDTO]> = defaultOutput) {
        self.blocks = blocks; self.ignoresCancellation = ignoresCancellation; self.failure = failure; self.output = output
    }
    func release(_ call: Int) { gates.removeValue(forKey: call)?.resume() }
    func emit(_ call: Int, _ track: Track, _ fraction: Double) { callbacks[call]?(track, fraction) }
    func transcribe(_ request: TranscribeRequest, progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        requests.append(request)
        let call = requests.count, ignore = ignoresCancellation
        callbacks[call] = progress
        active += 1; maxActive = max(maxActive, active)
        defer { active -= 1 }
        if blocks {
            await withTaskCancellationHandler {
                await withCheckedContinuation { gates[call] = $0 }
            } onCancel: {
                if !ignore { Task { await self.release(call) } }
            }
        }
        if !ignore { try Task.checkCancellation() }
        if let failure { throw failure }
        return output
    }
}

actor StubLiveTranscriber: LiveTranscriber {
    nonisolated func identity(language: String) -> TranscriberIdentity {
        .init(engine: "stub", engineVersion: nil, model: "stub", language: language, chunking: "utterance")
    }
    nonisolated var timesSegmentsWithinInput: Bool { false }
    func load() async throws {}
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] { [] }
    func unload() async {}
}

private struct NamedLiveTranscriber: LiveTranscriber {
    let model: String
    var failure: TranscriberError?
    var timesSegmentsWithinInput = false
    func identity(language: String) -> TranscriberIdentity {
        .init(engine: "fake", engineVersion: "1", model: model, language: language, chunking: "utterance")
    }
    func load() async throws { if let failure { throw failure } }
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] { [] }
    func unload() async {}
}

/// Joins the session fake and the model fake into one engine.
private struct FakeEngine: TranscriptionEngine {
    let session: FakeSessionTranscriber
    let models: FakeModels
    /// What the live transcriber's `load` throws.
    var liveFailure: TranscriberError?
    var liveTimesSegments = false
    var cutsAtVoices = false
    var size: ModelSize { models.size }
    func identity(language: String) -> TranscriberIdentity { session.identity(language: language) }
    func identity(for request: TranscribeRequest) -> TranscriberIdentity {
        var identity = identity(language: request.language)
        if cutsAtVoices { identity.chunking = request.remoteTurns.isEmpty ? "empty-turns" : "voice-turns" }
        return identity
    }
    func transcribe(_ request: TranscribeRequest,
                    progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        try await session.transcribe(request, progress: progress)
    }
    func status() async -> ModelStatus { await models.status() }
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws { try await models.install(progress: progress) }
    func remove(check: @Sendable () async throws -> Void) async throws { try await models.remove(check: check) }
    func hasFiles() async -> Bool { await models.hasFiles() }
    func liveTranscriber() -> any LiveTranscriber {
        NamedLiveTranscriber(model: session.model, failure: liveFailure, timesSegmentsWithinInput: liveTimesSegments)
    }
}

/// Whisper runs on `session` and `models`; every other model is not installed.
@MainActor private func makeService(_ store: SessionStore, _ session: FakeSessionTranscriber,
                                    _ models: FakeModels = FakeModels(),
                                    vocabulary: @escaping @MainActor () -> Vocabulary = { .empty }) -> TranscriptionService {
    makeService(store, engines: [.whisperTurbo: FakeEngine(session: session, models: models)], after: AfterChoice(.whisperTurbo),
                vocabulary: vocabulary)
}

/// A model missing from `engines` is not installed.
@MainActor private func makeService(_ store: SessionStore, engines: [TranscriptionModel: FakeEngine], after: AfterChoice,
                                    vocabulary: @escaping @MainActor () -> Vocabulary = { .empty }) -> TranscriptionService {
    TranscriptionService(store: store, engines: .init { model in
        engines[model] ?? FakeEngine(session: FakeSessionTranscriber(model: model.rawValue), models: FakeModels(ready: false))
    }, liveModel: { after.live }, afterModel: { after.model }, language: { "ja" }, vocabulary: vocabulary)
}

/// The role settings, observable as the app's settings are. `model` is the after-recording one; live is off unless set.
@MainActor @Observable private final class AfterChoice {
    var model: TranscriptionModel
    var live = LiveModelChoice.off
    init(_ model: TranscriptionModel) { self.model = model }
}

@MainActor private func waitFor(_ condition: @MainActor () async -> Bool) async {
    for _ in 0..<20000 { if await condition() { return }; await Task.yield() }
    Issue.record("transcription did not reach expected state")
}

@MainActor private func jobState(_ service: TranscriptionService, _ ref: SessionRef) -> TranscriptionJobState? {
    service.jobs.first { $0.id == ref.id }?.state
}

private actor FakeSpeakerSeparator: SpeakerSeparator {
    nonisolated let identity = VoiceSeparatorIdentity(engine: "fake", engineVersion: nil, model: "voices")
    nonisolated let size = ModelSize(downloadBytes: 1, diskBytes: 1)
    var statusCalls = 0, turnCalls = 0, installs = 0
    var speakerCounts: [Int?] = []
    var ready: Bool
    let failure: Bool
    let blocks: Bool
    var gate: CheckedContinuation<Void, Never>?
    var lateProgress: (@Sendable (ModelStatus) -> Void)?
    init(ready: Bool = true, failure: Bool = false, blocks: Bool = false) {
        self.ready = ready; self.failure = failure; self.blocks = blocks
    }
    func status() async -> ModelStatus { statusCalls += 1; return ready ? .ready : .notInstalled }
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        installs += 1; lateProgress = progress
        if blocks { await withCheckedContinuation { gate = $0 } }
        if failure { throw TranscriberError.engine("install failure") }
        ready = true
    }
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn] {
        turnCalls += 1
        speakerCounts.append(speakers)
        if blocks { await withCheckedContinuation { gate = $0 } }
        if failure { throw TranscriberError.engine("separation failure") }
        return [.init(start: 0, end: 2, voice: 9)]
    }
    func release() { gate?.resume(); gate = nil }
    func reportLate() { lateProgress?(.downloading(fraction: 0.1)) }
}

@Test(arguments: ["off", "ready", "missing", "failure"], [false, true])
@MainActor func voiceSeparationJobOutcomes(_ outcome: String, _ cuts: Bool) async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator(ready: outcome != "missing", failure: outcome == "failure")
    let ref = try await finalizedSession(store)
    let voices = SpeakerSeparation(separator: separator, enabled: { outcome != "off" })
    let engine = FakeEngine(session: FakeSessionTranscriber(model: "test"), models: FakeModels(), cutsAtVoices: cuts)
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    var notified = false
    service.onTranscribed = { _, _ in notified = true }
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    #expect(notified)
    let file = try #require(try await store.segments(of: ref))
    let text = try String(contentsOf: ref.folder.transcript, encoding: .utf8)
    if outcome == "off" {
        #expect(await separator.statusCalls == 0)
        #expect(await separator.turnCalls == 0)
        #expect(await separator.installs == 0)
        #expect(file.voices == nil && file.segments.allSatisfy { $0.voice == nil })
        let saved = try String(contentsOf: ref.folder.segments, encoding: .utf8)
        #expect(!saved.contains("voice") && !text.contains("相手A"))
    } else if outcome == "ready" {
        #expect(file.voices?.failure == nil && file.segments.first { $0.speaker == .remote }?.voice == 0)
        #expect(text.contains("相手A"))
    } else {
        #expect(file.voices?.failure != nil && file.segments.allSatisfy { $0.voice == nil })
        #expect(!text.contains("相手A"))
    }
    #expect(await separator.installs == 0)
    let request = try #require(await engine.session.requests.first)
    #expect(request.remoteTurns == (cuts && outcome == "ready" ? [.init(start: 0, end: 2, voice: 9)] : []))
    #expect(file.transcriber == engine.identity(for: request))
}

@Test(arguments: [false, true], [false, true])
@MainActor func remoteSpeakerCountIsPassedAndCanBeReplacedOnRerun(_ cuts: Bool, _ hasEvent: Bool) async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator()
    let ref = try await finalizedSession(store)
    if hasEvent {
        try await store.update(ref) { meta in
            meta.event = SessionEvent(title: "面談", start: transcriptDate, end: transcriptDate,
                meetingURL: nil, calendarTitle: "仕事", attendees: ["本人", "相手"])
        }
    }
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let engine = FakeEngine(session: FakeSessionTranscriber(), models: FakeModels(), cutsAtVoices: cuts)
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    var expectedCounts: [Int?] = []
    for selected in [nil, 3, 0] as [Int?] {
        if let selected { try await store.saveRemoteSpeakers(ref, selected) }
        let expected: Int? = selected == 0 ? nil : (selected ?? (hasEvent ? 1 : nil))
        expectedCounts.append(expected)
        service.enqueue(ref)
        await waitFor { jobState(service, ref) == .done }
        let file = try #require(try await store.segments(of: ref))
        #expect(file.voices?.speakers == expected)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: ref.folder.segments)) as? [String: Any])
        let savedVoices = try #require(json["voices"] as? [String: Any])
        if let expected { #expect(savedVoices["speakers"] as? Int == expected) }
        else { #expect(savedVoices["speakers"] == nil) }
        #expect(await separator.speakerCounts == expectedCounts)
    }
}

@Test(arguments: [false, true], [false, true])
@MainActor func speakerCountProvenanceRequiresAnAttempt(_ cuts: Bool, _ missing: Bool) async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator(ready: !missing, failure: !missing)
    let ref = try await finalizedSession(store)
    try await store.saveRemoteSpeakers(ref, 3)
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let engine = FakeEngine(session: FakeSessionTranscriber(), models: FakeModels(), cutsAtVoices: cuts)
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    let file = try #require(try await store.segments(of: ref))
    #expect(file.voices?.failure != nil)
    #expect(file.voices?.speakers == (missing ? nil : 3))
    #expect(await separator.speakerCounts == (missing ? [] : [3]))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: ref.folder.segments)) as? [String: Any])
    let savedVoices = try #require(json["voices"] as? [String: Any])
    if missing { #expect(savedVoices["speakers"] == nil) }
    else { #expect(savedVoices["speakers"] as? Int == 3) }
}

@Test(arguments: [false, true]) @MainActor func emptyRemoteOutputDoesNotRecordVoices(_ cuts: Bool) async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator()
    let ref = try await finalizedSession(store), session = FakeSessionTranscriber()
    await session.configure(output: .init(me: defaultOutput.me, remote: [
        .init(start: 0, end: 1, text: " <|ja|> ", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)]))
    let engine = FakeEngine(session: session, models: FakeModels(), cutsAtVoices: cuts)
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    let file = try #require(try await store.segments(of: ref))
    #expect(file.voices == nil)
    #expect(await separator.turnCalls == (cuts ? 1 : 0))
}

@Test @MainActor func requestIdentityIsSavedWithoutAudio() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator()
    let ref = try await finalizedSession(store), session = FakeSessionTranscriber()
    try await store.update(ref) { meta in
        for track in Track.allCases { meta.tracks[track]?.audio = nil }
    }
    let engine = FakeEngine(session: session, models: FakeModels(), cutsAtVoices: true)
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    let file = try #require(try await store.segments(of: ref))
    #expect(file.transcriber.chunking == "empty-turns")
    #expect(file.voices == nil)
    #expect(await separator.turnCalls == 0)
    #expect(await session.requests.isEmpty)
}

@Test(arguments: [false, true], [false, true])
@MainActor func cancelledVoiceSeparationDoesNotSavePartialTranscription(_ recording: Bool, _ cuts: Bool) async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), separator = FakeSpeakerSeparator(blocks: true)
    let ref = try await finalizedSession(store)
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let engine = FakeEngine(session: FakeSessionTranscriber(model: "test"), models: FakeModels(), cutsAtVoices: cuts)
    let service = TranscriptionService(store: store, engines: .init { _ in engine }, liveModel: { .off },
        afterModel: { .whisperTurbo }, language: { "ja" }, voices: voices)
    var notified = false; service.onTranscribed = { _, _ in notified = true }
    service.enqueue(ref)
    await waitFor { await separator.gate != nil }
    #expect(await engine.session.requests.count == (cuts ? 0 : 1))
    if recording { service.setRecordingActive(true) }
    else { service.cancel(ref) }
    await separator.release()
    if recording {
        await waitFor { jobState(service, ref) == .waiting(.recordingInProgress) }
        service.cancel(ref)
    } else { await waitFor { service.jobs.isEmpty } }
    #expect(try await store.segments(of: ref) == nil && !notified)
    #expect(await engine.session.requests.count == (cuts ? 0 : 1))
}

@Test @MainActor func voiceInstallationIsSharedAndLateProgressCannotOverwriteReady() async throws {
    let separator = FakeSpeakerSeparator(ready: false, blocks: true)
    let voices = SpeakerSeparation(separator: separator, enabled: { true })
    let first = Task { await voices.install() }
    await waitFor { await separator.gate != nil }
    let second = Task { await voices.install() }
    await Task.yield()
    await separator.release()
    await first.value; await second.value
    await separator.reportLate()
    for _ in 0..<20 { await Task.yield() }
    #expect(voices.status == .ready && separator.size.downloadBytes == 1)
    #expect(await separator.installs == 1)
}

@Test func transcriptionScheduleTruthTable() {
    let ref = SessionRef(id: UUID(), folder: .init(url: URL(fileURLWithPath: "/tmp/schedule")))
    let states: [[TranscriptionJobState]] = [[], [.queued], [.waiting(.modelNotReady(.whisperTurbo))], [.running(fraction: 0.5)], [.failed("bad"), .done], [.done, .queued]]
    for states in states {
        let jobs = states.map { TranscriptionJob(ref: ref, state: $0) }
        for recording in [false, true] {
            for ready in [false, true] {
                let actual = TranscriptionSchedule.next(jobs: jobs, recordingActive: recording, model: .whisperTurbo, modelReady: ready)
                let hasRunning = states.contains { if case .running = $0 { true } else { false } }
                let hasPending = states.contains { switch $0 { case .queued, .waiting: true; default: false } }
                let expected: TranscriptionSchedule.Decision
                if recording { expected = hasRunning ? .cancelRunning : .wait(.recordingInProgress) }
                else if !ready { expected = .wait(.modelNotReady(.whisperTurbo)) }
                else if hasRunning { expected = .idle }
                else { expected = hasPending ? .run(ref.id) : .idle }
                #expect(actual == expected)
            }
        }
    }
}

@Test @MainActor func transcriptionEnqueueIsVisibleSynchronouslyAndNoAutomaticEnqueueOccurs() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(), models = FakeModels(ready: false)
    let service = makeService(store, engine, models)
    await waitFor { service.status(of: .whisperTurbo) == .notInstalled }
    #expect(service.jobs.isEmpty)
    service.enqueue(ref)
    #expect(service.jobs.count == 1)
    #expect(jobState(service, ref) == .waiting(.modelNotReady(.whisperTurbo)))
    service.enqueue(ref)
    #expect(service.jobs.count == 1)
    #expect(await engine.requests.isEmpty)
}

@Test @MainActor func transcriptionNormalizesMergesAndSavesWholeSession() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber()
    let service = makeService(store, engine)
    service.enqueue(ref)
    #expect(service.jobs.first?.id == ref.id)
    await waitFor { jobState(service, ref) == .done }
    let file = try #require(try await store.segments(of: ref))
    #expect(file.tracks == .init(me: .transcribed, remote: .transcribed))
    #expect(file.segments.map(\.speaker) == [.remote, .me])
    #expect(file.segments.map(\.start) == [0, 1.5])
    #expect(file.segments.last?.text == "はい、 藤原です。")
    #expect(file.transcriber == identity)
    #expect(file.hint == nil)
    #expect(file.sessionTerms == nil)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("[00:00:01 自分] はい、 藤原です。"))
    #expect(await engine.requests.count == 1)
    #expect(await engine.requests.first?.hint == [])
}

private func entry(_ term: String, updated seconds: Double) -> VocabularyEntry {
    .init(id: UUID(), term: term, heard: [], note: nil, session: nil,
          addedAt: Date(timeIntervalSince1970: seconds), updatedAt: Date(timeIntervalSince1970: seconds))
}

@Test @MainActor func transcriptionOffersTheVocabularyFromJobStartAndRecordsIt() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber()
    await engine.configure(blocks: true)
    var vocabulary = Vocabulary(entries: [entry("きなりす", updated: 20), entry("Kikimimi", updated: 10)])
    let service = makeService(store, engine, vocabulary: { vocabulary })
    service.enqueue(ref)
    await waitFor { await engine.requests.count == 1 }
    vocabulary = Vocabulary(entries: vocabulary.entries + [entry("WhisperKit", updated: 30)])
    await engine.release(1)
    await waitFor { jobState(service, ref) == .done }
    #expect(await engine.requests.first?.hint == ["Kikimimi", "きなりす"])
    #expect(try await store.segments(of: ref)?.hint == ["Kikimimi", "きなりす"])
}

// WhisperKit keeps the end of a prompt that is too long, so the approved terms come last and the meeting's own words,
// which nobody checked, are what it drops first. A word the vocabulary already has is offered once, as approved.
@Test @MainActor func transcriptionOffersTheMeetingsWordsBeforeTheVocabularyAndRecordsThemApart() async throws {
    for unreadableMemos in [false, true] {
        let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root), ref = try await finalizedSession(store)
        try await store.update(ref) {
            $0.event = SessionEvent(title: "Tsukimino 面接", start: transcriptDate, end: transcriptDate,
                                    meetingURL: nil, calendarTitle: "Calendar", attendees: ["月見野 ひかり"])
        }
        if unreadableMemos {
            try FileManager.default.createDirectory(at: ref.folder.notes, withIntermediateDirectories: false)
        } else {
            try await store.appendNote(ref, SessionNote(kind: .url(try #require(URL(string: "https://acme.com/design")))))
            try await store.appendNote(ref, SessionNote(kind: .memo("Kikimimi")))
        }
        let engine = FakeSessionTranscriber()
        let vocabulary = Vocabulary(entries: [entry("kinari", updated: 20), entry("Kikimimi", updated: 10)])
        let service = makeService(store, engine, vocabulary: { vocabulary })
        service.enqueue(ref)
        await waitFor { jobState(service, ref) == .done }
        let sessionTerms = unreadableMemos ? ["月見野 ひかり", "Tsukimino"] : ["acme", "design", "月見野 ひかり", "Tsukimino"]
        #expect(await engine.requests.first?.hint == sessionTerms + ["Kikimimi", "kinari"])
        let file = try #require(try await store.segments(of: ref))
        #expect(file.hint == ["Kikimimi", "kinari"])
        #expect(file.sessionTerms == sessionTerms)
    }
}

// A word approved while the job runs is left out with the hint, and the transcript tab offers to apply it afterwards.
@Test @MainActor func transcriptionReadsItsTranscriptWithTheRulesFromJobStart() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber()
    await engine.configure(blocks: true)
    let at = Date(timeIntervalSince1970: 10)
    var vocabulary = Vocabulary(entries: [.init(id: UUID(), term: "富士原", heard: ["藤原"], note: nil, session: nil, addedAt: at, updatedAt: at)])
    let service = makeService(store, engine, vocabulary: { vocabulary })
    service.enqueue(ref)
    await waitFor { await engine.requests.count == 1 }
    vocabulary = Vocabulary(entries: vocabulary.entries
        + [.init(id: UUID(), term: "Onegai", heard: ["お願い"], note: nil, session: nil, addedAt: at, updatedAt: at)])
    await engine.release(1)
    await waitFor { jobState(service, ref) == .done }
    #expect(try await store.transcriptLines(of: ref)?.map(\.text) == ["お願いします。", "はい、 富士原です。"])
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("[00:00:01 自分] はい、 富士原です。"))
    #expect(try await store.vocabularyIsBehind(ref, current: vocabulary.rules))
}

@Test @MainActor func transcriptionSkipsSilentAndMissingTracksWithoutCallingEngine() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.update(ref) { $0.tracks.me?.audio?.peakDBFS = -70; $0.tracks.remote?.audio = nil }
    let engine = FakeSessionTranscriber()
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    let file = try #require(try await store.segments(of: ref))
    #expect(file.tracks == .init(me: .skippedSilent, remote: .skippedNoAudio))
    #expect(file.segments.isEmpty)
    #expect(await engine.requests.isEmpty)
}

@Test @MainActor func transcriptionOnlyRequestsNonsilentPresentTrack() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.update(ref) { $0.tracks.me?.audio?.peakDBFS = -80 }
    let engine = FakeSessionTranscriber()
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    let request = try #require(await engine.requests.first)
    #expect(request.audio == .init(remote: ref.folder.audio(.remote)))
    #expect(try await store.segments(of: ref)?.tracks == .init(me: .skippedSilent, remote: .transcribed))
}

@Test @MainActor func transcriptionProgressIsWeightedAndMonotone() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(); await engine.configure(blocks: true)
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { await engine.gates[1] != nil }
    await engine.emit(1, .remote, 0.5)
    await waitFor { jobState(service, ref) == .running(fraction: 1.0 / 6) }
    await engine.emit(1, .me, 1)
    await waitFor {
        if case .running(let value) = jobState(service, ref) { return abs(value - 5.0 / 6) < 0.0001 }; return false
    }
    await engine.emit(1, .remote, .nan); await engine.emit(1, .me, 0)
    await engine.release(1)
    await waitFor { jobState(service, ref) == .done }
}

@Test @MainActor func transcriptionRecordingPreemptionWaitsForCancellationAndPreservesFIFO() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), first = try await finalizedSession(store), second = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(); await engine.configure(blocks: true, ignoresCancellation: true)
    let service = makeService(store, engine)
    service.enqueue(first); service.enqueue(second)
    await waitFor { await engine.gates[1] != nil }
    service.setRecordingActive(true)
    await engine.release(1)
    await waitFor { jobState(service, first) == .waiting(.recordingInProgress) }
    #expect(service.jobs.map(\.id) == [first.id, second.id])
    #expect(!FileManager.default.fileExists(atPath: first.folder.segments.path))
    #expect(!FileManager.default.fileExists(atPath: first.folder.transcript.path))
    #expect(await engine.requests.count == 1)
    service.setRecordingActive(false)
    await waitFor { await engine.gates[2] != nil }
    #expect(await engine.requests[1].audio.me == first.folder.audio(.me))
    await engine.emit(1, .me, 1) // A late callback from the cancelled generation must not affect this run.
    await engine.emit(2, .remote, 0.5)
    await waitFor { jobState(service, first) == .running(fraction: 1.0 / 6) }
    await engine.release(2)
    await waitFor { await engine.gates[3] != nil }
    #expect(await engine.requests[2].audio.me == second.folder.audio(.me))
    await engine.release(3)
    await waitFor { jobState(service, second) == .done }
    #expect(await engine.maxActive == 1)
}

@Test @MainActor func transcriptionReportsOnlySavedTranscriptsWithTheirOrigin() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root)
    let recorded = try await finalizedSession(store), retried = try await finalizedSession(store)
    let failed = try await finalizedSession(store), cancelled = try await finalizedSession(store)
    let engine = FakeSessionTranscriber()
    let service = makeService(store, engine)
    var reports: [(UUID, TranscriptionOrigin)] = []
    service.onTranscribed = { reports.append(($0.id, $1)) }

    service.enqueue(recorded, origin: .newRecording); service.enqueue(retried)
    await waitFor { jobState(service, recorded) == .done && jobState(service, retried) == .done }
    #expect(reports.map(\.0) == [recorded.id, retried.id])
    #expect(reports.map(\.1) == [.newRecording, .manual])

    await engine.configure(failure: .engine("fake failure"))
    service.enqueue(failed, origin: .newRecording)
    await waitFor { if case .failed = jobState(service, failed) { return true }; return false }
    await engine.configure(blocks: true)
    service.enqueue(cancelled, origin: .newRecording)
    await waitFor { await engine.gates[4] != nil }
    service.cancel(cancelled)
    await waitFor { jobState(service, cancelled) == nil }
    #expect(reports.count == 2)
}

@Test @MainActor func transcriptionManualCancelRemovesRunningAndQueuedJobsWithoutFiles() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), first = try await finalizedSession(store), second = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(); await engine.configure(blocks: true)
    let service = makeService(store, engine)
    service.enqueue(first); service.enqueue(second)
    await waitFor { await engine.gates[1] != nil }
    service.cancel(second); service.cancel(first)
    await waitFor { service.jobs.isEmpty }
    #expect(await engine.requests.count == 1)
    #expect(!FileManager.default.fileExists(atPath: first.folder.segments.path))
}

@Test @MainActor func transcriptionFailurePreservesPreviousFilesAndRequiresExplicitRetry() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments), markdown = try Data(contentsOf: ref.folder.transcript)
    let engine = FakeSessionTranscriber(); await engine.configure(failure: .engine("fake failure"))
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { if case .failed = jobState(service, ref) { return true }; return false }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
    #expect(try Data(contentsOf: ref.folder.transcript) == markdown)
    service.setRecordingActive(false)
    #expect(await engine.requests.count == 1)
    await engine.configure()
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == markdown)
}

@Test @MainActor func transcriptionMissingModelWaitsAndInstallResumesOnce() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(), models = FakeModels(ready: false)
    await models.configure(delay: true)
    let service = makeService(store, engine, models)
    service.enqueue(ref)
    #expect(jobState(service, ref) == .waiting(.modelNotReady(.whisperTurbo)))
    let install = Task { await service.installModel(.whisperTurbo) }
    await waitFor { await models.gate != nil }
    let duplicate = Task { await service.installModel(.whisperTurbo) }
    #expect(await engine.requests.isEmpty)
    await models.release(); await install.value; await duplicate.value
    await waitFor { jobState(service, ref) == .done }
    #expect(await models.installs == 1)
    await service.installModel(.whisperTurbo)
    #expect(await models.installs == 1)
}

// nil means the recording runs without a live transcript. Off stays off even when the model is ready, and a model that
// failed to install gives none; only an installed model gives one.
@Test @MainActor func liveTranscriberIsNilWhenOffOrNotReady() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root)
    let models = FakeModels(ready: false)
    let service = makeService(store, FakeSessionTranscriber(), models)
    await models.configure(failure: true)
    await service.installModel(.whisperTurbo)
    guard case .failed = service.status(of: .whisperTurbo) else { Issue.record("expected install failure"); return }
    #expect(service.liveTranscriber(for: .model(.whisperTurbo)) == nil)
    await models.configure()
    await service.installModel(.whisperTurbo)
    #expect(service.status(of: .whisperTurbo) == .ready)
    #expect(service.liveTranscriber(for: .model(.whisperTurbo)) != nil)
    #expect(service.liveTranscriber(for: .off) == nil)
}

// A progress report can reach the service after the install failed, while it reads which files are left. The failure
// stays, so the retry is offered.
@Test @MainActor func aLateProgressReportLeavesTheFailedInstall() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let models = FakeModels(ready: false)
    await models.configure(failure: true, holdsFilesAfterInstall: true)
    let service = makeService(SessionStore(root: root), FakeSessionTranscriber(), models)
    let install = Task { await service.installModel(.whisperTurbo) }
    await waitFor { await models.filesGate != nil }
    await models.reportLate(.downloading(fraction: 0.9))
    await waitFor { service.status(of: .whisperTurbo) == .downloading(fraction: 0.9) }
    await models.releaseFiles()
    await install.value
    guard case .failed = service.status(of: .whisperTurbo) else {
        Issue.record("expected the install failure, got \(service.status(of: .whisperTurbo))"); return
    }
}

// MARK: - Two models

@Test @MainActor func afterRecordingJobRunsOnTheAfterModelAndSavesItsProvenance() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let whisper = FakeSessionTranscriber(model: "whisper"), nano = FakeSessionTranscriber(model: "nano")
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: whisper, models: FakeModels()),
                                               .cohereNano: FakeEngine(session: nano, models: FakeModels())],
                              after: AfterChoice(.cohereNano))
    service.enqueue(ref)
    await waitFor { jobState(service, ref) == .done }
    #expect(try await store.segments(of: ref)?.transcriber.model == "nano")
    #expect(await nano.requests.count == 1)
    #expect(await whisper.requests.isEmpty)
}

@Test @MainActor func aJobFinishesOnTheModelItStartedWithWhenTheChoiceChanges() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let whisper = FakeSessionTranscriber(model: "whisper"), nano = FakeSessionTranscriber(model: "nano")
    await nano.configure(blocks: true)
    let after = AfterChoice(.cohereNano)
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: whisper, models: FakeModels()),
                                               .cohereNano: FakeEngine(session: nano, models: FakeModels())], after: after)
    service.enqueue(ref)
    await waitFor { await nano.gates[1] != nil }
    after.model = .whisperTurbo
    for _ in 0..<100 { await Task.yield() }
    await nano.release(1)
    await waitFor { jobState(service, ref) == .done }
    #expect(try await store.segments(of: ref)?.transcriber.model == "nano")
    #expect(await whisper.requests.isEmpty)
}

@Test @MainActor func liveTranscriberComesFromTheChosenModelOnlyWhenItIsInstalled() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let service = makeService(SessionStore(root: root),
                              engines: [.whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels())],
                              after: AfterChoice(.whisperTurbo))
    await waitFor { service.status(of: .whisperTurbo) == .ready }
    #expect(service.liveTranscriber(for: .model(.whisperTurbo))?.identity(language: "ja").model == "whisper")
    #expect(service.liveTranscriber(for: .model(.cohereNano)) == nil)
}

// Whether a recording rewrites its recent lines follows the chosen model's engine
@Test @MainActor func liveTranscriberTellsWhetherItsModelTimesSegmentsWithinItsInput() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let service = makeService(SessionStore(root: root), engines: [
        .whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels(), liveTimesSegments: true),
        .cohereNano: FakeEngine(session: FakeSessionTranscriber(model: "nano"), models: FakeModels(), liveTimesSegments: false),
    ], after: AfterChoice(.whisperTurbo))
    await waitFor { service.status(of: .whisperTurbo) == .ready && service.status(of: .cohereNano) == .ready }
    #expect(service.liveTranscriber(for: .model(.whisperTurbo))?.timesSegmentsWithinInput == true)
    #expect(service.liveTranscriber(for: .model(.cohereNano))?.timesSegmentsWithinInput == false)
}

// Another installed model does not stand in for the chosen one. Installing it, even asked twice, downloads once and runs
// the job once, on that model.
@Test @MainActor func aJobWaitsForTheAfterModelAndRunsOnceItIsInstalled() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let whisper = FakeSessionTranscriber(model: "whisper"), nano = FakeSessionTranscriber(model: "nano")
    let nanoModels = FakeModels(ready: false)
    await nanoModels.configure(delay: true)
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: whisper, models: FakeModels()),
                                               .cohereNano: FakeEngine(session: nano, models: nanoModels)],
                              after: AfterChoice(.cohereNano))
    await waitFor { service.status(of: .whisperTurbo) == .ready }
    service.enqueue(ref)
    #expect(jobState(service, ref) == .waiting(.modelNotReady(.cohereNano)))
    let install = Task { await service.installModel(.cohereNano) }
    await waitFor { await nanoModels.gate != nil }
    let duplicate = Task { await service.installModel(.cohereNano) }
    #expect(await nano.requests.isEmpty)
    await nanoModels.release(); await install.value; await duplicate.value
    await waitFor { jobState(service, ref) == .done }
    #expect(await nanoModels.installs == 1)
    #expect(await nano.requests.count == 1)
    #expect(await whisper.requests.isEmpty)
}

@Test @MainActor func switchingTheAfterModelToAnInstalledOneRunsTheWaitingJobAtOnce() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let whisper = FakeSessionTranscriber(model: "whisper")
    let after = AfterChoice(.cohereNano)
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: whisper, models: FakeModels())], after: after)
    await waitFor { service.status(of: .whisperTurbo) == .ready }
    service.enqueue(ref)
    #expect(jobState(service, ref) == .waiting(.modelNotReady(.cohereNano)))
    after.model = .whisperTurbo
    await waitFor { jobState(service, ref) == .done }
    #expect(try await store.segments(of: ref)?.transcriber.model == "whisper")
}

@Test @MainActor func aModelFoundMissingInAJobGoesBackToNotInstalledAlone() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let nano = FakeSessionTranscriber(model: "nano")
    await nano.configure(failure: .modelNotInstalled)
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels()),
                                               .cohereNano: FakeEngine(session: nano, models: FakeModels())],
                              after: AfterChoice(.cohereNano))
    service.enqueue(ref)
    await waitFor {
        let count = await nano.requests.count
        return count == 1 && jobState(service, ref) == .waiting(.modelNotReady(.cohereNano))
    }
    #expect(service.status(of: .cohereNano) == .notInstalled)
    #expect(service.status(of: .whisperTurbo) == .ready)
}

// Nothing else updates a model used only for the live transcript. Found missing at load, it is offered for download
// again and the next recording goes without a live transcript instead of failing the same way. Another failure leaves
// the model as it was.
@Test @MainActor func aLiveModelFoundMissingAtLoadGoesBackToNotInstalledAlone() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let service = makeService(SessionStore(root: root), engines: [
        .whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels(), liveFailure: .engine("broken")),
        .cohereNano: FakeEngine(session: FakeSessionTranscriber(model: "nano"), models: FakeModels(), liveFailure: .modelNotInstalled),
    ], after: AfterChoice(.whisperTurbo))
    await waitFor { service.status(of: .cohereNano) == .ready && service.status(of: .whisperTurbo) == .ready }

    let nano = try #require(service.liveTranscriber(for: .model(.cohereNano)))
    await #expect(throws: TranscriberError.modelNotInstalled) { try await nano.load() }
    #expect(service.status(of: .cohereNano) == .notInstalled)
    #expect(service.liveTranscriber(for: .model(.cohereNano)) == nil)

    let whisper = try #require(service.liveTranscriber(for: .model(.whisperTurbo)))
    await #expect(throws: TranscriberError.engine("broken")) { try await whisper.load() }
    #expect(service.status(of: .whisperTurbo) == .ready)
}

// The live transcript and a running job find the same model missing. The live report comes first and the user installs
// it again: the job's report must not put it back to not installed while it downloads.
@Test @MainActor func aJobFindingItsModelMissingLeavesAnInstallUnderWayAsItIs() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let nano = FakeSessionTranscriber(model: "nano"), nanoModels = FakeModels()
    await nano.configure(blocks: true, failure: .modelNotInstalled)
    await nanoModels.configure(delay: true)
    let service = makeService(store, engines: [
        .whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels()),
        .cohereNano: FakeEngine(session: nano, models: nanoModels, liveFailure: .modelNotInstalled),
    ], after: AfterChoice(.cohereNano))
    service.enqueue(ref)
    await waitFor { await nano.requests.count == 1 }
    let live = try #require(service.liveTranscriber(for: .model(.cohereNano)))
    await #expect(throws: TranscriberError.modelNotInstalled) { try await live.load() }
    let install = Task { await service.installModel(.cohereNano) }
    await waitFor { service.status(of: .cohereNano) == .downloading(fraction: 0.5) }

    await nano.release(1)
    await waitFor { jobState(service, ref) == .waiting(.modelNotReady(.cohereNano)) }
    #expect(service.status(of: .cohereNano) == .downloading(fraction: 0.5))

    await nano.configure()
    await nanoModels.release(); await install.value
    await waitFor { jobState(service, ref) == .done }
}

// As above, but the install finishes before the job's report arrives. The report is about the model before that
// install, so the model stays ready and the job runs again on it.
@Test @MainActor func aJobsReportFromBeforeAnInstallLeavesTheInstalledModelReady() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let nano = FakeSessionTranscriber(model: "nano")
    await nano.configure(blocks: true, failure: .modelNotInstalled)
    let service = makeService(store, engines: [
        .whisperTurbo: FakeEngine(session: FakeSessionTranscriber(model: "whisper"), models: FakeModels()),
        .cohereNano: FakeEngine(session: nano, models: FakeModels(), liveFailure: .modelNotInstalled),
    ], after: AfterChoice(.cohereNano))
    service.enqueue(ref)
    await waitFor { await nano.requests.count == 1 }
    let live = try #require(service.liveTranscriber(for: .model(.cohereNano)))
    await #expect(throws: TranscriberError.modelNotInstalled) { try await live.load() }
    await service.installModel(.cohereNano)
    #expect(service.status(of: .cohereNano) == .ready)

    await nano.release(1)
    await waitFor {
        let count = await nano.requests.count
        return count == 2 || jobState(service, ref) == .waiting(.modelNotReady(.cohereNano))
    }
    #expect(service.status(of: .cohereNano) == .ready)
    #expect(await nano.requests.count == 2)

    await nano.configure()
    await nano.release(2)
    await waitFor { jobState(service, ref) == .done }
}

@Test @MainActor func transcriptionMissingAudioFailsWithoutReplacingPreviousSegments() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments)
    try FileManager.default.removeItem(at: ref.folder.audio(.me))
    let engine = FakeSessionTranscriber()
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { if case .failed = jobState(service, ref) { return true }; return false }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
    #expect(await engine.requests.isEmpty)
}

@Test func transcriptionStoreBacksUpOnePreviousMarkdownAndRerendersWithoutChangingSegments() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("first"))
    let first = try Data(contentsOf: ref.folder.transcript)
    try await store.saveTranscription(ref, savedSegments("second"))
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == first)
    let second = try Data(contentsOf: ref.folder.transcript)
    try await store.saveTranscription(ref, savedSegments("third"))
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == second)
    let segments = try Data(contentsOf: ref.folder.segments)
    try FileManager.default.removeItem(at: ref.folder.transcript)
    try await store.rerenderTranscript(ref)
    #expect(try Data(contentsOf: ref.folder.segments) == segments)
    #expect(try Data(contentsOf: ref.folder.transcriptBackup) == second)
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("third"))
}

@Test func transcriptionStoreRejectsHeldLeaseWithoutWriting() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let lease = try #require(CaptureLease.acquire(ref.folder.lock)); defer { lease.release() }
    await #expect(throws: CocoaError.self) { try await store.saveTranscription(ref, savedSegments("new")) }
    await #expect(throws: CocoaError.self) { try await store.rerenderTranscript(ref) }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.segments.path))
}

@Test func transcriptionStoreRejectsBrokenMetaWithoutWriting() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments), data = Data("bad".utf8)
    try data.write(to: ref.folder.meta)
    await #expect(throws: (any Error).self) { try await store.saveTranscription(ref, savedSegments("new")) }
    await #expect(throws: (any Error).self) { try await store.rerenderTranscript(ref) }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
    #expect(try Data(contentsOf: ref.folder.meta) == data)
}

@Test func transcriptionStoreRejectsNewerMetaWithoutWriting() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments), data = Data(#"{"schemaVersion":2}"#.utf8)
    try data.write(to: ref.folder.meta)
    await #expect(throws: SessionMetaError.self) { try await store.saveTranscription(ref, savedSegments("new")) }
    await #expect(throws: SessionMetaError.self) { try await store.rerenderTranscript(ref) }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
    #expect(try Data(contentsOf: ref.folder.meta) == data)
}

@Test func transcriptionStoreRejectsNewerSegmentsWithoutWriting() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let markdown = try Data(contentsOf: ref.folder.transcript)
    let future = Data(#"{"schemaVersion":3,"future":"keep"}"#.utf8)
    try future.write(to: ref.folder.segments)
    await #expect(throws: CocoaError.self) { try await store.saveTranscription(ref, savedSegments("new")) }
    await #expect(throws: (any Error).self) { try await store.rerenderTranscript(ref) }
    #expect(try Data(contentsOf: ref.folder.segments) == future)
    #expect(try Data(contentsOf: ref.folder.transcript) == markdown)
}

@Test @MainActor func transcriptionUnexpectedEngineCancellationFailsWithoutRetryLoop() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(); await engine.configure(failure: .cancelled)
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { if case .failed = jobState(service, ref) { return true }; return false }
    service.setRecordingActive(false)
    #expect(await engine.requests.count == 1)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.segments.path))
}

@Test @MainActor func transcriptionProgressIgnoresSkippedTrack() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.update(ref) { $0.tracks.me?.audio?.peakDBFS = -80 }
    let engine = FakeSessionTranscriber(); await engine.configure(blocks: true)
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { await engine.gates[1] != nil }
    await engine.emit(1, .me, 1)
    await engine.emit(1, .remote, 0.5)
    await waitFor { jobState(service, ref) == .running(fraction: 0.5) }
    await engine.release(1)
    await waitFor { jobState(service, ref) == .done }
}

@Test @MainActor func transcriptionEngineModelMissingWaitsUntilInstall() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let engine = FakeSessionTranscriber(); await engine.configure(failure: .modelNotInstalled)
    let models = FakeModels()
    let service = makeService(store, engine, models)
    service.enqueue(ref)
    await waitFor {
        let count = await engine.requests.count
        return service.status(of: .whisperTurbo) == .notInstalled && jobState(service, ref) == .waiting(.modelNotReady(.whisperTurbo)) && count == 1
    }
    await engine.configure()
    await service.installModel(.whisperTurbo)
    await waitFor { jobState(service, ref) == .done }
    #expect(await engine.requests.count == 2)
}

@Test @MainActor func transcriptionInstallFailureLeavesJobsWaitingAndPreviousFilesUntouched() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments)
    let engine = FakeSessionTranscriber(), models = FakeModels(ready: false)
    await models.configure(failure: true)
    let service = makeService(store, engine, models)
    service.enqueue(ref)
    await service.installModel(.whisperTurbo)
    guard case .failed = service.status(of: .whisperTurbo) else { Issue.record("expected install failure"); return }
    #expect(jobState(service, ref) == .waiting(.modelNotReady(.whisperTurbo)))
    #expect(await engine.requests.isEmpty)
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
}

@Test @MainActor func transcriptionMissingRequestedEngineOutputFailsWithoutLosingPreviousResult() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments)
    let engine = FakeSessionTranscriber(); await engine.configure(output: .init(remote: defaultOutput.remote))
    let service = makeService(store, engine)
    service.enqueue(ref)
    await waitFor { if case .failed = jobState(service, ref) { return true }; return false }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
}

@Test func transcriptionStoreCancellationBeforeCommitLeavesPreviousFiles() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    try await store.saveTranscription(ref, savedSegments("previous"))
    let previous = try Data(contentsOf: ref.folder.segments), markdown = try Data(contentsOf: ref.folder.transcript)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await store.saveTranscription(ref, savedSegments("cancelled"))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try Data(contentsOf: ref.folder.segments) == previous)
    #expect(try Data(contentsOf: ref.folder.transcript) == markdown)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.transcriptBackup.path))
}

@Test func transcriptionStoreCancellationAfterCommitBeginsStillFinishes() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root, atomicWrite: { data, url in
        if url.lastPathComponent == SessionFolder(url: root).segments.lastPathComponent {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try data.write(to: url, options: .atomic)
    })
    let ref = try await finalizedSession(store)
    try Data("previous".utf8).write(to: ref.folder.transcript)
    let task = Task { try await store.saveTranscription(ref, savedSegments("committed")) }
    try await task.value
    #expect(task.isCancelled)
    #expect(try await store.segments(of: ref)?.segments.first?.text == "committed")
    #expect(try String(contentsOf: ref.folder.transcript, encoding: .utf8).contains("committed"))
    #expect(try String(contentsOf: ref.folder.transcriptBackup, encoding: .utf8) == "previous")
}

// MARK: Removing a model

/// Whisper and Nano, both installed; the role settings are `choices`.
@MainActor private func removalService(_ store: SessionStore, whisper: FakeSessionTranscriber = FakeSessionTranscriber(model: "whisper"),
                                       whisperModels: FakeModels = FakeModels(), nanoModels: FakeModels = FakeModels(),
                                       choices: AfterChoice) async -> TranscriptionService {
    let service = makeService(store, engines: [.whisperTurbo: FakeEngine(session: whisper, models: whisperModels),
                                               .cohereNano: FakeEngine(session: FakeSessionTranscriber(model: "nano"), models: nanoModels)],
                              after: choices)
    await waitFor { service.status(of: .whisperTurbo) != .notInstalled || service.status(of: .cohereNano) != .notInstalled }
    return service
}

@Test @MainActor func aModelEitherRoleChoseIsNotRemoved() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let whisperModels = FakeModels(), nanoModels = FakeModels()
    let choices = AfterChoice(.whisperTurbo)
    choices.live = .model(.cohereNano)
    let service = await removalService(SessionStore(root: root), whisperModels: whisperModels, nanoModels: nanoModels, choices: choices)
    #expect(service.removalBlock(of: .whisperTurbo) == .chosen(live: false, after: true))
    #expect(service.removalBlock(of: .cohereNano) == .chosen(live: true, after: false))
    await #expect(throws: ModelRemovalBlock.chosen(live: false, after: true)) { try await service.removeModel(.whisperTurbo) }
    await #expect(throws: ModelRemovalBlock.chosen(live: true, after: false)) { try await service.removeModel(.cohereNano) }
    choices.live = .model(.whisperTurbo)
    #expect(service.removalBlock(of: .whisperTurbo) == .chosen(live: true, after: true))
    #expect(await whisperModels.removals == 0)
    #expect(await nanoModels.removals == 0)
    #expect(service.status(of: .whisperTurbo) == .ready)
    #expect(service.status(of: .cohereNano) == .ready)
}

@Test @MainActor func aModelThatInstallsIsNotRemoved() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels(ready: false)
    await nanoModels.configure(delay: true)
    let service = await removalService(SessionStore(root: root), nanoModels: nanoModels, choices: AfterChoice(.whisperTurbo))
    let install = Task { await service.installModel(.cohereNano) }
    await waitFor { await nanoModels.gate != nil }
    #expect(service.removalBlock(of: .cohereNano) == .installing)
    await #expect(throws: ModelRemovalBlock.installing) { try await service.removeModel(.cohereNano) }
    #expect(await nanoModels.removals == 0)
    await nanoModels.release()
    await install.value
    #expect(service.status(of: .cohereNano) == .ready)
    try await service.removeModel(.cohereNano)
    #expect(service.status(of: .cohereNano) == .notInstalled)
}

// The job started on Whisper; the role then moved to Nano. Whisper is no longer chosen, but its files are in use.
@Test @MainActor func aModelIsNotRemovedWhileAJobRunsEvenAfterTheRoleMovedOn() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = SessionStore(root: root), ref = try await finalizedSession(store)
    let whisper = FakeSessionTranscriber(model: "whisper"), whisperModels = FakeModels()
    await whisper.configure(blocks: true)
    let choices = AfterChoice(.whisperTurbo)
    let service = await removalService(store, whisper: whisper, whisperModels: whisperModels, choices: choices)
    service.enqueue(ref)
    await waitFor { await whisper.gates[1] != nil }
    choices.model = .cohereNano
    for _ in 0..<100 { await Task.yield() }
    #expect(service.removalBlock(of: .whisperTurbo) == .transcribing)
    await #expect(throws: ModelRemovalBlock.transcribing) { try await service.removeModel(.whisperTurbo) }
    #expect(await whisperModels.removals == 0)
    await whisper.release(1)
    await waitFor { jobState(service, ref) == .done }
    try await service.removeModel(.whisperTurbo)
    #expect(service.status(of: .whisperTurbo) == .notInstalled)
}

@Test @MainActor func aModelIsNotRemovedWhileRecording() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels()
    let service = await removalService(SessionStore(root: root), nanoModels: nanoModels, choices: AfterChoice(.whisperTurbo))
    service.setRecordingActive(true)
    #expect(service.removalBlock(of: .cohereNano) == .recording)
    await #expect(throws: ModelRemovalBlock.recording) { try await service.removeModel(.cohereNano) }
    #expect(await nanoModels.removals == 0)
    service.setRecordingActive(false)
    #expect(service.removalBlock(of: .cohereNano) == nil)
}

@Test @MainActor func aRemovedModelReadsNotInstalledAndInstallsAgain() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels()
    let service = await removalService(SessionStore(root: root), nanoModels: nanoModels, choices: AfterChoice(.whisperTurbo))
    #expect(service.liveTranscriber(for: .model(.cohereNano)) != nil)
    try await service.removeModel(.cohereNano)
    #expect(service.status(of: .cohereNano) == .notInstalled)
    #expect(service.liveTranscriber(for: .model(.cohereNano)) == nil)
    #expect(await nanoModels.removals == 1)
    await service.installModel(.cohereNano)
    #expect(service.status(of: .cohereNano) == .ready)
}

// The removal re-reads the status when it ends. An install asked meanwhile waits for it, and so is not overwritten.
// While the removal waits for the slot, every file is still there: the model reads ready, and its removal under way.
@Test @MainActor func anInstallAskedDuringARemovalRunsAfterIt() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels()
    await nanoModels.configure(holdsRemoval: true)
    let service = await removalService(SessionStore(root: root), nanoModels: nanoModels, choices: AfterChoice(.whisperTurbo))
    let removal = Task { try await service.removeModel(.cohereNano) }
    await waitFor { await nanoModels.removalGate != nil }
    #expect(service.status(of: .cohereNano) == .ready)
    #expect(service.removalBlock(of: .cohereNano) == .removing)
    let install = Task { await service.installModel(.cohereNano) }
    for _ in 0..<100 { await Task.yield() }
    #expect(await nanoModels.installs == 0)
    await nanoModels.releaseRemoval()
    try await removal.value
    await install.value
    #expect(await nanoModels.installs == 1)
    #expect(service.status(of: .cohereNano) == .ready)
}

// The removal waits for the slot, as behind another model's conversion. A role can choose the model meanwhile; once
// the removal holds the slot, it is called off.
@Test @MainActor func aModelChosenWhileItsRemovalWaitsIsKept() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels()
    await nanoModels.configure(holdsRemoval: true)
    let choices = AfterChoice(.whisperTurbo)
    let service = await removalService(SessionStore(root: root), nanoModels: nanoModels, choices: choices)
    let removal = Task { try await service.removeModel(.cohereNano) }
    await waitFor { await nanoModels.removalGate != nil }
    choices.model = .cohereNano
    await nanoModels.releaseRemoval()

    await #expect(throws: ModelRemovalBlock.chosen(live: false, after: true)) { try await removal.value }
    #expect(await nanoModels.ready)
    #expect(service.status(of: .cohereNano) == .ready)
}

// A failed install keeps its downloads for a retry, and a removal cut short leaves files behind. Settings offers to
// delete them, so the service tells which models have files.
@Test @MainActor func filesOfAModelThatIsNotInstalledAreReported() async throws {
    let root = try transcriptionRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let nanoModels = FakeModels(ready: false, files: true), twoBModels = FakeModels(ready: false)
    await twoBModels.configure(failure: true)
    let service = makeService(SessionStore(root: root), engines: [
        .cohereNano: FakeEngine(session: FakeSessionTranscriber(model: "nano"), models: nanoModels),
        .cohere2B: FakeEngine(session: FakeSessionTranscriber(model: "2b"), models: twoBModels),
    ], after: AfterChoice(.whisperTurbo))
    await waitFor { service.hasFiles(of: .cohereNano) }
    #expect(service.status(of: .cohereNano) == .notInstalled)
    #expect(!service.hasFiles(of: .cohere2B))

    await service.installModel(.cohere2B)
    #expect(service.status(of: .cohere2B) != .ready)
    #expect(service.hasFiles(of: .cohere2B))

    try await service.removeModel(.cohereNano)
    #expect(!service.hasFiles(of: .cohereNano))
    #expect(await nanoModels.removals == 1)
}
