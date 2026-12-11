import Foundation
@testable import RecorderCore
import Testing

private let askedAt = Date(timeIntervalSince1970: 5_000)

/// Stands in for the provider and the web. Each `answer` call is one stream, which the test drives by hand unless
/// `autoReply` is set. `fetch` reads every page, with a title and a text of its own, unless `fetchHandler` says otherwise.
private final class FakeResponder: ChatResponder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ChatRequest] = []
    private var fetched: [[URL]] = []
    private var handler: (@Sendable ([URL]) async throws -> [ChatPage])?
    private var streams: [AsyncThrowingStream<ChatProgress, any Error>.Continuation] = []
    private var ended = 0
    private var reply: String?

    var requests: [ChatRequest] { lock.withLock { calls } }
    /// Streams whose consumer went away, which is how a real responder learns that its request is cancelled.
    var terminated: Int { lock.withLock { ended } }
    var autoReply: String? {
        get { lock.withLock { reply } }
        set { lock.withLock { reply = newValue } }
    }
    /// What each `fetch` was asked for, in order.
    var fetches: [[URL]] { lock.withLock { fetched } }
    var fetchHandler: (@Sendable ([URL]) async throws -> [ChatPage])? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    func fetch(_ urls: [URL]) async throws -> [ChatPage] {
        lock.withLock { fetched.append(urls) }
        if let handler = fetchHandler { return try await handler(urls) }
        return urls.map { Self.page($0) }
    }

    static func page(_ url: URL) -> ChatPage { ChatPage(url: url, title: "題 \(url.lastPathComponent)", text: "本文 \(url.lastPathComponent)") }

    func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatProgress, any Error> {
        let (stream, continuation) = AsyncThrowingStream<ChatProgress, any Error>.makeStream()
        continuation.onTermination = { [self] _ in lock.withLock { ended += 1 } }
        let call = lock.withLock { () -> Int in
            calls.append(request); streams.append(continuation)
            return calls.count - 1
        }
        if let reply = autoReply { complete(reply, call: call) }
        // A request nobody answers ends in a failure instead of keeping a test waiting for ever. Later than `waitUntil` gives up.
        Task { try? await Task.sleep(for: .seconds(10)); continuation.finish(throwing: Failure()) }
        return stream
    }

    func say(_ text: String, call: Int) { stream(call).yield(.text(text)) }

    func complete(_ text: String, call: Int, model: String = "fake-model", proposals: [VocabularyProposal] = []) {
        let stream = stream(call)
        stream.yield(.text(text))
        stream.yield(.finished(ChatReply(text: text, model: model, proposals: proposals)))
        stream.finish()
    }

    func end(call: Int, throwing error: (any Error)? = nil) { stream(call).finish(throwing: error) }

    private func stream(_ call: Int) -> AsyncThrowingStream<ChatProgress, any Error>.Continuation { lock.withLock { streams[call] } }
}

private struct Failure: LocalizedError { var errorDescription: String? { "接続に失敗しました" } }

private final class SendGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var reached = false
    private var armed = true
    var isBlocked: Bool { lock.withLock { reached && armed } }
    func block() {
        lock.withLock { reached = true }
        semaphore.wait()
    }
    func release() { lock.withLock { armed = false }; semaphore.signal() }
}

@MainActor private final class Counter { var value = 0 }

/// Holds a fetch until the test lets it go. A fetch that is cancelled meanwhile notes it, and goes on as one that ignores
/// the cancellation would.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func open() { lock.withLock { isOpen = true } }
    func wait() async {
        while !lock.withLock({ isOpen }) {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { lock.withLock { cancelled = true }; return }
        }
    }
}

private let linkA = URL(string: "https://example.com/a")!
private let linkB = URL(string: "https://example.com/b")!

@MainActor private func waitUntil(_ predicate: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition did not become true")
}

private func note(_ id: String, _ start: Double, _ text: String) -> TimelineSegment {
    .init(id: id, start: start, end: start + 1, speaker: .me, text: text, avgLogprob: -0.1, noSpeechProb: 0, compressionRatio: 1)
}

private struct Fixture {
    let store: SessionStore
    let root: URL

