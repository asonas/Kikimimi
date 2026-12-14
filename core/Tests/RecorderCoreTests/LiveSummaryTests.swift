import Foundation
import Testing
@testable import RecorderCore

/// The map after `n` updates: the topic, and one more question for each update. A summarizer that reads like the real
/// one: what it returns is `previous` with something added, through `parse(_:extending:)`.
private func grown(_ previous: IssueGraph?, update n: Int) throws -> IssueGraph {
    let topic = previous == nil ? #"{"id":"t1","kind":"topic","text":"リリース日"},"# : ""
    return try IssueGraph.parse(Data(#"{"nodes":[\#(topic){"id":"q\#(n)","kind":"open","topic":"t1","text":"問い\#(n)"}]}"#.utf8),
                                extending: previous)
}

/// A map whose outline is about `characters` long: one topic and decisions of 100 characters each.
private func graph(outlineOf characters: Int) throws -> IssueGraph {
    let decisions = (0..<max(0, (characters - 120) / 103)).map {
        #"{"id":"d\#($0)","kind":"decision","topic":"t1","text":"\#(String(repeating: "決", count: 100))"}"#
    }
    return try IssueGraph.parse(Data(#"{"nodes":[{"id":"t1","kind":"topic","text":"リリース日"}\#(decisions.map { "," + $0 }.joined())]}"#.utf8))
}

enum LiveSummaryFailure: CaseIterable, Sendable {
    case rateLimited, unreadable
    var error: any Error {
        switch self {
        case .rateLimited: LiveSummaryError.rateLimited
        case .unreadable: IssueGraphError.malformed
        }
    }
}

private actor FakeSummarizer: LiveSummarizer {
    var changes: [Double] = []
    var asked: [(previous: String, newLines: String)] = []
    var written: [(previous: IssueGraph?, newLines: String)] = []
    var earlierSent: [EarlierMeeting?] = []
    var failure: (any Error)?
    /// Thrown by the next calls, one each, before `failure` and the replies apply.
    var failuresToCome: [any Error] = []
    /// Thrown by the next judgments, one each.
    var judgeFailuresToCome: [any Error] = []
    var replies: [IssueGraph] = []
    var held: CheckedContinuation<Void, Never>?
    var holds = false

    func answer(_ values: [Double]) { changes = values }
    var checkFailure: (any Error)?

    func fail(_ error: any Error) { failure = error }
    func failNext(_ errors: [any Error]) { failuresToCome = errors }
    func failNextJudgment(_ errors: [any Error]) { judgeFailuresToCome = errors }
    func reply(_ graphs: [IssueGraph]) { replies = graphs }
    func failChecks(_ error: any Error) { checkFailure = error }
    func recover() { failure = nil; checkFailure = nil }
    func hold() { holds = true }
    func release() { holds = false; held?.resume(); held = nil }

    func changed(previous: String, newLines: String) async throws -> Double {
        asked.append((previous, newLines))
        if !judgeFailuresToCome.isEmpty { throw judgeFailuresToCome.removeFirst() }
        if let checkFailure { throw checkFailure }
        return changes.isEmpty ? 0 : changes.removeFirst()
    }
    func update(previous: IssueGraph?, newLines: String, earlier: EarlierSummary?) async throws -> IssueGraph {
        written.append((previous, newLines))
        earlierSent.append(earlier?.meeting)
        if holds { await withCheckedContinuation { held = $0 } }
        if !failuresToCome.isEmpty { throw failuresToCome.removeFirst() }
        if let failure { throw failure }
        return try replies.isEmpty ? grown(previous, update: written.count) : replies.removeFirst()
    }
}

@MainActor private final class Lines {
    var all: [LiveLine] = []
    func add(_ text: String) { all.append(LiveLine(track: .remote, start: Double(all.count), end: Double(all.count) + 1, text: text)) }
}

@MainActor private func waitUntil(_ predicate: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition did not become true")
}

@MainActor private func summarySession() async throws -> (SessionStore, SessionRef, CaptureLease, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SessionStore(root: root)
    let (ref, lease) = try await store.create(SessionDraft(company: "Acme", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    return (store, ref, lease, root)
}

@MainActor private func started(_ fake: FakeSummarizer, _ lines: Lines, _ store: SessionStore, _ ref: SessionRef) -> LiveSummary {
    let summary = LiveSummary(store: store, summarizer: { fake })
    summary.interval = .milliseconds(10)
    summary.begin(ref) { lines.all }
    return summary
}

@Test @MainActor func theFirstSummaryWaitsForEnoughLinesAndSkipsTheCheck() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    lines.add("一つ目"); lines.add("二つ目")
    try await Task.sleep(for: .milliseconds(80))
    #expect(await fake.written.isEmpty)
    lines.add("三つ目")
    await waitUntil { summary.graph != nil }
    #expect(await fake.asked.isEmpty)
    #expect(await fake.written.first?.previous == nil)
    #expect(summary.outline?.sections.map(\.items) == [["リリース日"], [], ["問い1"], []])
    #expect(try String(contentsOf: ref.folder.liveSummary, encoding: .utf8) == summary.outline?.markdown)
    summary.end()
}

// ADR-0017: issue-map.json is the map of summary.md, so the live map never goes there.
@Test @MainActor func theLiveMapIsNotWrittenWhereTheMapOfTheSummaryIs() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    #expect(!FileManager.default.fileExists(atPath: ref.folder.issueMap.path))
    summary.end()
}

// Lines judged not to change the summary are offered again with the next ones, so small changes add up.
@Test @MainActor func linesBelowTheThresholdAreCarriedToTheNextCheck() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    let first = try #require(summary.graph)
    await fake.answer([0.3, 0.9])
    lines.add("相づち")
    await waitUntil { await fake.asked.count == 1 }
    #expect(await fake.written.count == 1)
    lines.add("決定")
    await waitUntil { await fake.written.count == 2 }
    let second = try #require(await fake.written.last)
    // The summarizer is given the map so far, and the judge its outline
    #expect(second.previous == first)
    #expect(await fake.asked.map(\.previous) == [IssueOutline(first).markdown, IssueOutline(first).markdown])
    #expect(second.newLines.contains("相づち") && second.newLines.contains("決定"))
    #expect(!second.newLines.contains("] 相手: a"))
    summary.end()
}

@Test @MainActor func theMapOnlyGrowsAndEachUpdateIsWhatTheNextOneStartsFrom() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    let first = try #require(summary.graph)
    await fake.answer([0.9])
    lines.add("d")
    await waitUntil { summary.outline?.sections[2].items.count == 2 }
    let second = try #require(summary.graph)
    #expect(Array(second.nodes.prefix(first.nodes.count)) == first.nodes)
    #expect(try String(contentsOf: ref.folder.liveSummary, encoding: .utf8) == IssueOutline(second).markdown)
    summary.end()
}

@Test @MainActor func tooMuchCarriedOverIsUpdatedWithoutTheCheck() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    lines.add(String(repeating: "長", count: LiveSummary.carryLimit))
    await waitUntil { await fake.written.count == 2 }
    #expect(await fake.asked.isEmpty)
    summary.end()
}

