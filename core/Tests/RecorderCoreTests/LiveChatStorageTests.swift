import Foundation
import Testing
@testable import RecorderCore

/// A recording still being captured: the live chat writes while the lease is held.
private func recording() async throws -> (store: SessionStore, ref: SessionRef, lease: CaptureLease, root: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(SessionDraft(title: "定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease, root)
}

private func input(_ text: String, at seconds: Double) -> LiveChatInput {
    LiveChatInput(text: text, at: Date(timeIntervalSince1970: seconds), clock: { 812.375 })
}

private func exchange(answering input: LiveChatInput) -> LiveChatExchange {
    LiveChatExchange(id: input.id, input: input.text, askedAt: input.at, answeredAt: Date(timeIntervalSince1970: 2_031.25),
                     answer: "来週の金曜です", basis: 744.5,
                     pages: [ChatPage(url: URL(string: "https://example.com/spec")!, title: "仕様", text: "本文"),
                             ChatPage(url: URL(string: "https://example.com/gone")!)],
                     keptInput: true, model: "claude-sonnet")
}

@Test func failureHintsAreForDisplayOnlyAndLeaveThePageOnDiskUnchanged() throws {
    let url = URL(string: "https://example.com/closed")!
    let stored = try JSONEncoder().encode(ChatPage(url: url, failure: .loginRequired))
    #expect(try JSONDecoder().decode(ChatPage.self, from: stored) == ChatPage(url: url))
    #expect(try JSONSerialization.jsonObject(with: stored) as? [String: String] == ["url": url.absoluteString])
}

@Test func theLiveChatIsWrittenWhileTheRecordingHoldsItsLease() async throws {
    let (store, ref, lease, root) = try await recording()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    #expect(CaptureLease.isHeld(ref.folder.lock))
    #expect(try await store.liveChat(of: ref).isEmpty)

    // Not on a whole second: the file keeps seconds only, and a record equals what is read back
    let asked = input("決まった事は?\nhttps://example.com/spec", at: 2_000.75)
    let answered = exchange(answering: asked)
    try await store.appendLiveChat(ref, .input(asked))
    try await store.appendLiveChat(ref, .input(input("予算は上限あり", at: 2_010)))
    try await store.appendLiveChat(ref, .exchange(answered))

    let read = try await store.liveChat(of: ref)
    #expect(read.count == 3)
    #expect(read.first == .input(asked))
    #expect(read.last == .exchange(answered))
    #expect(asked.at == Date(timeIntervalSince1970: 2_000))
    #expect(asked.hostSeconds == 812.375)
    #expect(answered.answeredAt == Date(timeIntervalSince1970: 2_031))
    #expect(try String(contentsOf: ref.folder.liveChat, encoding: .utf8).split(separator: "\n").count == 3)
}

// The line a crash cut short, a kind this build does not know, and then the next record written after them
@Test func linesThatDoNotDecodeAreSkippedAndTheRestSurvive() async throws {
    let (store, ref, lease, root) = try await recording()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let kept = input("残る", at: 1_000), next = input("次", at: 2_000)
    try await store.appendLiveChat(ref, .input(kept))
    let whole = try Data(contentsOf: ref.folder.liveChat)
    let unknown = Data(#"{"kind":"reaction","reaction":{"emoji":"+1"}}"#.utf8) + Data([10])
    try (whole + unknown + whole.prefix(whole.count / 2)).write(to: ref.folder.liveChat)
    #expect(try await store.liveChat(of: ref) == [.input(kept)])

    try await store.appendLiveChat(ref, .input(next))

    #expect(try await store.liveChat(of: ref) == [.input(kept), .input(next)])
}