    /// A recording with a transcript, with no capture holding it.
    func recording(title: String = "定例") async throws -> SessionRef {
        let (ref, lease) = try await store.create(.init(title: title, remote: .allSystemAudio),
            mic: .mic(deviceUID: "fake", deviceName: "Fake", channel: 1, deviceChannels: 1),
            remote: .allSystemAudio, app: .init(version: "1", build: "1", os: "test"))
        lease.release()
        try await store.saveTranscription(ref, .init(
            schemaVersion: SegmentsFile.currentSchemaVersion, createdAt: askedAt,
            transcriber: .init(engine: "fake", engineVersion: nil, model: "fake", language: "ja", chunking: "vad"),
            tracks: .init(me: .transcribed, remote: .transcribed),
            segments: [note("a", 0, "おはよう"), note("b", 3.5, "決まったのは来週の金曜です")]))
        return ref
    }

    /// A store of the vocabulary.json kept with these recordings. Stores made by separate calls share only the file.
    @MainActor func vocabulary() -> VocabularyStore { VocabularyStore(file: root.appendingPathComponent("vocabulary.json")) }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func fixture(atomicWrite: (@Sendable (Data, URL) throws -> Void)? = nil) -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = atomicWrite.map { SessionStore(root: root, atomicWrite: $0) } ?? SessionStore(root: root)
    return Fixture(store: store, root: root)
}

@MainActor private func makeChat(_ ref: SessionRef, in fixture: Fixture, responding fake: FakeResponder?,
                             sent: Counter? = nil, vocabulary: VocabularyStore? = nil) -> SessionChat {
    SessionChat(ref: ref, store: fixture.store, vocabulary: vocabulary ?? fixture.vocabulary(), responder: { fake },
                now: { askedAt }, sent: { sent?.value += 1 })
}

@Test @MainActor func anAnswerIsSavedOnceAndOnlyWhenItIsComplete() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)

    chat.draft = "  決まった事は?  "
    chat.send()
    #expect(chat.draft.isEmpty)
    await waitUntil { fake.requests.count == 1 }
    fake.say("来週の", call: 0)
    await waitUntil { chat.pending?.phase == .answering("来週の") }
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)
    #expect(chat.exchanges.isEmpty)

    fake.complete("来週の金曜です [00:00:03]", call: 0, model: "gpt-6.1-sol")
    await chat.settle()

    let saved = try await fixture.store.exchanges(of: ref)
    #expect(saved.count == 1)
    #expect(saved.first?.question == "決まった事は?")
    #expect(saved.first?.answer == "来週の金曜です [00:00:03]")
    #expect(saved.first?.model == "gpt-6.1-sol")
    #expect(saved.first?.askedAt == askedAt)
    #expect(chat.exchanges == saved)
    #expect(chat.pending == nil)
    #expect(!chat.isBusy)
}

@Test @MainActor func stoppingSavesNothingKeepsTheQuestionAndRetryAsksItOnce() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "決まった事は?"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    fake.say("来週の", call: 0)
    await waitUntil { chat.pending?.phase == .answering("来週の") }

    chat.stop()
    // The request is cancelled, not only ignored
    await waitUntil { fake.terminated == 1 }
    // What the provider still sends after the stop is not read
    fake.complete("来週の金曜です", call: 0)
    await chat.settle()

    #expect(chat.pending?.question == "決まった事は?")
    #expect(chat.pending?.phase == .failed("回答を止めました"))
    #expect(!chat.isBusy)
    #expect(chat.exchanges.isEmpty)
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)

    chat.retry()
    chat.retry()
    await waitUntil { fake.requests.count == 2 }
    fake.complete("金曜です", call: 1)
    await chat.settle()

    #expect(fake.requests.map(\.question) == ["決まった事は?", "決まった事は?"])
    let saved = try await fixture.store.exchanges(of: ref)
    #expect(saved.map(\.answer) == ["金曜です"])
    #expect(chat.pending == nil)
    #expect(fake.requests.count == 2)
}

