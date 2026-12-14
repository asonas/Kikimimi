import Foundation
import Observation

/// Chat's network side. Both calls leave the machine.
public protocol ChatResponder: Sendable {
    /// One page per URL, in order. A page that cannot be fetched comes back with nil text; only cancellation throws.
    func fetch(_ urls: [URL]) async throws -> [ChatPage]
    /// `.text` carries the visible answer so far (cumulative, so a reader may skip to the newest). The stream ends with
    /// exactly one `.finished` on success. Cancelling the task that consumes it cancels the request.
    func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatProgress, any Error>
}

/// Everything one question sends, gathered from the session folder right before sending.
public struct ChatRequest: Sendable, Equatable {
    public let materials: SessionMaterials
    /// Already narrowed by `Vocabulary.relevant(to:)` to the entries this recording mentions.
    public let vocabulary: [VocabularyEntry]
    /// Every saved exchange, oldest first. The responder decides how many fit.
    public let history: [ChatExchange]
    public let question: String
    /// The pages of the links in `question`, in the order they appear there. They belong to the question, not to the
    /// recording.
    public let pages: [ChatPage]

    public init(materials: SessionMaterials, vocabulary: [VocabularyEntry] = [], history: [ChatExchange], question: String,
                pages: [ChatPage] = []) {
        self.materials = materials; self.vocabulary = vocabulary; self.history = history; self.question = question
        self.pages = pages
    }
}

public enum ChatProgress: Sendable, Equatable {
    case text(String)
    case finished(ChatReply)
}

public struct ChatReply: Sendable, Equatable {
    /// The visible answer, without the proposal section.
    public let text: String
    public let model: String
    /// Read from the answer's proposal section.
    public let proposals: [VocabularyProposal]

    public init(text: String, model: String, proposals: [VocabularyProposal] = []) {
        self.text = text; self.model = model; self.proposals = proposals
    }
}

public enum ChatError: Error, Sendable, Equatable, LocalizedError {
    /// The responder ended its stream without a `.finished`.
    case replyIncomplete
    case emptyReply
    case busy

    public var errorDescription: String? {
        switch self {
        case .replyIncomplete: "応答の受信が完了する前に接続が終了しました"
        case .emptyReply: "回答が空でした"
        case .busy: "回答を受け取っている間は、チャットを消せません"
        }
    }
}

/// What approving a proposal did, for its card to say.
public enum Approval: Sendable, Equatable {
    /// The vocabulary refused the values as edited, for this reason. Nothing changed.
    case refused(String)
    /// In the vocabulary, and this recording's transcript reads with it.
    case applied
    /// In the vocabulary, but this recording's transcript was left as it was. Its transcript tab offers to apply it.
    case notApplied(NotApplied)

    public enum NotApplied: Sendable, Equatable {
        /// A summary is reading the transcript, or the app is quitting.
        case transcriptInUse
        /// transcript.md is not what the app wrote last: edited by hand, or an earlier write of it failed.
        case handEdited
        case failed(String)
    }
}

/// The question being asked. In memory only: a turn reaches chat.jsonl only as a completed exchange.
public struct PendingQuestion: Sendable, Equatable, Identifiable {
    public enum Phase: Sendable, Equatable {
        /// The pages of the links in the question are being read. Only a question with a link that no earlier exchange
        /// read passes through here.
        case fetching
        /// The visible answer so far.
        case answering(String)
        /// The answer is complete and is being written. It can no longer be stopped.
        case saving(String)
        case failed(String)
    }

    public let id: UUID
    public let question: String
    public let askedAt: Date
    /// The pages of the question's links, in order. nil until they are read; kept for `retry`, so that a retry never reads
    /// them again.
    public internal(set) var pages: [ChatPage]?
    public internal(set) var phase: Phase
}

/// One recording's chat: the saved exchanges, and at most one question being answered. Everything a question sends is
/// gathered here, right before sending, through `SessionStore.materials(of:)`.
@MainActor @Observable
public final class SessionChat {
    public let ref: SessionRef
    public private(set) var exchanges: [ChatExchange] = []
    public private(set) var pending: PendingQuestion?
    public private(set) var loadError: String?
    /// The text being typed. Kept here so switching tabs does not lose it.
    public var draft = ""
    /// A question is being fetched for, answered or saved: nothing else is sent, and the chat cannot be cleared.
    public var isBusy: Bool {
        switch pending?.phase {
        case .fetching, .answering, .saving: true
        case .failed, nil: false
        }
    }

    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let vocabulary: VocabularyStore
    @ObservationIgnored private let makeResponder: @MainActor () -> (any ChatResponder)?
    @ObservationIgnored private let mayRewriteTranscript: @MainActor (SessionRef) -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sent: @MainActor () -> Void
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Every start and every stop moves it on, so a turn that was stopped cannot touch what a later one shows.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var clearing = false
    @ObservationIgnored private var historyVersion = 0

