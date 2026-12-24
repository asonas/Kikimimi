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
    let vocabulary: VocabularyStore
    let readiness: ReadinessModel
    let recorder: RecordingController
    let transcription: TranscriptionService
    let voices: SpeakerSeparation
    let live: LiveTranscription
    let liveSummary: LiveSummary
    /// One for the app, begun by each recording. Whether it may send is asked each time it makes an agent.
    let liveChat: LiveChat
    let modelVariant: String
    let modelVariantOverridden: Bool
    let termination = TerminationCoordinator()
    let agenda = AgendaModel()
    @ObservationIgnored lazy var calendar = CalendarModel(source: LiveCalendar(), agenda: agenda)
    let inputs: RecordingInputs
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
    /// One chat per recording for the app's lifetime, so an answer keeps arriving when its page is closed.
    @ObservationIgnored lazy var chats = ChatSessions(
        store: store, vocabulary: vocabulary, responder: { [unowned self] in makeChatResponder() },
        mayRewriteTranscript: { [unowned self] in transcriptEditable($0) },
        sent: { [unowned self] in refreshAfterSending(settings.settings.summaryProvider) })

    func setSummaryProvider(_ provider: SummaryProvider) {
        guard settings.settings.summaryProvider != provider else { return }
        cancelSending()
        settings.settings.summaryProvider = provider
    }
    /// The one place that stops everything sending to the provider: a switch of provider, a credential that went away.
    func cancelSending() { summaryJobs.cancelAll(); chats.cancelAll() }
    func revokeSendConsent() {
        var updated = settings.settings
        updated.summaryConsent = false
        updated.autoSummarizeAndExport = false
        updated.liveSummary = false
        settings.settings = updated
        cancelSending()
        liveSummary.end()
    }

    /// A request through ChatGPT may have rotated the sign-in's tokens, so it is read again after one. Not awaited: a slow
    /// keychain read must not hold back the result an automatic export waits for. The API key path never reads that item.
    func refreshAfterSending(_ provider: SummaryProvider) {
        refreshAgenda()
        if provider == .chatGPT { Task { await chatGPT.refresh() } }
    }
    /// A summary in progress has already read the transcript; a change now would put text in the note that the summary
    /// does not reflect.
    func transcriptEditable(_ ref: SessionRef) -> Bool {
        summaryJobs.jobs[ref] != .running && !autoFollowUp.isRunning(ref) && !termination.requested
    }
    /// Something is sending this recording's content to the provider: deleting the recording now would lose its result.
    func isBusySending(_ ref: SessionRef) -> Bool {
        summaryJobs.jobs[ref] == .running || autoFollowUp.isRunning(ref) || chats.isBusy(ref)
    }
    /// The first thing keeping the chat from sending, and where to set it; nil when nothing is. Whether the recording has
    /// a transcript is the page's to say.
    var chatBlocker: (reason: String, pane: SettingsPane)? {
        if !summaryProviderReady { return ("チャットには設定でChatGPTにサインインするか、APIキーを保存してください", .summary) }
        if chatModel.isEmpty { return ("設定でチャットのモデルを選んでください", .summary) }
        return nil
    }
    private var chatModel: String { settings.settings.chatModel.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The only place that makes a client for the chat, so nothing is sent without the user's agreement, whoever asks.
    private func makeChatResponder() -> (any ChatResponder)? {
        guard settings.settings.summaryConsent, chatBlocker == nil else { return nil }
        return ChatClient(model: chatModel, tokenSource: summaryTokenSource, fetchesPages: settings.settings.fetchReferenceURLs,
                          fetcher: referenceReader())
    }
    /// The one place that makes the page reader, so the summary and the chat read pages the way the settings say.
    func referenceReader() -> any ReferenceReading { settings.settings.referenceReader.makeReading() }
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

    var recordingPrompts: [CalendarEvent] {
        guard settings.settings.promptToRecordEvents, !termination.requested, recorder.phase == .idle else { return [] }
        return calendar.prompts.events
    }

    var activeRef: SessionRef? {
        switch recorder.phase {
        case .recording(let r): r.ref
        case .stopping(let s): s.ref
        default: nil
        }
    }

    var recordingUnavailable: Bool { inputs.starting || recorder.phase.isCapturing || termination.requested }

    func refreshAgenda() {
        guard !AppDelegate.isHeadless, !inputs.starting else { return }
        Task {
            await launched.value
            guard !inputs.starting else { return }
            await agenda.refresh(from: store)
        }
    }

    enum RecordingOrigin { case main, menu }

    func cancelPreparation() {
        guard !inputs.starting else { return }
        inputs.clear(nil)
        navigation.cancelPreparation(in: agenda.value)
    }

    // The same spot in the menu footer changes from prepare to start to stop.
    // Only the first press of a multi-click or held key should act on it.
    private var isRepeatedPress: Bool {
        guard let event = NSApp.currentEvent else { return false }
        switch event.type {
        case .leftMouseDown, .leftMouseUp: return event.clickCount > 1
        case .keyDown: return event.isARepeat
        default: return false
        }
    }

    func stopRecording() {
        guard !isRepeatedPress, case .recording(let recording) = recorder.phase else { return }
        Task {
            guard case .recording(let current) = recorder.phase, current.ref == recording.ref else { return }
            await recorder.stop()
        }
    }

    /// Claim the start before the first suspension so two surfaces cannot both pass the preflight.
    func startRecording(event: CalendarEvent?, origin: RecordingOrigin, fromPrompt: Bool = false) {
        let draft = inputs.draft(for: event)
        guard !isRepeatedPress, !recordingUnavailable, let mic = draft.mic(in: self),
              let source = draft.source(for: event, in: self), draft.readiness(in: self).canRecord else { return }
        let title = (draft.title ?? event?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = navigation.detail
        inputs.startingMic = mic
        draft.error = nil
        let preview = inputs.preview
        preview?.cancel()
        Task {
            defer {
                inputs.startingMic = nil
                if mic != settings.settings.mic { Task { await readiness.refresh() } }
                refreshAgenda()
            }
            await preview?.value
            if settings.settings.liveSummary, settings.settings.summaryProvider == .chatGPT { await chatGPT.refresh() }
            await readiness.refresh()
            guard !termination.requested else { return }
            if fromPrompt { calendar.refresh(calendars: settings.settings.calendarIDs) }
            if let event, !calendar.stillCurrent(event, calendars: settings.settings.calendarIDs)
                || (fromPrompt && !recordingPrompts.contains(event)) {
                calendar.refresh(calendars: settings.settings.calendarIDs)
                draft.error = "予定が変わりました。内容を確認してから、もう一度開始してください。"
                return
            }
            guard mic == draft.mic(in: self), source == draft.source(for: event, in: self),
                  readiness.readiness.canRecord else {
                draft.error = "音声の入力元とアクセス許可を確認してください。"
                return
            }
            do throws(StartError) {
                try await recorder.start(.init(title: title, remote: source, event: event.map(SessionEvent.init)))
                settings.settings.remote = source
                settings.settings.mic = mic
                if let event { calendar.dismissPrompt(event) }
                guard case .recording(let recording) = recorder.phase else { return }
                calendar.browse(event?.start, in: .recording)
                agenda.started(recording, event: event, title: title)
                inputs.clear(event)
                navigation.recordingStarted(recording.ref, event: event, previous: previous, fromMain: origin == .main)
            } catch {
                draft.error = error.preparationMessage
            }
        }
    }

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
        let vocabulary = VocabularyStore(file: support.appendingPathComponent("vocabulary.json"))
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
            case .whisperLargeV3: LiveWhisper.largeV3Engine(base: models, slot: slot)
            }
        }
        let voices = SpeakerSeparation(separator: LiveWhisper.voiceSeparator(base: models, slot: slot),
                                       enabled: { settings.settings.separateVoices })
        let transcription = TranscriptionService(store: store, engines: engines, liveModel: { settings.settings.liveModel },
            afterModel: { settings.settings.afterModel }, language: { settings.settings.language },
            vocabulary: { vocabulary.vocabulary }, voices: voices)
        let devices = LiveAudio.devices()
        let inputs = RecordingInputs()
        let readiness = ReadinessModel(probe: LiveAudio.permissions(), devices: devices,
            mic: { inputs.startingMic ?? settings.settings.mic },
            requestedScreenBefore: settings.settings.screenCaptureRequested, relaunch: { Self.relaunch() })
        let live = LiveTranscription(store: store, language: { settings.settings.language })
        let bridge = LiveSummaryBridge()
        let liveSummary = LiveSummary(store: store, summarizer: { bridge.make() })
        let chatBridge = LiveChatBridge()
        let liveChat = LiveChat(store: store, agent: { chatBridge.makeAgent() }, keep: { await chatBridge.keep($0, to: $1) })
        let outageNotifier = MicrophoneOutageNotifier()
        let microphoneOutage = MicrophoneOutage(notify: { outageNotifier.notify() }, withdraw: { outageNotifier.withdraw() })
        var hooks = RecordingController.Hooks.transcribing(with: transcription).transcribingLive(with: live,
            transcriber: { transcription.liveTranscriber(for: settings.settings.liveModel) })
            .summarizingLive(with: liveSummary, of: live, enabled: { bridge.enabled() },
                             includeEarlier: { settings.settings.includeEarlierSummary })
            .chattingLive(with: liveChat, snapshot: { recording in { await chatBridge.snapshot(of: recording) } })
            .noticingMicrophoneOutage(with: microphoneOutage)
        let chatting = hooks.phaseChanged
        hooks.phaseChanged = { phase in
            chatting(phase)
            outageNotifier.phaseChanged(phase)
            // Before the chat's end runs, which forgets the draft
            if case .stopping = phase { chatBridge.recordingStopping() }
        }
        let app = AppInfo(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            os: ProcessInfo.processInfo.operatingSystemVersionString)
        let recorder = RecordingController(.init(store: store, backend: LiveAudio.backend(), devices: devices,
            finalizer: finalizer, app: app), readiness: { readiness.readiness }, mic: { inputs.startingMic ?? settings.settings.mic }, hooks: hooks)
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
        return AppEnvironment(settings: settings, store: store, vocabulary: vocabulary, readiness: readiness, inputs: inputs,
            recorder: recorder, transcription: transcription, voices: voices, live: live, liveSummary: liveSummary, bridge: bridge,
            liveChat: liveChat, chatBridge: chatBridge,
            launched: launched, modelVariant: variant, modelVariantOverridden: override != nil, recovery: recovery)
    }

    private init(settings: SettingsStore, store: SessionStore, vocabulary: VocabularyStore, readiness: ReadinessModel, inputs: RecordingInputs,
                 recorder: RecordingController, transcription: TranscriptionService, voices: SpeakerSeparation, live: LiveTranscription,
                 liveSummary: LiveSummary, bridge: LiveSummaryBridge, liveChat: LiveChat,
                 chatBridge: LiveChatBridge, launched: Task<Void, Never>,
                 modelVariant: String, modelVariantOverridden: Bool, recovery: RecoveredSessions) {
        self.inputs = inputs
        self.voices = voices
        self.settings = settings; self.store = store; self.vocabulary = vocabulary; self.readiness = readiness
        self.recorder = recorder; self.transcription = transcription; self.live = live; self.launched = launched
        self.liveSummary = liveSummary
        self.liveChat = liveChat
        self.modelVariant = modelVariant; self.modelVariantOverridden = modelVariantOverridden
        self.recovery = recovery
        bridge.environment = self
        chatBridge.environment = self
        // The live summary decides at the start of a recording; a saved ChatGPT sign-in must be known by then
        Task { [chatGPT] in await chatGPT.refresh() }
        transcription.onTranscribed = { [weak self] ref, origin in
            self?.refreshAgenda()
            self?.autoFollowUp.transcribed(ref, origin: origin)
        }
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
    //                                               case .whisperLargeV3: LiveWhisper.largeV3Engine(base: .../Models, slot: slot)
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
