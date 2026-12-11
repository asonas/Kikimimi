// <repo>/App/AppEnvironment.swift -- the composition root. NOT compiled in the sketch.
// This is the only file that knows every concrete type. Nothing below it imports it.
import Foundation
import AppKit
import OSLog
import Observation
import RecorderAudio
import RecorderCohere
import RecorderCore
import RecorderWhisper
import RecorderSummary

@MainActor @Observable
final class AppEnvironment {
    let settings: SettingsStore
    let store: SessionStore
    let readiness: ReadinessModel
    let recorder: RecordingController
    let transcription: TranscriptionService
    let live: LiveTranscription
    let liveSummary: LiveSummary
    let modelVariant: String
    let modelVariantOverridden: Bool
    let termination = TerminationCoordinator()
    let calendar = CalendarModel(source: LiveCalendar())
    let navigation = MainNavigation()
    let recorderWindows = RecorderWindows()
    let sessionNotes = SessionNotes()
    private let recovery: RecoveredSessions
    var recoveredSessions: [SessionRef] {
        get { recovery.refs }
        set { recovery.refs = newValue }
    }
    let summaryCredentials = SummaryCredentials()
    let jevCredentials = SummaryCredentials(source: .jev)
    let chatGPT = ChatGPTSignIn()
    let summaryModels = SummaryModelLists()
    @ObservationIgnored lazy var summaryJobs = SummaryJobs(environment: self)
    @ObservationIgnored lazy var autoFollowUp = AutoFollowUp(environment: self)

    func setSummaryProvider(_ provider: SummaryProvider) {
        guard settings.settings.summaryProvider != provider else { return }
        cancelSending()
        settings.settings.summaryProvider = provider
    }
    /// The one place that stops everything sending to the provider: a switch of provider, a credential that went away.
    func cancelSending() { summaryJobs.cancelAll() }
    /// A request through ChatGPT may have rotated the sign-in's tokens, so it is read again after one. Not awaited: a slow
    /// keychain read must not hold back the result an automatic export waits for. The API key path never reads that item.
    func refreshAfterSending(_ provider: SummaryProvider) {
        if provider == .chatGPT { Task { await chatGPT.refresh() } }
    }
    /// Something is sending this recording's content to the provider: deleting the recording now would lose its result.
    func isBusySending(_ ref: SessionRef) -> Bool { summaryJobs.jobs[ref] == .running || autoFollowUp.isRunning(ref) }
    var summaryProviderReady: Bool {
        switch settings.settings.summaryProvider {
        case .apiKey: summaryCredentials.hasKey
        case .chatGPT: chatGPT.signedIn && !chatGPT.signingOut
        }
    }
    var summaryTokenSource: any BearerTokenSource {
        switch settings.settings.summaryProvider {
        case .apiKey: summaryCredentials.source
        case .chatGPT: chatGPT.source
        }
    }
    /// Launch recovery plus the first readiness refresh. The UI does not wait for it; the headless runner does.
    let launched: Task<Void, Never>

    /// Derived, never stored.
    var status: AppStatus { AppStatus.derive(phase: recorder.phase, jobs: transcription.jobs, readiness: readiness.readiness) }

    func inputDevices() throws -> [InputDeviceInfo] { try LiveAudio.devices().inputDevices() }
    func remoteCandidates() async throws -> [RemoteSource] { try await LiveAudio.backend().runningRemoteCandidates() }
    func microphoneLevels(device: InputDeviceInfo, channel: Int?) async throws -> AsyncThrowingStream<MeterSample, any Error> {
        try await LiveAudio.microphoneLevels(device: device, channel: channel)
    }