@Test @MainActor func cancelAllStopsEveryRecordingsAnswerAndSavesNothing() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let first = try await fixture.recording(title: "一つ目"), second = try await fixture.recording(title: "二つ目")
    let fake = FakeResponder()
    let sessions = ChatSessions(store: fixture.store, vocabulary: fixture.vocabulary(), responder: { fake },
                                mayRewriteTranscript: { _ in true })
    #expect(sessions.chat(for: first) === sessions.chat(for: first))
    #expect(sessions.chat(for: first) !== sessions.chat(for: second))
    for ref in [first, second] {
        sessions.chat(for: ref).draft = "質問"
        sessions.chat(for: ref).send()
    }
    await waitUntil { fake.requests.count == 2 }
    #expect(sessions.isBusy(first) && sessions.isBusy(second))

    sessions.cancelAll()
    fake.complete("遅れた回答", call: 0)
    fake.complete("遅れた回答", call: 1)
    for ref in [first, second] { await sessions.chat(for: ref).settle() }

    for ref in [first, second] {
        #expect(!sessions.isBusy(ref))
        #expect(sessions.chat(for: ref).pending?.phase == .failed("回答を止めました"))
        #expect(try await fixture.store.exchanges(of: ref).isEmpty)
    }
}

@Test @MainActor func aFailureOrAnIncompleteAnswerSavesNothingAndTheQuestionCanBeAskedAgain() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "質問"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    fake.say("途中まで", call: 0)
    fake.end(call: 0, throwing: Failure())
    await chat.settle()
    #expect(chat.pending?.phase == .failed("接続に失敗しました"))

    // A stream that ends without a finished reply, and a reply with nothing in it, are not answers either
    chat.retry()
    await waitUntil { fake.requests.count == 2 }
    fake.say("途中まで", call: 1)
    fake.end(call: 1)
    await chat.settle()
    #expect(chat.pending?.phase == .failed(ChatError.replyIncomplete.localizedDescription))

    chat.retry()
    await waitUntil { fake.requests.count == 3 }
    fake.complete(" \n", call: 2)
    await chat.settle()
    #expect(chat.pending?.phase == .failed(ChatError.emptyReply.localizedDescription))
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)
    #expect(chat.exchanges.isEmpty)

    chat.retry()
    await waitUntil { fake.requests.count == 4 }
    fake.complete("金曜です", call: 3)
    await chat.settle()
    #expect(try await fixture.store.exchanges(of: ref).map(\.answer) == ["金曜です"])
    #expect(fake.requests.map(\.question) == Array(repeating: "質問", count: 4))
}

@Test @MainActor func onlyOneQuestionIsSentAtATime() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "一つ目"
    chat.send()
    await waitUntil { fake.requests.count == 1 }

    chat.draft = "二つ目"
    chat.send()
    chat.retry()
    #expect(chat.draft == "二つ目")
    #expect(chat.pending?.question == "一つ目")

    fake.complete("一つ目の回答", call: 0)
    await chat.settle()
    #expect(fake.requests.count == 1)
    #expect(try await fixture.store.exchanges(of: ref).map(\.question) == ["一つ目"])

    // A blank draft is not a question
    chat.draft = " \n "
    chat.send()
    #expect(chat.pending == nil)
    #expect(fake.requests.count == 1)
}

@Test @MainActor func aStopWhileTheAnswerIsBeingWrittenLeavesItAloneSoRetryCannotWriteItTwice() async throws {
    let gate = SendGate()
    defer { gate.release() }
    let fixture = fixture(atomicWrite: { data, url in
        if url.lastPathComponent == "summary.md" { gate.block() }
        try data.write(to: url, options: .atomic)
    })
    defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "質問"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    // The store is busy with something else when the answer is complete, so the write waits behind it
    let occupied = Task { try await fixture.store.saveSummary(ref, markdown: "x") }
    await waitUntil { gate.isBlocked }
    fake.complete("金曜です", call: 0)
    await waitUntil { chat.pending?.phase == .saving("金曜です") }

    chat.stop()
    chat.retry()
    #expect(chat.pending?.phase == .saving("金曜です"))
    #expect(chat.isBusy)
    gate.release()
    try await occupied.value
    await chat.settle()

    #expect(try await fixture.store.exchanges(of: ref).map(\.answer) == ["金曜です"])
    #expect(chat.exchanges.map(\.answer) == ["金曜です"])
    #expect(chat.pending == nil)
    #expect(fake.requests.count == 1)
}

