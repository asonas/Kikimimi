import Foundation
import Observation

/// The chat beside a recording: the user's inputs, one agent answering them one at a time, and the memos and URLs they
/// leave in the recording's notes. One per app, reused by each recording.
///
/// Nothing typed is lost. An input is written to live-chat.jsonl when it is sent. Each URL in it becomes a URL note
/// at once. The rest becomes a memo when the agent says the input holds something to remember, or, whatever the input
/// is, when the agent cannot answer it: stopped, failed, no agent, the recording stopped, the app quit.
@MainActor @Observable
public final class LiveChat {
    public private(set) var ref: SessionRef?
    /// This recording's inputs in the order they were sent, with what became of each.
    public private(set) var turns: [LiveChatTurn] = []
    /// The text being typed.
    public var draft = ""

    /// `agent` makes the agent when the first input needs one, and again after `disconnect`; nil when the chat may not
    /// send (no consent, no `claude`). `keep` adds a note to the recording and says whether it was saved.
    public init(store: SessionStore,
                agent: @escaping @MainActor () -> (any LiveChatAgent)?,
                keep: @escaping @MainActor (SessionNote, SessionRef) async -> Bool,
                now: @escaping @Sendable () -> Date = { Date() }) {
        fatalError("not implemented")
    }

    /// Starts a recording's chat. `snapshot` is read right before each message. Calling it again for the same recording
    /// does nothing.
    public func begin(_ ref: SessionRef, snapshot: @escaping @MainActor () async -> LiveChatSnapshot) {
        fatalError("not implemented")
    }

    /// Sends `draft`. While an input is being answered the new one waits its turn. Ignored for a blank draft or with no
    /// recording.
    public func send() {
        fatalError("not implemented")
    }

    /// Stops the input being answered. Its text is kept as a note; the next waiting input goes on.
    public func stop() {
        fatalError("not implemented")
    }

    /// Consent withdrawn or the agent's settings changed: stops every open input, keeps each as a note, ends the agent.
    /// The turns stay on screen; the next input makes a new agent, which is given the recording from the start.
    public func disconnect() async {
        fatalError("not implemented")
    }

    /// The recording is stopping or the app is quitting: as `disconnect`, then forgets the recording. Returns once the
    /// notes are written and the agent has gone. Safe to call more than once and from more than one caller.
    public func end() async {
        fatalError("not implemented")
    }
}