    /// `sent` runs after every turn whose request reached the provider, whatever its outcome: a request may have rotated
    /// the ChatGPT sign-in, which the app then refreshes. A turn that was stopped while it fetched pages never got there.
    /// `mayRewriteTranscript` is false while something has read the transcript and must not see it change, as an edit is.
    init(ref: SessionRef, store: SessionStore, vocabulary: VocabularyStore,
         responder: @escaping @MainActor () -> (any ChatResponder)?,
         mayRewriteTranscript: @escaping @MainActor (SessionRef) -> Bool = { _ in true },
         now: @escaping @Sendable () -> Date = { Date() }, sent: @escaping @MainActor () -> Void = {}) {
        self.ref = ref; self.store = store; self.vocabulary = vocabulary; self.makeResponder = responder
        self.mayRewriteTranscript = mayRewriteTranscript; self.now = now; self.sent = sent
    }

    /// Reads chat.jsonl. Safe to call again: a pending question is kept, and so is an exchange that was saved while this
    /// was reading.
    public func load() async {
        let version = historyVersion
        do {
            let saved = try await store.exchanges(of: ref)
            guard version == historyVersion else { return }
            exchanges = saved + exchanges.filter { kept in !saved.contains { $0.id == kept.id } }
            loadError = nil
        } catch { if version == historyVersion { loadError = error.localizedDescription } }
    }

    /// Asks `draft`. Ignored while a question is being answered or the draft is blank. A failed question is replaced.
    public func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isBusy, !clearing, !question.isEmpty else { return }
        pending = PendingQuestion(id: UUID(), question: question, askedAt: now(), phase: .answering(""))
        draft = ""
        start()
    }

    /// Asks the failed question again.
    public func retry() {
        guard !clearing, case .failed = pending?.phase else { return }
        pending?.phase = .answering("")
        start()
    }

    /// Drops the fetch or the answer in flight. Nothing is saved; the question stays, failed, ready for `retry`. An answer
    /// that is already complete and being written is not stopped.
    public func stop() {
        switch pending?.phase {
        case .fetching, .answering: break
        case .saving, .failed, nil: return
        }
        generation += 1
        task?.cancel()
        pending?.phase = .failed("回答を止めました")
    }

    /// Removes chat.jsonl and the failed question. Refused while a question is being answered.
    public func clear() async throws {
        guard !isBusy, !clearing else { throw ChatError.busy }
        clearing = true
        defer { clearing = false }
        try await store.clearChat(ref)
        historyVersion += 1
        loadError = nil
        exchanges = []
        pending = nil
    }

    /// How many places in this recording's transcript the proposal's own rules would change: what its card shows, and
    /// counts again as the user edits it. Lines the user edited by hand are left out, since rules never rewrite them.
    /// nil when the transcript cannot be read.
    public func occurrences(of proposal: VocabularyProposal) async -> Int? {
        let rules = proposal.rules
        guard !rules.isEmpty else { return 0 }
        guard let lines = try? await store.transcriptLines(of: ref) else { return nil }
        return lines.filter { $0.editID == nil }.reduce(0) { $0 + rules.changes(in: $1.text) }
    }

    /// Adds the proposal, as edited on its card, to the vocabulary, noting this recording as where it came from, then
    /// applies the vocabulary to this recording when its transcript may be rewritten. A hand-edited transcript.md is
    /// left as it is with nothing written. Other recordings change only when the user applies the vocabulary there.
    public func approve(_ proposal: VocabularyProposal) async -> Approval {
        do { try vocabulary.add(proposal, session: ref.id) }
        catch { return .refused(error.localizedDescription) }
        guard mayRewriteTranscript(ref) else { return .notApplied(.transcriptInUse) }
        do {
            switch try await store.applyRules(ref, vocabulary.vocabulary.rules, whenHandEdited: .skip) {
            case .applied, .unchanged: return .applied
            case .skippedHandEdited: return .notApplied(.handEdited)
            }
        }
        // The copy is saved and the recording reads with it; the transcript tab offers to write transcript.md again
        catch TranscriptEditError.markdownNotUpdated { return .applied }
        catch { return .notApplied(.failed(error.localizedDescription)) }
    }

    /// Waits for the turn that started last. For tests.
    func settle() async { await task?.value }

    private func start() {
        generation += 1
        let current = generation
        // Decided here, not in the task, so a question without a link to read never shows a fetch for a moment
        if let asked = pending, asked.pages == nil, !links(in: asked.question).missing.isEmpty { pending?.phase = .fetching }
        task = Task { await run(generation: current) }
    }

    /// The links of a question, and which of them an earlier exchange has not already read. A page with no text is read
    /// again: it may only have failed, or been left unread while fetching was off.
    private func links(in question: String) -> (urls: [URL], known: [URL: ChatPage], missing: [URL]) {
        let urls = ChatURLs.extract(question)
        var known: [URL: ChatPage] = [:]
        for page in exchanges.flatMap(\.pages) where page.text != nil { known[page.url] = page }
        return (urls, known, urls.filter { known[$0] == nil })
    }

    private func readPages(of asked: PendingQuestion, with responder: any ChatResponder) async throws -> [ChatPage] {
        if let held = asked.pages { return held }
        let (urls, known, missing) = links(in: asked.question)
        var read: [URL: ChatPage] = [:]
        if !missing.isEmpty { for page in try await responder.fetch(missing) { read[page.url] = page } }
        // In the order the question names them, whichever way each was got
        return urls.map { known[$0] ?? read[$0] ?? ChatPage(url: $0) }
    }

    /// A turn that was stopped (`generation` moved on) returns at once and leaves what is shown to whoever stopped it.
    /// That, and not the kind of error, tells a stop from a failure: a cancelled request may surface as any error.
    private func run(generation current: Int) async {
        guard generation == current, let asked = pending else { return }
        guard let responder = makeResponder() else {
            pending?.phase = .failed("設定を確認してください")
            return
        }
        var reachedResponder = false
        defer { if reachedResponder { sent() } }
        do {
            let pages = try await readPages(of: asked, with: responder)
            guard generation == current else { return }
            pending?.pages = pages
            pending?.phase = .answering("")
            let materials = try await store.materials(of: ref)
            guard generation == current else { return }
            reachedResponder = true
            var reply: ChatReply?
            let request = ChatRequest(materials: materials, vocabulary: vocabulary.vocabulary.relevant(to: materials),
                                      history: exchanges, question: asked.question, pages: pages)
            for try await progress in responder.answer(request) {
                guard generation == current else { return }
                switch progress {
                case .text(let text): pending?.phase = .answering(text)
                case .finished(let finished): reply = finished
                }
            }
            guard generation == current else { return }
            guard let reply else { throw ChatError.replyIncomplete }
            // "Register this word" may be answered with the section alone
            guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !reply.proposals.isEmpty else {
                throw ChatError.emptyReply
            }
            // Past the last check: the line goes to disk whatever happens next, so `stop` must not turn this into a
            // failure whose retry would write the answer a second time.
            pending?.phase = .saving(reply.text)
            let exchange = ChatExchange(id: asked.id, askedAt: asked.askedAt, answeredAt: now(), question: asked.question,
                                        pages: pages, answer: reply.text, model: reply.model, proposals: reply.proposals)
            try await store.appendExchange(ref, exchange)
            exchanges.append(exchange)
            pending = nil
        } catch {
            guard generation == current else { return }
            pending?.phase = .failed(error.localizedDescription)
        }
    }
}