// A stopped turn can still fail afterwards, here because the recording is read late; the user was told it was stopped
@Test @MainActor func aStoppedTurnThatFailsLaterDoesNotReplaceWhatTheStopShowed() async throws {
    let gate = SendGate()
    defer { gate.release() }
    let fixture = fixture(atomicWrite: { data, url in
        if url.lastPathComponent == "summary.md" { gate.block() }
        try data.write(to: url, options: .atomic)
    })
    defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), sent = Counter(), asked = Counter()
    let chat = SessionChat(ref: ref, store: fixture.store, vocabulary: fixture.vocabulary(),
                           responder: { asked.value += 1; return fake }, now: { askedAt }, sent: { sent.value += 1 })
    let occupied = Task { try await fixture.store.saveSummary(ref, markdown: "x") }
    await waitUntil { gate.isBlocked }
    chat.draft = "質問"
    chat.send()
    // The turn is past its start, waiting to read the recording behind the busy store
    await waitUntil { asked.value == 1 }

    chat.stop()
    try FileManager.default.removeItem(at: ref.folder.transcript)
    gate.release()
    try await occupied.value
    await chat.settle()

    #expect(chat.pending?.phase == .failed("回答を止めました"))
    #expect(fake.requests.isEmpty)
    #expect(sent.value == 0)
}

@Test @MainActor func eachQuestionSendsTheSavedHistoryAndWhatTheRecordingHoldsNow() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "回答"

    chat.draft = "一つ目"
    chat.send()
    await chat.settle()
    chat.draft = "二つ目"
    chat.send()
    await chat.settle()

    let requests = fake.requests
    #expect(requests.map(\.question) == ["一つ目", "二つ目"])
    #expect(requests[0].history.isEmpty)
    #expect(requests[1].history == Array(chat.exchanges.prefix(1)))
    #expect(chat.exchanges.count == 2)
    let materials = try await fixture.store.materials(of: ref)
    #expect(requests.map(\.materials) == [materials, materials])
    #expect(materials.transcript.contains("決まったのは来週の金曜です"))
}

@Test @MainActor func aSavedChatIsLoadedAgainWithoutLosingOrRepeatingAnything() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let earlier = ChatExchange(id: UUID(), askedAt: askedAt, answeredAt: askedAt, question: "前の質問", pages: [], answer: "前の回答", model: "m")
    try await fixture.store.appendExchange(ref, earlier)
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "回答"

    await chat.load()
    #expect(chat.exchanges == [earlier])
    chat.draft = "質問"
    chat.send()
    await chat.settle()
    await chat.load()

    #expect(chat.exchanges.map(\.question) == ["前の質問", "質問"])
    #expect(fake.requests.first?.history == [earlier])
    #expect(chat.loadError == nil)

    // A chat that cannot be read says so and keeps what it has
    try FileManager.default.removeItem(at: ref.folder.chat)
    try FileManager.default.createDirectory(at: ref.folder.chat, withIntermediateDirectories: false)
    await chat.load()
    #expect(chat.loadError != nil)
    #expect(chat.exchanges.count == 2)
}

@Test @MainActor func aChatThatCannotBeWrittenFailsTheTurnInsteadOfLosingItQuietly() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let capture = try #require(CaptureLease.acquire(ref.folder.lock))
    defer { capture.release() }
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "金曜です"

    chat.draft = "質問"
    chat.send()
    await chat.settle()
    #expect(chat.exchanges.isEmpty)
    guard case .failed = chat.pending?.phase else { Issue.record("expected a failed question"); return }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.chat.path))

    capture.release()
    chat.retry()
    await chat.settle()
    #expect(try await fixture.store.exchanges(of: ref).map(\.answer) == ["金曜です"])
    #expect(chat.pending == nil)
}

@Test @MainActor func withoutAResponderTheQuestionFailsBeforeAnythingIsSentAndWaitsForOne() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), sent = Counter()
    fake.autoReply = "金曜です"
    var available = false
    let chat = SessionChat(ref: ref, store: fixture.store, vocabulary: fixture.vocabulary(),
                           responder: { available ? fake : nil }, now: { askedAt }, sent: { sent.value += 1 })

    chat.draft = "質問"
    chat.send()
    await chat.settle()
    #expect(chat.pending?.phase == .failed("設定を確認してください"))
    #expect(sent.value == 0)

    available = true
    chat.retry()
    await chat.settle()
    #expect(try await fixture.store.exchanges(of: ref).map(\.answer) == ["金曜です"])
    #expect(sent.value == 1)
}

