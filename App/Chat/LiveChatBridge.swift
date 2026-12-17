import Foundation
import RecorderCore
import RecorderSummary

/// Whether the chat beside the recording can answer, and if not, why. Read by the window and by whatever makes the agent,
/// so the two cannot disagree.
enum LiveChatAvailability: Equatable {
    /// The chat button is switched off in the settings.
    case off
    case missingClaude
    case needsConsent
    case ready(URL)
}

extension AppEnvironment {
    /// `claude` is where `ClaudeCodeLocator.find()` found it. The caller looks it up, at most as often as a user could
    /// install it: a window that redraws with the meters must not search the disk each time.
    func liveChatAvailability(claude: URL?) -> LiveChatAvailability {
        let settings = settings.settings
        guard settings.liveChat else { return .off }
        guard let claude else { return .missingClaude }
        guard settings.liveChatConsent else { return .needsConsent }
        return .ready(claude)
    }

    /// Withdrawing the agreement stops what is being answered (it becomes a memo) and ends Claude Code. Nothing more is
    /// sent once this returns.
    func revokeLiveChatConsent() {
        settings.settings.liveChatConsent = false
        liveChat.disconnect()
    }
}

/// Reads pages as the settings say when an input links them, not as they said when the agent was made: switching page
/// reading off during a recording keeps the app from reaching the next link's host.
private struct CurrentPageReader: ReferenceReading {
    let current: @MainActor @Sendable () -> (any ReferenceReading)?

    func fetch(_ urls: [URL]) async throws -> [ReferencePage] {
        guard let reader = await current() else { return urls.map { ReferencePage(url: $0, failure: .disabled) } }
        return try await reader.fetch(urls)
    }
}

/// The recording hooks and the chat are built before the environment exists; this reaches it once it does.
@MainActor final class LiveChatBridge {
    weak var environment: AppEnvironment?

    /// The only place that makes the chat's agent, so nothing is sent without the agreement, whoever asks. The model is
    /// the settings' at this moment, and the agent keeps it until it ends; pages are read as the settings say each time.
    func makeAgent() -> (any LiveChatAgent)? {
        guard let env = environment, case .ready(let claude) = env.liveChatAvailability(claude: ClaudeCodeLocator.find())
        else { return nil }
        let settings = env.settings.settings
        let pages = CurrentPageReader { [weak self] in self?.pageReader() }
        // Herdr that is not installed leaves the chat as it was without it, so the choice never takes the chat away
        if settings.liveChatHost == .herdr, let hc = HerdrLocator.find() {
            let control = HerdrCLI(executable: hc, window: HerdrLocator.findWindow())
            return HerdrChat(model: HerdrModel.argument(settings.liveChatHerdrModel), claude: claude, control: control,
                             folder: Self.herdrFolder, pages: pages)
        }
        return ClaudeCodeChat(model: settings.liveChatModel, executable: claude, pages: pages)
    }

    /// Where the messages to Herdr's Claude Code and its replies are, while a chat runs. Apart from the recordings, so
    /// the terminal's folder holds nothing but them.
    static let herdrFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Kikimimi/HerdrChat", isDirectory: true)

    private func pageReader() -> (any ReferenceReading)? {
        guard let env = environment, env.settings.settings.fetchReferenceURLs else { return nil }
        return env.referenceReader()
    }

    /// The recording is stopping. What was typed in the chat and not sent waits in the memo field's draft, as a memo
    /// typed there would, before the chat forgets the recording; after anything the memo field already held.
    func recordingStopping() {
        guard let env = environment, let ref = env.liveChat.ref, !env.liveChat.draft.isEmpty else { return }
        env.sessionNotes.drafts[ref] = SessionNotes.joined(env.sessionNotes.drafts[ref], env.liveChat.draft)
        env.liveChat.draft = ""
    }

    /// Through the same list as the memo field, so a note that could not be written waits under 再保存 like any other.
    func keep(_ note: SessionNote, to ref: SessionRef) async -> Bool {
        guard let env = environment else { return false }
        return await env.sessionNotes.append(note, to: ref, store: env.store)
    }

    /// The recording as the small window shows it: closed lines of this recording, the outline of its points, its notes.
    func snapshot(of recording: RecordingPhase.Recording) async -> LiveChatSnapshot {
        guard let env = environment else { return LiveChatSnapshot(startedAt: recording.startedAt) }
        let meta = try? await env.store.meta(of: recording.ref)
        return LiveChatSnapshot(startedAt: recording.startedAt, meta: meta,
                                lines: env.live.session == recording.ref ? env.live.lines : [],
                                outline: env.liveSummary.outline?.markdown,
                                notes: env.sessionNotes.entries[recording.ref] ?? [])
    }
}
