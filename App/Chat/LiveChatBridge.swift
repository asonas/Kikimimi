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

    /// Withdrawing the agreement stops what is being answered (it becomes a memo) and ends Claude Code at once.
    func revokeLiveChatConsent() {
        settings.settings.liveChatConsent = false
        Task { await liveChat.disconnect() }
    }
}

/// The recording hooks and the chat are built before the environment exists; this reaches it once it does.
@MainActor final class LiveChatBridge {
    weak var environment: AppEnvironment?

    /// The only place that makes the chat's agent, so nothing is sent without the agreement, whoever asks. The model and
    /// the page reader are the settings' at this moment; the agent keeps them until it ends.
    func makeAgent() -> (any LiveChatAgent)? {
        guard let env = environment, case .ready(let claude) = env.liveChatAvailability(claude: ClaudeCodeLocator.find())
        else { return nil }
        let settings = env.settings.settings
        return ClaudeCodeChat(model: settings.liveChatModel, executable: claude,
                              pages: settings.fetchReferenceURLs ? env.referenceReader() : nil)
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