@Test @MainActor func aTurnStoppedBeforeItStartedKeepsTheStopMessageEvenWithoutAResponder() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let chat = SessionChat(ref: ref, store: fixture.store, vocabulary: fixture.vocabulary(), responder: { nil },
                           now: { askedAt })

    chat.draft = "質問"
    chat.send()
    chat.stop()
    await chat.settle()

    #expect(chat.pending?.phase == .failed("回答を止めました"))
}

@Test @MainActor func sentRunsAfterEveryTurnThatReachedTheResponder() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), sent = Counter()
    let chat = makeChat(ref, in: fixture, responding: fake, sent: sent)

    chat.draft = "一つ目"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    fake.complete("回答", call: 0)
    await chat.settle()
    #expect(sent.value == 1)

    chat.draft = "二つ目"
    chat.send()
    await waitUntil { fake.requests.count == 2 }
    fake.end(call: 1, throwing: Failure())
    await chat.settle()
    #expect(sent.value == 2)

    chat.retry()
    await waitUntil { fake.requests.count == 3 }
    chat.stop()
    await chat.settle()
    #expect(sent.value == 3)
}

@Test @MainActor func clearingRemovesTheChatButNotWhileAnAnswerIsComing() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "質問"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    await #expect(throws: ChatError.busy) { try await chat.clear() }

    fake.complete("回答", call: 0)
    await chat.settle()
    chat.draft = "失敗する質問"
    chat.send()
    await waitUntil { fake.requests.count == 2 }
    fake.end(call: 1, throwing: Failure())
    await chat.settle()
    #expect(chat.exchanges.count == 1 && chat.pending != nil)

    try await chat.clear()

    #expect(chat.exchanges.isEmpty)
    #expect(chat.pending == nil)
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.chat.path))
}

@Test @MainActor func aQuestionWithLinksReadsTheirPagesBeforeTheAnswerAndSavesThemWithTheExchange() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    let latch = Latch()
    fake.fetchHandler = { urls in await latch.wait(); return urls.map(FakeResponder.page) }

    chat.draft = "https://example.com/a と https://example.com/b を比べて"
    chat.send()
    #expect(chat.pending?.phase == .fetching)
    await waitUntil { fake.fetches.count == 1 }
    #expect(chat.isBusy)
    await #expect(throws: ChatError.busy) { try await chat.clear() }
    #expect(fake.requests.isEmpty)
    #expect(fake.fetches == [[linkA, linkB]])

    latch.open()
    await waitUntil { fake.requests.count == 1 }
    let pages = [FakeResponder.page(linkA), FakeResponder.page(linkB)]
    #expect(chat.pending?.phase == .answering(""))
    #expect(chat.pending?.pages == pages)
    #expect(fake.requests[0].pages == pages)

    fake.complete("違いは二つです", call: 0)
    await chat.settle()
    #expect(try await fixture.store.exchanges(of: ref).map(\.pages) == [pages])
    #expect(chat.exchanges.map(\.pages) == [pages])
}

@Test @MainActor func aQuestionWithoutLinksFetchesNothingAndNeverShowsAFetch() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "回答"

    chat.draft = "決まった事は? example.com は関係ない"
    chat.send()
    #expect(chat.pending?.phase == .answering(""))
    await chat.settle()

    #expect(fake.fetches.isEmpty)
    #expect(fake.requests.map(\.pages) == [[]])
    #expect(chat.exchanges.map(\.pages) == [[]])
}

