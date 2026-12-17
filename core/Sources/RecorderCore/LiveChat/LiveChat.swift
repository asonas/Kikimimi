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

    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let makeAgent: @MainActor () -> (any LiveChatAgent)?
    @ObservationIgnored private let keep: @MainActor (SessionNote, SessionRef) async -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var snapshot: (@MainActor () async -> LiveChatSnapshot)?
    @ObservationIgnored private var agent: (any LiveChatAgent)?
    /// The task answering the one input that is not waiting.
    @ObservationIgnored private var running: Task<Void, Never>?
    /// Every start and every stop moves it on, so a turn that was stopped cannot touch what a later one shows.
    @ObservationIgnored private var generation = 0
    /// The pages read this recording that have text. A page that could not be read is tried again when a later input
    /// links to it.
    @ObservationIgnored private var pages: [URL: ChatPage] = [:]
    /// This recording's finished exchanges, oldest first: what an agent started later is given as the history.
    @ObservationIgnored private var exchanges: [LiveChatExchange] = []
    /// The last write to live-chat.jsonl or the notes. Each waits for the one before it, so the records land in the
    /// order things happened, and an input is on disk before anything about it is sent. Turns write only through here,
    /// so waiting for it is waiting for every write.
    @ObservationIgnored private var writes: Task<Void, Never>?
    @ObservationIgnored private var ending: Task<Void, Never>?
    /// Agents let go that may still be shutting down, so quitting does not leave one running: by `disconnect`, or by
    /// the end of a recording before this one. Each leaves the list once it has gone.
    @ObservationIgnored private var leaving: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var leavingCount = 0

    /// `agent` makes the agent when the first input needs one, and again after `disconnect`; nil when the chat may not
    /// send (no consent, no `claude`). `keep` adds a note to the recording and says whether it was saved.
    public init(store: SessionStore,
                agent: @escaping @MainActor () -> (any LiveChatAgent)?,
                keep: @escaping @MainActor (SessionNote, SessionRef) async -> Bool,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store; self.makeAgent = agent; self.keep = keep; self.now = now
    }

    /// Starts a recording's chat. `snapshot` is read right before each message. Calling it again for the same recording
    /// does nothing.
    public func begin(_ ref: SessionRef, snapshot: @escaping @MainActor () async -> LiveChatSnapshot) {
        guard ref != self.ref else { return }
        assert(self.ref == nil || ending != nil, "end() the previous recording first")
        self.ref = ref; self.snapshot = snapshot
        // The previous recording may still be shutting its agent down; quitting during this one waits for it too
        if let ending { leave(ending) }
        turns = []; pages = [:]; exchanges = []; ending = nil
    }

    /// Sends `draft`. While an input is being answered the new one waits its turn. Ignored for a blank draft or with no
    /// recording.
    public func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ref, ending == nil, !text.isEmpty else { return }
        let input = LiveChatInput(text: text, at: now())
        // Every link is kept; only the first `ChatURLs.limit` are read
        let links = ChatURLs.extract(text, limit: .max)
        var turn = LiveChatTurn(input: input)
        for url in links {
            turn.reply.apply(.toolStarted(AgentToolCall(id: Self.keepStep(url), kind: .keepURL, target: url.absoluteString)),
                             at: now())
        }
        turns.append(turn)
        draft = ""
        write { await self.takeIn(input, links: links, ref: ref) }
        advance()
    }

    /// Stops the input being answered. Its text is kept as a note; the next waiting input goes on.
    public func stop() {
        guard let ref, let turn = turns.first(where: { $0.phase == .reading || $0.phase == .answering }) else { return }
        generation += 1
        running?.cancel()
        running = nil
        close(turn.id, as: .stopped)
        keepAsMemo(turn.input, ref: ref)
        advance()
    }

    /// Consent withdrawn or the chat switched off: stops every open input, keeps each as a note, ends the agent. The cut
    /// is made before this returns, so nothing more is asked of that agent, whatever was already on its way. The task
    /// finishes once the notes are written and the agent has gone; `end` waits for it too. The turns stay on screen;
    /// the next input makes a new agent, which is given the recording from the start.
    @discardableResult
    public func disconnect() -> Task<Void, Never> {
        let (agent, written) = cut()
        let task = Task {
            await written?.value
            await agent?.shutdown()
        }
        leave(task)
        return task
    }

    private func leave(_ task: Task<Void, Never>) {
        let id = leavingCount
        leavingCount += 1
        leaving[id] = task
        Task { await task.value; leaving[id] = nil }
    }

    /// The recording is stopping or the app is quitting: as `disconnect`, then forgets the recording. Returns once the
    /// notes are written and every agent this chat let go has gone. Safe to call more than once and from more than one
    /// caller.
    public func end() async {
        if let ending { return await ending.value }
        let leaving = Array(self.leaving.values)
        guard let ref else {
            for task in leaving { await task.value }
            return
        }
        let (agent, written) = cut()
        let task = Task {
            await written?.value
            await agent?.shutdown()
            for task in leaving { await task.value }
            // A later recording may have begun meanwhile
            guard self.ref == ref else { return }
            self.ref = nil; snapshot = nil; turns = []; draft = ""; pages = [:]; exchanges = []; ending = nil
        }
        ending = task
        await task.value
    }

    /// Waits until no input is being answered and every write has landed. For tests.
    func settle() async {
        while true {
            let turn = running, written = writes
            await turn?.value
            await written?.value
            if running == nil, writes == written { return }
        }
    }

    /// Starts the oldest waiting input when none is being answered.
    private func advance() {
        guard running == nil, let ref, let snapshot, let index = turns.firstIndex(where: { $0.phase == .queued }) else { return }
        generation += 1
        let current = generation, input = turns[index].input
        // Decided here, not in the task, so an input without a link to read never shows reading for a moment
        turns[index].phase = ChatURLs.extract(input.text).allSatisfy { pages[$0] != nil } ? .answering : .reading
        running = Task { await run(input, ref: ref, snapshot: snapshot, generation: current) }
    }

    /// A turn that was stopped (`generation` moved on) returns at once and leaves what is shown to whoever stopped it.
    /// That, and not the kind of error, tells a stop from a failure: a cancelled reply may surface as any error, or as
    /// none. Every write is queued right after a check, so once a stop or an end has gone by, the turn writes nothing.
    private func run(_ input: LiveChatInput, ref: SessionRef, snapshot: @escaping @MainActor () async -> LiveChatSnapshot,
                     generation current: Int) async {
        await writes?.value
        guard generation == current else { return }
        defer { if generation == current { running = nil; advance() } }
        guard let agent = self.agent ?? makeAgent() else {
            fail(input, ref: ref, "Claude Codeを使えません")
            return
        }
        self.agent = agent
        var finished = false
        do {
            let pages = try await readLinks(of: input, with: agent, generation: current)
            var recording = await snapshot()
            guard generation == current else { return }
            recording.exchanges = exchanges
            let basis = recording.through
            update(input.id) { $0.phase = .answering; $0.sentAt = now(); $0.basis = basis }
            // Read to the end of the stream: leaving it early is how the agent is told to stop. The reply is complete at
            // its `.finished`, though, which a stop must not undo while the stream closes.
            for try await event in agent.reply(to: LiveChatMessage(input: input, pages: pages, snapshot: recording)) {
                guard generation == current else { return }
                guard !finished else { continue }
                update(input.id) { $0.reply.apply(event, at: now()) }
                if case .finished(let end) = event {
                    finished = true
                    finish(input, ref: ref, pages: pages, basis: basis, keepsInput: end.keepsInput)
                }
            }
            guard generation == current, !finished else { return }
            throw LiveChatError.replyIncomplete
        } catch {
            guard generation == current, !finished else { return }
            fail(input, ref: ref, error.localizedDescription)
        }
    }

    /// The pages of the input's links, in the order it names them. A link read earlier this recording is not read again.
    private func readLinks(of input: LiveChatInput, with agent: any LiveChatAgent, generation current: Int) async throws -> [ChatPage] {
        let links = ChatURLs.extract(input.text)
        let unread = links.filter { pages[$0] == nil }
        var read: [URL: ChatPage] = [:]
        if !unread.isEmpty {
            update(input.id) { turn in
                for url in unread {
                    turn.reply.apply(.toolStarted(AgentToolCall(id: Self.readStep(url), kind: .readPage, target: url.absoluteString)),
                                     at: now())
                }
            }
            let fetched = try await agent.read(unread)
            guard generation == current else { throw CancellationError() }
            for (url, page) in zip(unread, fetched) { read[url] = page }
            for url in unread {
                let page = read[url]
                if let page, page.text != nil { pages[url] = page }
                let state: AgentToolCall.State = page?.text == nil ? .pageUnavailable(page?.failure ?? .unknown) : .done
                update(input.id) { $0.reply.endTool(Self.readStep(url), state: state) }
            }
        }
        let supplied = links.map { pages[$0] ?? read[$0] ?? ChatPage(url: $0) }
        // A cached page is still a source, even though this turn did not have to fetch it again.
        update(input.id) { turn in
            turn.reply.sources = supplied.compactMap { page in
                guard page.text != nil else { return nil }
                return AgentSource(title: page.title ?? "", url: page.url)
            }
        }
        return supplied
    }

    /// The reply is complete. The turn leaves the open ones at once, so a stop or a disconnect that comes while its notes
    /// are written cannot keep the input a second time.
    private func finish(_ input: LiveChatInput, ref: SessionRef, pages: [ChatPage], basis: Double?, keepsInput: Bool) {
        let answeredAt = now()
        update(input.id) { $0.phase = .finished; $0.finishedAt = answeredAt }
        guard let reply = turns.first(where: { $0.id == input.id })?.reply else { return }
        write {
            let kept = keepsInput ? await self.keepMemo(input, ref: ref) : false
            let exchange = LiveChatExchange(id: input.id, input: input.text, askedAt: input.at, answeredAt: answeredAt,
                                            answer: reply.answer, basis: basis, pages: pages, keptInput: kept, model: reply.model)
            // A later recording may have begun while the memo was kept
            if self.ref == ref { self.exchanges.append(exchange) }
            // The input is on disk already, and the notes hold what was to be kept: only the answer's line is lost
            try? await self.store.appendLiveChat(ref, .exchange(exchange))
        }
    }

    /// The agent could not answer the input: it is kept as a memo instead.
    private func fail(_ input: LiveChatInput, ref: SessionRef, _ reason: String) {
        close(input.id, as: .failed(reason))
        keepAsMemo(input, ref: ref)
    }

    /// Fails every open turn and keeps each as a memo, and lets go of the agent, before anything else can run: an input
    /// sent from here on makes a new agent. Returns the agent to shut down and the writes to wait for.
    private func cut() -> (agent: (any LiveChatAgent)?, writes: Task<Void, Never>?) {
        generation += 1
        running?.cancel()
        running = nil
        let agent = self.agent
        self.agent = nil
        if let ref {
            for turn in turns where turn.isOpen {
                fail(turn.input, ref: ref, "Claude Codeとのチャットを終えました")
            }
        }
        return (agent, writes)
    }

    /// Writes the input down, then keeps each of its links as a URL note.
    private func takeIn(_ input: LiveChatInput, links: [URL], ref: SessionRef) async {
        let written = (try? await store.appendLiveChat(ref, .input(input))) != nil
        for url in links { _ = await keepNote(input.note(.url(url)), step: Self.keepStep(url), of: input.id, ref: ref) }
        // Off the disk, the input would be gone with the screen if the agent then said not to keep it
        if !written { _ = await keepMemo(input, ref: ref) }
    }

    private func keepAsMemo(_ input: LiveChatInput, ref: SessionRef) {
        write { _ = await self.keepMemo(input, ref: ref) }
    }

    /// Keeps the input as a memo, word for word, once. A bare link leaves its URL note only. Says whether the recording
    /// has the memo.
    private func keepMemo(_ input: LiveChatInput, ref: SessionRef) async -> Bool {
        guard !input.isBareURL else { return false }
        if let kept = memoStep(of: input.id) { return kept.state == .done }
        let step = AgentToolCall(id: "keep-memo", kind: .keepMemo, target: input.firstLine)
        update(input.id) { $0.reply.apply(.toolStarted(step), at: now()) }
        return await keepNote(input.note(.memo(input.text)), step: step.id, of: input.id, ref: ref)
    }

    private func keepNote(_ note: SessionNote, step: String, of turn: UUID, ref: SessionRef) async -> Bool {
        let saved = await keep(note, ref)
        update(turn) { $0.reply.apply(.toolEnded(id: step, failure: saved ? nil : "保存できませんでした"), at: now()) }
        return saved
    }

    private func memoStep(of turn: UUID) -> AgentToolCall? {
        for case .tool(let call) in turns.first(where: { $0.id == turn })?.reply.blocks ?? [] where call.kind == .keepMemo {
            return call
        }
        return nil
    }

    /// Ends a turn that gets no more of its reply.
    private func close(_ turn: UUID, as phase: LiveChatTurn.Phase) {
        update(turn) { $0.phase = phase; $0.reply.close(at: now()) }
    }

    /// A turn that is gone (the recording was forgotten) is left alone.
    private func update(_ turn: UUID, _ change: (inout LiveChatTurn) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == turn }) else { return }
        change(&turns[index])
    }

    private func write(_ work: @escaping @MainActor () async -> Void) {
        let previous = writes
        writes = Task {
            await previous?.value
            await work()
        }
    }

    /// The app's steps are named apart from the agent's tool calls, whose ids Claude Code gives.
    private static func keepStep(_ url: URL) -> String { "keep-url-\(url.absoluteString)" }
    private static func readStep(_ url: URL) -> String { "read-\(url.absoluteString)" }
}

enum LiveChatError: Error, LocalizedError {
    /// The agent ended its stream without a `.finished`.
    case replyIncomplete

    var errorDescription: String? { "応答が途中で終わりました" }
}

private extension LiveChatInput {
    /// One link and nothing else: its URL note is all it leaves.
    var isBareURL: Bool {
        guard case .url(let url) = SessionNote.classify(text) else { return false }
        // A domain written without its scheme got no URL note, so it is kept as a memo
        return ChatURLs.extract(text).contains(url)
    }

    /// What a step that keeps the input shows of it.
    var firstLine: String { text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text }
}
