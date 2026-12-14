import Foundation
import Testing
@testable import RecorderCore

private let startedAt = Date(timeIntervalSince1970: 10_000)

private func line(_ text: String, at start: Double, id: UUID = UUID()) -> LiveLine {
    LiveLine(id: id, track: .remote, start: start, end: start + 2, text: text)
}

private func exchange(_ input: String) -> LiveChatExchange {
    LiveChatExchange(id: UUID(), input: input, askedAt: startedAt, answeredAt: startedAt.addingTimeInterval(5), answer: "回答",
                     basis: nil, pages: [], keptInput: false, model: "sonnet")
}

@Test func aFreshContextIsGivenEverythingTheRecordingHas() {
    let note = SessionNote(kind: .memo("予算は上限あり"), at: startedAt)
    let earlier = exchange("決まった事は?")
    let snapshot = LiveChatSnapshot(startedAt: startedAt, lines: [line("こんにちは", at: 0), line("始めます", at: 3)],
                                    outline: "## 話題\n- 予算", notes: [note], exchanges: [earlier])

    let delta = LiveChatContext().delta(for: snapshot)

    #expect(delta == LiveChatDelta(lines: snapshot.lines, outline: "## 話題\n- 予算", notes: [note], history: [earlier]))
}

@Test func aRecordedDeltaIsNotGivenAgain() {
    let snapshot = LiveChatSnapshot(startedAt: startedAt, lines: [line("こんにちは", at: 0)], outline: "## 話題\n- 予算",
                                    notes: [SessionNote(kind: .memo("メモ"), at: startedAt)], exchanges: [exchange("質問")])
    var context = LiveChatContext()
    context.record(context.delta(for: snapshot))

    #expect(context.delta(for: snapshot) == LiveChatDelta())
    #expect(!context.isFresh)
}

@Test func onlyWhatCameAfterTheLastMessageIsNew() {
    let first = line("こんにちは", at: 0), memo = SessionNote(kind: .memo("前のメモ"), at: startedAt)
    var context = LiveChatContext()
    context.record(context.delta(for: LiveChatSnapshot(startedAt: startedAt, lines: [first], notes: [memo])))

    let next = line("次の議題です", at: 4), url = SessionNote(kind: .url(URL(string: "https://example.com/spec")!), at: startedAt)
    let delta = context.delta(for: LiveChatSnapshot(startedAt: startedAt, lines: [first, next], notes: [memo, url],
                                                    exchanges: [exchange("質問")]))

    #expect(delta.lines == [next])
    #expect(delta.notes == [url])
    #expect(delta.rewritten.isEmpty)
    // The agent that answered has its own exchanges in its context already
    #expect(delta.history.isEmpty)
}

@Test func aLineWhoseTextChangedIsGivenAgainAsRewrittenOnce() {
    let id = UUID(), other = line("そのまま", at: 0)
    var context = LiveChatContext()
    context.record(context.delta(for: LiveChatSnapshot(startedAt: startedAt, lines: [other, line("らいしゅう", at: 3, id: id)])))

    let rewritten = line("来週", at: 3, id: id)
    let snapshot = LiveChatSnapshot(startedAt: startedAt, lines: [other, rewritten])
    let delta = context.delta(for: snapshot)
    #expect(delta.rewritten == [rewritten])
    #expect(delta.lines.isEmpty)

    context.record(delta)
    #expect(context.delta(for: snapshot) == LiveChatDelta())
}

@Test func theOutlineIsGivenWhenItChangesAndNeverTakenBack() {
    var context = LiveChatContext()
    #expect(context.delta(for: LiveChatSnapshot(startedAt: startedAt)).outline == nil)

    context.record(context.delta(for: LiveChatSnapshot(startedAt: startedAt, outline: "## 話題\n- 予算")))
    #expect(context.delta(for: LiveChatSnapshot(startedAt: startedAt, outline: "## 話題\n- 予算")).outline == nil)
    #expect(context.delta(for: LiveChatSnapshot(startedAt: startedAt)).outline == nil)

    let grown = "## 話題\n- 予算\n- 日程"
    let delta = context.delta(for: LiveChatSnapshot(startedAt: startedAt, outline: grown))
    #expect(delta.outline == grown)
    context.record(delta)
    #expect(context.delta(for: LiveChatSnapshot(startedAt: startedAt, outline: grown)).outline == nil)
}

// A message that could not be written was never given: the next one carries it as well
@Test func aDeltaThatWasNotRecordedIsGivenWithTheNextOne() {
    let first = line("こんにちは", at: 0), next = line("次です", at: 3)
    let context = LiveChatContext()
    _ = context.delta(for: LiveChatSnapshot(startedAt: startedAt, lines: [first], exchanges: [exchange("質問")]))

    let delta = context.delta(for: LiveChatSnapshot(startedAt: startedAt, lines: [first, next], exchanges: [exchange("質問")]))
    #expect(delta.lines == [first, next])
    #expect(delta.history.count == 1)
}