@Test @MainActor func aLinkAnEarlierExchangeReadIsNotFetchedAgainAndTheNewExchangeCarriesItsPage() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "回答"
    let pageB = FakeResponder.page(linkB)
    // What the page said then, not what it says now
    let earlier = ChatPage(url: linkA, title: "古い題", text: "古い本文")
    try await fixture.store.appendExchange(ref, ChatExchange(id: UUID(), askedAt: askedAt, answeredAt: askedAt, question: "https://example.com/a は?",
                                                              pages: [earlier], answer: "回答", model: "m"))
    await chat.load()

    chat.draft = "https://example.com/b と https://example.com/a を比べて"
    chat.send()
    await chat.settle()
    #expect(fake.fetches == [[linkB]])
    // In the order the question names them
    #expect(fake.requests[0].pages == [pageB, earlier])
    #expect(chat.exchanges.last?.pages == [pageB, earlier])

    chat.draft = "https://example.com/a をもう一度"
    chat.send()
    #expect(chat.pending?.phase == .answering(""))
    await chat.settle()
    #expect(fake.fetches == [[linkB]])
    #expect(fake.requests[1].pages == [earlier])
    #expect(try await fixture.store.exchanges(of: ref).last?.pages == [earlier])
}

@Test @MainActor func aPageThatWasNotReadIsFetchedAgainTheNextTime() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    fake.autoReply = "回答"
    fake.fetchHandler = { urls in urls.map { ChatPage(url: $0) } }

    chat.draft = "https://example.com/a は?"
    chat.send()
    await chat.settle()
    #expect(chat.exchanges.map(\.pages) == [[ChatPage(url: linkA)]])

    fake.fetchHandler = nil
    chat.draft = "https://example.com/a を読んで"
    chat.send()
    await chat.settle()
    #expect(fake.fetches == [[linkA], [linkA]])
    #expect(chat.exchanges.last?.pages == [FakeResponder.page(linkA)])
}

@Test @MainActor func stoppingWhileFetchingCancelsItSavesNothingAndRetryFetchesAgain() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), sent = Counter()
    let chat = makeChat(ref, in: fixture, responding: fake, sent: sent)
    let latch = Latch()
    // Goes on after the cancellation as a fetch that ignores it would, and returns pages
    fake.fetchHandler = { urls in await latch.wait(); return urls.map(FakeResponder.page) }

    chat.draft = "https://example.com/a は?"
    chat.send()
    await waitUntil { fake.fetches.count == 1 }
    chat.stop()
    await waitUntil { latch.wasCancelled }
    await chat.settle()

    #expect(chat.pending?.phase == .failed("回答を止めました"))
    #expect(chat.pending?.pages == nil)
    #expect(!chat.isBusy)
    #expect(fake.requests.isEmpty)
    #expect(sent.value == 0)
    #expect(chat.exchanges.isEmpty)
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)

    fake.fetchHandler = nil
    fake.autoReply = "回答"
    chat.retry()
    await chat.settle()
    #expect(fake.fetches == [[linkA], [linkA]])
    #expect(try await fixture.store.exchanges(of: ref).map(\.pages) == [[FakeResponder.page(linkA)]])
    #expect(chat.pending == nil)
}

@Test @MainActor func cancelAllStopsAFetchInFlightToo() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder()
    let sessions = ChatSessions(store: fixture.store, vocabulary: fixture.vocabulary(), responder: { fake },
                                mayRewriteTranscript: { _ in true })
    fake.fetchHandler = { _ in try await Task.sleep(for: .seconds(30)); return [] }
    let chat = sessions.chat(for: ref)
    chat.draft = "https://example.com/a は?"
    chat.send()
    await waitUntil { fake.fetches.count == 1 }
    #expect(sessions.isBusy(ref))

    sessions.cancelAll()
    await chat.settle()

    #expect(!sessions.isBusy(ref))
    #expect(chat.pending?.phase == .failed("回答を止めました"))
    #expect(fake.requests.isEmpty)
    #expect(try await fixture.store.exchanges(of: ref).isEmpty)
}

@Test @MainActor func aRetryAfterAFailedAnswerKeepsThePagesAndDoesNotFetchAgain() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    chat.draft = "https://example.com/a は?"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    fake.end(call: 0, throwing: Failure())
    await chat.settle()
    #expect(chat.pending?.phase == .failed("接続に失敗しました"))
    #expect(chat.pending?.pages == [FakeResponder.page(linkA)])

    chat.retry()
    #expect(chat.pending?.phase == .answering(""))
    await waitUntil { fake.requests.count == 2 }
    fake.complete("回答", call: 1)
    await chat.settle()

    #expect(fake.fetches == [[linkA]])
    #expect(fake.requests[1].pages == [FakeResponder.page(linkA)])
    #expect(try await fixture.store.exchanges(of: ref).map(\.pages) == [[FakeResponder.page(linkA)]])
}