/// One `SessionChat` per recording for the app's lifetime, so an answer keeps arriving when its page is closed.
@MainActor
public final class ChatSessions {
    private let store: SessionStore
    private let vocabulary: VocabularyStore
    private let responder: @MainActor () -> (any ChatResponder)?
    private let mayRewriteTranscript: @MainActor (SessionRef) -> Bool
    private let sent: @MainActor () -> Void
    /// By `SessionRef` like the summary jobs: a folder the user renamed is a new ref, with the folder it now has.
    private var chats: [SessionRef: SessionChat] = [:]

    public init(store: SessionStore, vocabulary: VocabularyStore,
                responder: @escaping @MainActor () -> (any ChatResponder)?,
                mayRewriteTranscript: @escaping @MainActor (SessionRef) -> Bool,
                sent: @escaping @MainActor () -> Void = {}) {
        self.store = store; self.vocabulary = vocabulary; self.responder = responder
        self.mayRewriteTranscript = mayRewriteTranscript; self.sent = sent
    }

    public func chat(for ref: SessionRef) -> SessionChat {
        if let chat = chats[ref] { return chat }
        let chat = SessionChat(ref: ref, store: store, vocabulary: vocabulary, responder: responder,
                               mayRewriteTranscript: mayRewriteTranscript, sent: sent)
        chats[ref] = chat
        return chat
    }

    public func isBusy(_ ref: SessionRef) -> Bool { chats[ref]?.isBusy ?? false }

    /// Provider switch, credential loss: stop every answer in flight.
    public func cancelAll() { for chat in chats.values { chat.stop() } }
}