// The judge gets the outline with the carried lines, and the outline has no cap, so the lines carried before the
// judge is skipped shrink as the outline grows, and past a point the judge reads only the newest items: the judge's
// request stays under the size it had with a short outline.
@Test(arguments: [
    (100, 7_000, true),
    (6_000, 3_500, false),
    (6_000, 2_500, true),
    (9_500, 2_500, false),
    (9_500, 1_500, true),
    (20_000, 1_500, true),
])
@MainActor func aLongOutlineLeavesLessRoomForCarriedLinesBeforeTheCheckIsSkipped(outline: Int, carried: Int, judged: Bool) async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let first = try graph(outlineOf: outline)
    #expect(abs(IssueOutline(first).markdown.count - outline) < 150)
    await fake.reply([first])
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    lines.add(String(repeating: "長", count: carried))
    if judged {
        await waitUntil { await fake.asked.count == 1 }
        let asked = try #require(await fake.asked.first)
        #expect(asked.previous == IssueOutline(first).markdown(limit: LiveSummary.requestLimit - LiveSummary.minimumCarry))
        #expect(asked.previous.count + asked.newLines.count < LiveSummary.requestLimit)
        #expect(await fake.written.count == 1)
    } else {
        await waitUntil { await fake.written.count == 2 }
        #expect(await fake.asked.isEmpty)
    }
    summary.end()
}

// Stopping must not wait for the call, and its late result must not land in the folder being finalized.
@Test @MainActor func aResultArrivingAfterTheRecordingStoppedIsDropped() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.hold()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { await fake.written.count == 1 }
    summary.end()
    await fake.release()
    await summary.settle()
    #expect(summary.graph == nil)
    #expect(summary.outline == nil)
    #expect(summary.state == .off)
    #expect(!FileManager.default.fileExists(atPath: ref.folder.liveSummary.path))
}