private func proposal(_ term: String, _ heard: [String] = [], note: String? = nil) -> VocabularyProposal {
    VocabularyProposal(term: term, heard: heard, note: note)
}

@Test @MainActor func aQuestionSendsOnlyTheVocabularyTheRecordingMentions() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let vocabulary = fixture.vocabulary()
    let mentioned = try vocabulary.add(proposal("Kinyobi", ["金曜"]), session: nil)
    try vocabulary.add(proposal("Kikimimi", ["ききみみ"]), session: nil)
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake, vocabulary: vocabulary)
    fake.autoReply = "回答"

    chat.draft = "質問"
    chat.send()
    await chat.settle()

    #expect(fake.requests.map(\.vocabulary) == [[mentioned]])
}

@Test @MainActor func anAnswersProposalsAreSavedWithItEvenWhenTheyAreAllItHas() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let fake = FakeResponder(), chat = makeChat(ref, in: fixture, responding: fake)
    let proposed = [proposal("Kinyobi", ["金曜"], note: "曜日"), proposal("WhisperKit")]

    chat.draft = "用語は?"
    chat.send()
    await waitUntil { fake.requests.count == 1 }
    fake.complete("金曜は誤認識です", call: 0, proposals: proposed)
    await chat.settle()
    // Asked only to register a word, the model may answer with the section alone
    chat.draft = "「Cohere」を登録して"
    chat.send()
    await waitUntil { fake.requests.count == 2 }
    fake.complete("", call: 1, proposals: [proposal("Cohere")])
    await chat.settle()

    let saved = try await fixture.store.exchanges(of: ref)
    #expect(saved.map(\.answer) == ["金曜は誤認識です", ""])
    #expect(saved.map(\.proposals) == [proposed, [proposal("Cohere")]])
    #expect(chat.exchanges == saved)
    #expect(chat.pending == nil)
}

@Test @MainActor func theCardCountsWhereTheProposalWouldChangeTheTranscriptOutsideEditedLines() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let chat = makeChat(ref, in: fixture, responding: nil)

    #expect(await chat.occurrences(of: proposal("Kinyobi", ["金曜"])) == 1)
    #expect(await chat.occurrences(of: proposal("Kinyobi", ["金曜", "来週", "おはよう"])) == 3)
    #expect(await chat.occurrences(of: proposal("Kinyobi", ["土曜"])) == 0)
    // No rule: a term on its own, and a heard form the vocabulary would refuse
    #expect(await chat.occurrences(of: proposal("Kinyobi")) == 0)
    #expect(await chat.occurrences(of: proposal("Kinyobi", ["金"])) == 0)

    let edited = try #require(try await fixture.store.transcriptLines(of: ref)?.first { $0.text.contains("金曜") })
    try await fixture.store.saveEdit(ref, replacing: edited, text: "決まったのは来週の金曜です")
    #expect(await chat.occurrences(of: proposal("Kinyobi", ["金曜", "おはよう"])) == 1)
}

@Test @MainActor func approvingAddsTheCardsValuesWithThisRecordingOrTellsWhyNot() async throws {
    let fixture = fixture(); defer { fixture.cleanUp() }
    let ref = try await fixture.recording()
    let vocabulary = fixture.vocabulary()
    let chat = makeChat(ref, in: fixture, responding: nil, vocabulary: vocabulary)

    #expect(await chat.approve(proposal(" Kinyobi ", ["金曜"], note: "曜日")) == .applied)
    let entry = try #require(vocabulary.vocabulary.entries.first)
    #expect((entry.term, entry.heard, entry.note, entry.session) == ("Kinyobi", ["金曜"], "曜日", ref.id))
    #expect(fixture.vocabulary().vocabulary == vocabulary.vocabulary)

    #expect(await chat.approve(proposal("Kikimimi", ["き"])) == .refused(VocabularyError.heardTooShort("き").localizedDescription))
    #expect(await chat.approve(proposal("Kinyou", ["金曜"]))
            == .refused(VocabularyError.heardBelongsTo(heard: "金曜", term: "Kinyobi").localizedDescription))
    #expect(vocabulary.vocabulary.entries == [entry])
}
