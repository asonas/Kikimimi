import Foundation
import Testing
@testable import RecorderCore

private actor FakeSummarizer: LiveSummarizer {
    var changes: [Double] = []
    var asked: [String] = []
    var written: [(previous: String?, newLines: String)] = []
    var earlierSent: [EarlierMeeting?] = []
    var failure: (any Error)?
    var held: CheckedContinuation<Void, Never>?
    var holds = false

    func answer(_ values: [Double]) { changes = values }
    var checkFailure: (any Error)?

    func fail(_ error: any Error) { failure = error }
    func failChecks(_ error: any Error) { checkFailure = error }
    func recover() { failure = nil; checkFailure = nil }
    func hold() { holds = true }
    func release() { holds = false; held?.resume(); held = nil }

    func changed(previous: String, newLines: String) async throws -> Double {
        asked.append(newLines)
        if let checkFailure { throw checkFailure }
        return changes.isEmpty ? 0 : changes.removeFirst()
    }
    func summarize(previous: String?, newLines: String, earlier: EarlierSummary?) async throws -> String {
        written.append((previous, newLines))
        earlierSent.append(earlier?.meeting)
        if holds { await withCheckedContinuation { held = $0 } }
        if let failure { throw failure }
        return "## 話題\n- 要点\(written.count)"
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
    await waitUntil { summary.markdown != nil }
    #expect(await fake.asked.isEmpty)
    #expect(await fake.written.first?.previous == nil)
    #expect(try String(contentsOf: ref.folder.liveSummary, encoding: .utf8) == summary.markdown)
    summary.end()
}

// Lines judged not to change the summary are offered again with the next ones, so small changes add up.
@Test @MainActor func linesBelowTheThresholdAreCarriedToTheNextCheck() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.markdown != nil }
    let first = summary.markdown
    await fake.answer([0.3, 0.9])
    lines.add("相づち")
    await waitUntil { await fake.asked.count == 1 }
    #expect(await fake.written.count == 1)
    lines.add("決定")
    await waitUntil { await fake.written.count == 2 }
    let second = try #require(await fake.written.last)
    #expect(second.previous == first)
    #expect(second.newLines.contains("相づち") && second.newLines.contains("決定"))
    #expect(!second.newLines.contains("] 相手: a"))
    summary.end()
}

@Test @MainActor func tooMuchCarriedOverIsSummarizedWithoutTheCheck() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.markdown != nil }
    lines.add(String(repeating: "長", count: LiveSummary.carryLimit))
    await waitUntil { await fake.written.count == 2 }
    #expect(await fake.asked.isEmpty)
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
    #expect(summary.markdown == nil)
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
    await waitUntil { summary.markdown != nil }
    #expect(summary.state == .waiting)
    #expect(await fake.written.last?.newLines.contains("] 相手: a") == true)
    summary.end()
}

// A check that gets through clears the notice, even when it decides not to rewrite.
@Test @MainActor func aCheckThatGetsThroughClearsTheInterruption() async throws {
    let (store, ref, lease, root) = try await summarySession()
    defer { lease.release(); try? FileManager.default.removeItem(at: root) }
    let fake = FakeSummarizer(), lines = Lines()
    let summary = started(fake, lines, store, ref)
    for text in ["a", "b", "c"] { lines.add(text) }
    await waitUntil { summary.markdown != nil }
    await fake.failChecks(LiveSummaryError.unreachable("オフライン"))
    lines.add("d")
    await waitUntil { summary.state == .interrupted("オフライン") }
    await fake.recover()
    await waitUntil { summary.state == .waiting }
    #expect(await fake.written.count == 1)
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
    await waitUntil { summary.markdown != nil }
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