// Turning the summary off or deleting the Jev key mid-recording must stop anything more leaving the machine.
@Test @MainActor func nothingIsSentOnceTheSummaryIsNoLongerAllowed() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    var allowed = true
    let summary = LiveSummary(store: store, summarizer: { fake })
    summary.interval = .milliseconds(10)
    summary.begin(ref, allowed: { allowed }) { lines.all }
    allowed = false
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.state == .off }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await fake.written.isEmpty)
    #expect(await fake.asked.isEmpty)
}

@Test @MainActor func aFailedSummaryStopsOnlyTheSummary() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.fail(CocoaError(.featureUnsupported))
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { if case .failed = summary.state { true } else { false } }
    lines.add("d")
    try await Task.sleep(for: .milliseconds(80))
    #expect(await fake.written.count == 1)
    summary.end()
}

// A reply the map cannot read is retried like a rate limit: the same lines at the next check, with no new judgment.
@Test(arguments: LiveSummaryFailure.allCases)
@MainActor func aReplyThatFailsOnceIsOfferedAgainWithoutAskingTheJudgeAgain(failure: LiveSummaryFailure) async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    await fake.answer([0.9])
    await fake.failNext([failure.error])
    lines.add("決定")
    await waitUntil { summary.outline?.sections[2].items.count == 2 }
    let attempts = await fake.written
    #expect(attempts.count == 3)
    #expect(attempts[1].newLines == attempts[2].newLines)
    #expect(attempts[1].previous == attempts[2].previous)
    #expect(await fake.asked.count == 1)
    #expect(summary.state == .waiting)
    summary.end()
}

@Test @MainActor func theFirstMapIsRetriedOnceToo() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.failNext([IssueGraphError.malformed])
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    #expect(await fake.written.count == 2)
    #expect(await fake.asked.isEmpty)
    summary.end()
}

// Only failures in a row stop it: a judgment that went through in between starts the count again.
@Test @MainActor func aFailureAfterAJudgmentThatWentThroughIsRetriedAgain() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    await fake.failNextJudgment([LiveSummaryError.rateLimited])
    await fake.answer([0.3, 0.9])
    lines.add("相づち")
    await waitUntil { await fake.asked.count == 2 }
    await fake.failNext([IssueGraphError.malformed])
    lines.add("決定")
    await waitUntil { summary.outline?.sections[2].items.count == 2 }
    #expect(await fake.written.count == 3)
    #expect(summary.state == .waiting)
    summary.end()
}

@Test(arguments: LiveSummaryFailure.allCases)
@MainActor func aSecondFailureInARowStopsTheSummary(failure: LiveSummaryFailure) async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.failNext([failure.error, failure.error])
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { if case .failed = summary.state { true } else { false } }
    lines.add("d")
    try await Task.sleep(for: .milliseconds(80))
    #expect(await fake.written.count == 2)
    #expect(summary.graph == nil)
    summary.end()
}

@Test @MainActor func anUnreadableReplyStopsTheSummaryWithAReasonThePanelCanShow() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.fail(IssueGraphError.changedKind("q1"))
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { if case .failed = summary.state { true } else { false } }
    #expect(summary.state == .failed("論点マップの返事を読み取れませんでした"))
    summary.end()
}

@Test func liveSummaryIsOffUnlessTurnedOn() throws {
    #expect(Settings().liveSummary == false)
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as! [String: Any]
    json.removeValue(forKey: "liveSummary")
    #expect(try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json)).liveSummary == false)
}

@Test func liveSummaryKeepsJevForSettingsSavedBeforeTheChoice() throws {
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as! [String: Any]
    json.removeValue(forKey: "liveSummaryJudge")
    #expect(try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json)).liveSummaryJudge == .jev)
}

// MARK: earlier summary

private let weeklyStart = Date(timeIntervalSince1970: 1_794_234_600)