    static func live() -> AppEnvironment {
        let parent = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let support = parent.appendingPathComponent("Kikimimi", isDirectory: true)
        let logger = Logger(subsystem: "as.ason.Kikimimi", category: "migration")
        do {
            let outcome = try LegacyInstallMigration.moveFolder(
                old: parent.appendingPathComponent(LegacyInstallMigration.folderName), new: support)
            logger.info("Legacy folder migration: \(outcome.rawValue, privacy: .public)")
        } catch {
            logger.error("Legacy folder migration failed: \(error)")
        }
        if let oldDefaults = UserDefaults(suiteName: LegacyInstallMigration.defaultsDomain) {
            let copied = LegacyInstallMigration.copySettings(old: oldDefaults, new: .standard)
            logger.info("Legacy settings copied: \(copied)")
        }
        _ = AppDelegate.launchMode
        let settings = SettingsStore()
        let store = SessionStore(root: settings.settings.recordingsRoot ?? support.appendingPathComponent("Recordings"))
        let finalizer = SessionFinalizer(store: store, audio: LiveAudio.finalizer())
        #if DEBUG
        let value = ProcessInfo.processInfo.environment["IR_MODEL_VARIANT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let override = value.flatMap { $0.isEmpty ? nil : $0 }
        #else
        let override: String? = nil
        #endif
        let variant = override ?? LiveWhisper.turboVariant
        #if DEBUG
        FileHandle.standardError.write(Data("MODEL variant=\(variant) override=\(override != nil)\n".utf8))
        #endif
        let slot = ModelSlot()
        let models = support.appendingPathComponent("Models")
        let engines = TranscriptionEngines { model in
            switch model {
            case .whisperTurbo: LiveWhisper.engine(base: models, slot: slot, variant: variant)
            case .cohereNano: CohereMLX.nano(base: models, slot: slot)
            case .cohere2B: CohereMLX.twoB(base: models, slot: slot)
            }
        }
        let transcription = TranscriptionService(store: store, engines: engines, liveModel: { settings.settings.liveModel },
            afterModel: { settings.settings.afterModel }, language: { settings.settings.language })
        let devices = LiveAudio.devices()
        let readiness = ReadinessModel(probe: LiveAudio.permissions(), devices: devices,
            mic: { settings.settings.mic },
            requestedScreenBefore: settings.settings.screenCaptureRequested, relaunch: { Self.relaunch() })
        let live = LiveTranscription(store: store, language: { settings.settings.language })
        let bridge = LiveSummaryBridge()
        let liveSummary = LiveSummary(store: store, summarizer: { bridge.make() })
        let hooks = RecordingController.Hooks.transcribing(with: transcription).transcribingLive(with: live,
            transcriber: { transcription.liveTranscriber(for: settings.settings.liveModel) })
            .summarizingLive(with: liveSummary, of: live, enabled: { bridge.enabled() })
        let app = AppInfo(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            os: ProcessInfo.processInfo.operatingSystemVersionString)
        let recorder = RecordingController(.init(store: store, backend: LiveAudio.backend(), devices: devices,
            finalizer: finalizer, app: app), readiness: { readiness.readiness }, mic: { settings.settings.mic }, hooks: hooks)
        let recovery = RecoveredSessions()
        let launched = Task {
            let refs: [SessionRef]
            do { refs = try await LaunchRecovery.run(store: store, finalizer: finalizer) }
            catch {
                refs = []
                Logger(subsystem: "as.ason.Kikimimi", category: "launch").error("Launch recovery could not list sessions")
            }
            await readiness.refresh()
            recovery.refs = refs
        }
        return AppEnvironment(settings: settings, store: store, readiness: readiness,
            recorder: recorder, transcription: transcription, live: live, liveSummary: liveSummary, bridge: bridge,
            launched: launched, modelVariant: variant, modelVariantOverridden: override != nil, recovery: recovery)
    }

    private init(settings: SettingsStore, store: SessionStore, readiness: ReadinessModel,
                 recorder: RecordingController, transcription: TranscriptionService, live: LiveTranscription,
                 liveSummary: LiveSummary, bridge: LiveSummaryBridge, launched: Task<Void, Never>,
                 modelVariant: String, modelVariantOverridden: Bool, recovery: RecoveredSessions) {
        self.settings = settings; self.store = store; self.readiness = readiness
        self.recorder = recorder; self.transcription = transcription; self.live = live; self.launched = launched
        self.liveSummary = liveSummary
        self.modelVariant = modelVariant; self.modelVariantOverridden = modelVariantOverridden
        self.recovery = recovery
        bridge.environment = self
        // The live summary decides at the start of a recording; a saved ChatGPT sign-in must be known by then
        Task { [chatGPT] in await chatGPT.refresh() }
        transcription.onTranscribed = { [weak self] ref, origin in self?.autoFollowUp.transcribed(ref, origin: origin) }
        summaryCredentials.onUnavailable = { [weak self] in
            guard let self, self.settings.settings.summaryProvider == .apiKey else { return }
            self.cancelSending()
        }
        chatGPT.onUnavailable = { [weak self] in
            guard let self, self.settings.settings.summaryProvider == .chatGPT else { return }
            self.cancelSending()
        }
    }
    // live() pseudocode:
    //   settings   = SettingsStore()
    //   root       = settings.recordingsRoot ?? ~/Library/Application Support/Kikimimi/Recordings
    //   store      = SessionStore(root:)
    //   finalizer  = SessionFinalizer(store: store, audio: LiveAudio.finalizer())
    //   slot       = ModelSlot()                                                                  // one for every engine
    //   engines    = TranscriptionEngines { switch $0 { case .whisperTurbo: LiveWhisper.engine(base: .../Models, slot: slot, variant: LiveWhisper.turboVariant)
    //                                               case .cohereNano, .cohere2B: CohereMLX.nano/twoB(base: .../Models, slot: slot) } }
    //   transcription = TranscriptionService(store:, engines: engines, afterModel: { settings.afterModel }, language: { settings.language })
    //   readiness  = ReadinessModel(probe: LiveAudio.permissions(), devices: LiveAudio.devices(), mic: { settings.mic },
    //                  requestedScreenBefore: settings.screenCaptureRequested, relaunch: { Self.relaunch() })
    //   recorder   = RecordingController(.init(store:, backend: LiveAudio.backend(), devices:, finalizer:, app:), readiness: { readiness.readiness }, mic: { settings.mic },
    //                  hooks: { phaseChanged: { transcription.setRecordingActive($0.isCapturing) }, sessionFinalized: { transcription.enqueue($0) } })
    //   launched   = Task { let recovered = (try? await LaunchRecovery.run(store:, finalizer:)) ?? []; await readiness.refresh(); /* notice only; never auto-transcribe */ }
    //                (the headless runner awaits `launched` before acting)

    /// Through LaunchServices, never by exec'ing our own binary: TCC attributes a LaunchServices launch to the app itself.
    /// Process(/usr/bin/open, ["-n", Bundle.main.bundlePath, "--args", LaunchMode.relaunchFlag]).run(); then NSApp.terminate(nil).
    /// `--relaunch` makes the new instance skip the single-instance nicety while this one is still exiting.
    static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundlePath, "--args", LaunchMode.relaunchFlag]
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return }
            NSApp.terminate(nil)
        } catch {
            Logger(subsystem: "as.ason.Kikimimi", category: "launch").error("Relaunch failed: \(error)")
        }
    }
}
