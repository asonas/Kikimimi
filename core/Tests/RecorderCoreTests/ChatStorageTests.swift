import Foundation
@testable import RecorderCore
import Testing

private func chatSession() async throws -> (store: SessionStore, ref: SessionRef, lease: CaptureLease, root: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(SessionDraft(company: "Acme", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease, root)
}

private func exchange(_ question: String, answer: String = "回答", askedAt: Double = 1_000, pages: [ChatPage] = []) -> ChatExchange {
    ChatExchange(id: UUID(), askedAt: Date(timeIntervalSince1970: askedAt), answeredAt: Date(timeIntervalSince1970: askedAt + 19),
                 question: question, pages: pages, answer: answer, model: "gpt-6.1-sol")
}

private func lines(of url: URL) throws -> [String] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
}

@Test func exchangesComeBackAsAppendedOneLineEach() async throws {
    let (store, ref, lease, root) = try await chatSession()
    defer { try? FileManager.default.removeItem(at: root) }
    lease.release()
    let spec = URL(string: "https://example.com/spec")!
    let first = exchange("決まったことを3行で。\nhttps://example.com/spec", answer: "- 次回まで\n- 確認\n\n```\n\"quoted\"\n```",
                         pages: [ChatPage(url: spec, title: "仕様", text: "本文"), ChatPage(url: URL(string: "https://example.com/gone")!)])
    // Not on a whole second: the file keeps seconds only, and an exchange equals what is read back
    let second = ChatExchange(id: UUID(), askedAt: Date(timeIntervalSince1970: 2_000.75),
                              answeredAt: Date(timeIntervalSince1970: 2_031.25), question: "次は?", pages: [], answer: "回答2", model: "m")
    try await store.appendExchange(ref, first)
    try await store.appendExchange(ref, second)

    #expect(try await store.exchanges(of: ref) == [first, second])
    #expect(second.askedAt == Date(timeIntervalSince1970: 2_000))
    #expect(try lines(of: ref.folder.chat).count == 2)
}

@Test func aSessionWithoutAChatHasNoExchangesAndClearingItIsFine() async throws {
    let (store, ref, lease, root) = try await chatSession()
    defer { try? FileManager.default.removeItem(at: root) }
    lease.release()
    #expect(try await store.exchanges(of: ref).isEmpty)
    try await store.clearChat(ref)

    try await store.appendExchange(ref, exchange("質問"))
    try await store.clearChat(ref)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.chat.path))
    #expect(try await store.exchanges(of: ref).isEmpty)
}

@Test func linesThatDoNotDecodeAreSkippedWhereverTheyAre() async throws {
    let (store, ref, lease, root) = try await chatSession()
    defer { try? FileManager.default.removeItem(at: root) }
    lease.release()
    let before = exchange("前", askedAt: 1_000), newer = exchange("新しい版の行", askedAt: 2_000), after = exchange("後", askedAt: 3_000)
    try await store.appendExchange(ref, before)
    try await store.appendExchange(ref, newer)
    let saved = try lines(of: ref.folder.chat)
    let fromANewerBuild = saved[1].replacingOccurrences(of: #""model":"#, with: #""proposals":[{"term":"Kikimimi"}],"model":"#)
    #expect(fromANewerBuild != saved[1])
    let text = [saved[0], "not json at all", #"{"id":"6A1E0C55-0000-0000-0000-000000000000","question":"key missing"}"#, fromANewerBuild]
    try Data((text.joined(separator: "\n") + "\n").utf8).write(to: ref.folder.chat)
    try await store.appendExchange(ref, after)

    #expect(try await store.exchanges(of: ref) == [before, newer, after])
}

// The line a crash cut short, and then the next exchange written after it
@Test func anExchangeAppendedAfterACutShortLineIsReadBackWithTheOnesBeforeIt() async throws {
    let (store, ref, lease, root) = try await chatSession()
    defer { try? FileManager.default.removeItem(at: root) }
    lease.release()
    let kept = exchange("残る", askedAt: 1_000), next = exchange("次", askedAt: 2_000)
    try await store.appendExchange(ref, kept)
    let whole = try Data(contentsOf: ref.folder.chat)
    try (whole + whole.prefix(whole.count / 2)).write(to: ref.folder.chat)
    #expect(try await store.exchanges(of: ref) == [kept])

    try await store.appendExchange(ref, next)

    #expect(try await store.exchanges(of: ref) == [kept, next])
}

@Test func nothingIsWrittenOrRemovedWhileTheCaptureLeaseIsHeld() async throws {
    let (store, ref, lease, root) = try await chatSession()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: (any Error).self) { try await store.appendExchange(ref, exchange("質問")) }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.chat.path))
    await #expect(throws: (any Error).self) { try await store.clearChat(ref) }

    // The same calls go through once the lease is released
    lease.release()
    let saved = exchange("質問")
    try await store.appendExchange(ref, saved)
    #expect(try await store.exchanges(of: ref) == [saved])

    let capturing = try #require(CaptureLease.acquire(ref.folder.lock))
    defer { capturing.release() }
    await #expect(throws: (any Error).self) { try await store.appendExchange(ref, exchange("二つ目")) }
    await #expect(throws: (any Error).self) { try await store.clearChat(ref) }
    #expect(try await store.exchanges(of: ref) == [saved])
}