/// An earlier recording of "weekly" with a summary, and the current one, in one folder.
@MainActor private func weeklySessions() async throws -> (SessionStore, SessionRef, EarlierMeeting, CaptureLease, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = TrackSource.mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1)
    let info = AppInfo(version: "1", build: "1", os: "test")
    func event(_ begin: Date) -> SessionEvent {
        SessionEvent(title: "週次定例", start: begin, end: begin.addingTimeInterval(3600), meetingURL: nil,
                     calendarTitle: "仕事", externalIdentifier: "weekly")
    }
    let before = weeklyStart.addingTimeInterval(-86_400)
    let earlierStore = SessionStore(root: root, now: { before })
    let (earlierRef, earlierLease) = try await earlierStore.create(
        SessionDraft(company: "週次定例", remote: .allSystemAudio, event: event(before)), mic: source, remote: .allSystemAudio, app: info)
    earlierLease.release()
    try await earlierStore.saveSummary(earlierRef, markdown: "## 未決のこと\n- 料金プランの扱い")
    let store = SessionStore(root: root, now: { weeklyStart })
    let (ref, lease) = try await store.create(
        SessionDraft(company: "週次定例", remote: .allSystemAudio, event: event(weeklyStart)), mic: source, remote: .allSystemAudio, app: info)
    let earlier = EarlierMeeting(id: try await earlierStore.meta(of: earlierRef).id, startedAt: before, title: "週次定例")
    return (store, ref, earlier, lease, root)
}

@Test @MainActor func theEarlierSummaryIsSentOnlyWhileTheSwitchIsOn() async throws {
    let (store, ref, earlier, lease, root) = try await weeklySessions()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    var on = true
    let summary = LiveSummary(store: store, summarizer: { fake })
    summary.interval = .milliseconds(10)
    summary.begin(ref, includeEarlier: { on }) { lines.all }
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { await fake.written.count == 1 }
    await waitUntil { summary.earlier != nil }
    #expect(await fake.earlierSent.first??.id == earlier.id)
    #expect(summary.earlier?.id == earlier.id)
    on = false
    await fake.answer([0.9])
    lines.add("d")
    await waitUntil { await fake.written.count == 2 }
    #expect(await fake.earlierSent.last! == nil)
    summary.end()
}

@Test @MainActor func nothingEarlierIsSentWhenTheSwitchIsOff() async throws {
    let (store, ref, _, lease, root) = try await weeklySessions()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    #expect(await fake.earlierSent == [nil])
    #expect(summary.earlier == nil)
    summary.end()
}

@Test @MainActor func anEarlierMeetingDoesNotOutliveTheRecording() async throws {
    let (store, ref, _, lease, root) = try await weeklySessions()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.hold()
    let summary = LiveSummary(store: store, summarizer: { fake })
    summary.interval = .milliseconds(10)
    summary.begin(ref, includeEarlier: { true }) { lines.all }
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { await fake.written.count == 1 }
    summary.end()
    await fake.release()
    await summary.settle()
    #expect(summary.earlier == nil)
}

@Test func theEarlierSummaryIsOffUnlessTurnedOn() throws {
    #expect(Settings().includeEarlierSummary == false)
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as! [String: Any]
    json.removeValue(forKey: "includeEarlierSummary")
    #expect(try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json)).includeEarlierSummary == false)
}

// Going offline mid-recording must not end the summary: it resumes, and the notice goes away, once a call gets through.
@Test @MainActor func anUnreachableServiceIsRetriedUntilItAnswers() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.fail(LiveSummaryError.unreachable("オフライン"))
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { await fake.written.count >= 2 }
    #expect(summary.state == .interrupted("オフライン"))
    await fake.recover()
    await waitUntil { summary.graph != nil }
    #expect(summary.state == .waiting)
    #expect(await fake.written.last?.newLines.contains("] 相手: a") == true)
    summary.end()
}

// A check that gets through clears the notice, even when it decides not to update.
@Test @MainActor func aCheckThatGetsThroughClearsTheInterruption() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    await fake.failChecks(LiveSummaryError.unreachable("オフライン"))
    lines.add("d")
    await waitUntil { summary.state == .interrupted("オフライン") }
    await fake.recover()
    await waitUntil { summary.state == .waiting }
    #expect(await fake.written.count == 1)
    summary.end()
}

// Being offline is not one of the failures in a row that stop the summary: the one retry is still there afterwards.
@Test @MainActor func anInterruptionDoesNotUseUpTheRetry() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    await fake.failNext([LiveSummaryError.unreachable("オフライン"), IssueGraphError.malformed])
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.graph != nil }
    #expect(await fake.written.count == 3)
    #expect(summary.state == .waiting)
    summary.end()
}
