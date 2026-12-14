import Foundation
import Observation
import OSLog
import RecorderCore

/// What the session screen shows about the automatic run. A run that finished leaves no state: the export line says it.
enum AutoFollowUpState: Equatable {
    case running
    /// The summary failed, so nothing was exported. Carries why, as `SummaryJob.failed` worded it.
    case summaryFailed(String?)
    case exportFailed
    /// The export stopped to keep the file at `path`, the note or its canvas, as it is
    case noteChanged(path: String)
    /// The switch was on, but a setting had been undone by the time the transcript was ready.
    case skipped([AutoFollowUpRequirement])
}

/// After a new recording is transcribed, summarizes it and exports the note, when the user turned that on.
@MainActor @Observable
final class AutoFollowUp {
    private(set) var states: [SessionRef: AutoFollowUpState] = [:]
    @ObservationIgnored private weak var environment: AppEnvironment?

    init(environment: AppEnvironment) { self.environment = environment }

    /// What the settings switch needs; the run checks the same except the model. A folder that was moved or sits on an
    /// unplugged volume counts as missing: otherwise the export would fail only after the transcript was sent.
    var missingRequirements: [AutoFollowUpRequirement] {
        guard let env = environment else { return AutoFollowUpRequirement.allCases }
        let folder = env.settings.settings.exportFolder
        return AutoFollowUpRequirement.missing(modelReady: env.transcription.status(of: env.settings.settings.afterModel) == .ready,
                                               providerReady: env.summaryProviderReady,
                                               summaryModel: env.settings.settings.summaryModel,
                                               exportFolder: Self.folderExists(folder) ? folder : nil)
    }

    func transcribed(_ ref: SessionRef, origin: TranscriptionOrigin) {
        guard origin == .newRecording else { return }
        run(ref, needsSwitch: true)
    }

    /// The session screen's "もう一度試す". The user asks for it, so the switch may since have been turned off.
    func retry(_ ref: SessionRef) { run(ref, needsSwitch: false) }

    /// A note the user exported by hand answers any earlier failure.
    func clear(_ ref: SessionRef) {
        if states[ref] != .running { states[ref] = nil }
    }

    func isRunning(_ ref: SessionRef) -> Bool { states[ref] == .running }

    /// Turning the switch off withdraws the consent, so a summary it started is cancelled: the transcript may not
    /// have been sent yet (the request first waits for a token). A run the user asked for with "もう一度試す" stays.
    func switchTurnedOff() {
        guard let env = environment else { return }
        for ref in startedBySwitch { env.summaryJobs.cancel(ref: ref) }
    }

    @ObservationIgnored private var startedBySwitch: Set<SessionRef> = []

    private func run(_ ref: SessionRef, needsSwitch: Bool) {
        // Headless runs are scripted checks; they must never send anything to the provider.
        guard !AppDelegate.isHeadless, let env = environment, states[ref] != .running else { return }
        guard env.settings.settings.summaryConsent else { states[ref] = nil; return }
        if needsSwitch, !env.settings.settings.autoSummarizeAndExport { return }
        states[ref] = .running
        if needsSwitch { startedBySwitch.insert(ref) }
        Task {
            defer { startedBySwitch.remove(ref) }
            // Credentials are loaded only when a screen asks for them, so a recording made right after launch would
            // otherwise look as if nothing were set up. Only the selected provider: reading the other one's keychain
            // item could wait on an unrelated prompt.
            if env.settings.settings.summaryProvider == .chatGPT { await env.chatGPT.refresh() }
            // Synchronous, and after the await, so a switch to the API key during it is still checked.
            if env.settings.settings.summaryProvider == .apiKey { env.summaryCredentials.refresh() }
            // From here to `start` nothing awaits, so the settings checked are the settings the summary uses.
            if !env.settings.settings.summaryConsent || (needsSwitch && !env.settings.settings.autoSummarizeAndExport) || env.termination.requested {
                states[ref] = nil; return
            }
            // The transcript is saved. The after-recording model may since have changed to one not installed, and it
            // is needed only for the next transcript.
            let missing = missingRequirements.filter { $0 != .transcriptionModel }
            // Joining a summary the user started by hand: turning the switch off must not cancel theirs.
            if env.summaryJobs.jobs[ref] == .running { startedBySwitch.remove(ref) }
            guard missing.isEmpty, let summary = env.summaryJobs.start(ref: ref) else {
                states[ref] = .skipped(missing); return
            }
            switch await summary.value {
            case .finished: break
            // Cancelled: by the user, by turning the switch off, or because the credentials went away.
            case nil: states[ref] = env.summaryProviderReady ? nil : .skipped([.summaryProvider]); return
            case .failed(let message)?: states[ref] = .summaryFailed(message); return
            case .running?: states[ref] = .summaryFailed(nil); return
            }
            if env.termination.requested { states[ref] = nil; return }
            // The summary is saved by now, so a folder lost from here on is a failed export, not a skipped run:
            // the notice must not suggest summarizing (and sending) again.
            guard let folder = env.settings.settings.exportFolder else { states[ref] = .exportFailed; return }
            do {
                _ = try await env.store.exportNote(ref, to: URL(fileURLWithPath: folder, isDirectory: true))
                states[ref] = nil
            } catch SessionExportError.noteChanged(let path) {
                states[ref] = .noteChanged(path: path)
            } catch {
                // `.metadataFailed` means the note was written; only the export history was not. Not a failed export.
                if case SessionExportError.metadataFailed = error { states[ref] = nil } else { states[ref] = .exportFailed }
                Logger(subsystem: "as.ason.Kikimimi", category: "export")
                    .error("Automatic note export failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// A folder that was moved or sits on an unplugged volume would fail only after the transcript was sent.
    private static func folderExists(_ path: String?) -> Bool {
        var isDirectory: ObjCBool = false
        return path.map { FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue } ?? false
    }
}

extension AutoFollowUpRequirement {
    /// The settings panes that finish these requirements, each once.
    static func paneNames(_ requirements: [Self]) -> String {
        var titles: [String] = []
        for title in requirements.map(\.settingsPane.title) where !titles.contains(title) { titles.append(title) }
        return titles.map { "「" + $0 + "」" }.joined(separator: "、")
    }
    /// Tells where to finish the setting, in the export settings.
    var instruction: String {
        switch self {
        case .transcriptionModel: "「文字起こし」でモデルをダウンロードしてください。"
        case .summaryProvider: "「要約とチャット」でChatGPTにサインインするか、APIキーを保存してください。"
        case .summaryModel: "「要約とチャット」で要約に使うモデルを選んでください。"
        case .exportFolder: "「ノートの保存先」でフォルダを選んでください。"
        }
    }
    var settingsPane: SettingsPane {
        switch self {
        case .transcriptionModel: .transcription
        case .summaryProvider, .summaryModel: .summary
        case .exportFolder: .export
        }
    }
}
