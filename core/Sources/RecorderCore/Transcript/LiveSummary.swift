import Foundation
import Observation

/// Live summary port. Both calls leave the machine.
public protocol LiveSummarizer: Sendable {
    /// Probability, 0 to 1, that `newLines` change the points `previous` lists enough to update the map.
    func changed(previous: String, newLines: String) async throws -> Double
    /// The map after `newLines`: `previous` with what the lines add (`IssueGraph.parse(_:extending:)`), so a map only
    /// grows. `earlier` is for reference only; it is not given to `changed`.
    func update(previous: IssueGraph?, newLines: String, earlier: EarlierSummary?) async throws -> IssueGraph
}

public enum LiveSummaryError: Error, Sendable, Equatable {
    /// Retried once at the next check.
    case rateLimited
    /// The service could not be reached (offline, timed out, server error). Retried at every check until a call goes
    /// through. Carries why, for display.
    case unreachable(String)
}

public enum LiveSummaryState: Sendable, Equatable {
    case off, waiting, updating
    /// A call could not reach the service; the same lines are offered again at the next check.
    case interrupted(String)
    case failed(String)
}

/// Keeps the issue map of the conversation so far while recording, for display. Every `interval`, lines closed since the
/// last update are offered: the first update is made once there are `firstLines`; after that, only when the summarizer
/// judges the new lines change what the map lists (`threshold`), or when they pass the carry limit. Checks run one at a
/// time. Never reports back to the recording: a failure ends only this. An unreachable service does not end it.
@MainActor @Observable
public final class LiveSummary {
    public private(set) var state: LiveSummaryState = .off
    /// The map so far. It only grows: each update is the last map with what the new lines added.
    public private(set) var graph: IssueGraph?
    public private(set) var updatedAt: Date?
    /// The earlier recording whose summary was sent with the last summary of this recording. nil until one was.
    public private(set) var earlier: EarlierMeeting?
    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let makeSummarizer: @MainActor () -> any LiveSummarizer
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ending: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored var interval = Duration.seconds(20)
    static let threshold = 0.7
    static let firstLines = 3
    /// Lines carried over this long go straight to an update, keeping each check well inside Jev's request limit.
    static let carryLimit = 8_000
    /// The judge reads the outline with the carried lines, and the outline has no cap, so the lines left to carry shrink
    /// as it grows: the judge's request stays under `requestLimit` characters. `minimumCarry` keeps a long outline from
    /// sending every few lines straight to an update; past `requestLimit - minimumCarry` the judge reads only the newest
    /// items of each section. A judge that misses an older item can only ask for one update too many.
    static let requestLimit = 9_000
    static let minimumCarry = 2_000

    /// What the map lists, in the form the judge reads and `live-summary.md` holds. nil until the first update.
    public var outline: IssueOutline? { graph.map { IssueOutline($0) } }

    public init(store: SessionStore, summarizer: @escaping @MainActor () -> any LiveSummarizer) {
        self.store = store; self.makeSummarizer = summarizer
    }

    /// `lines`: the closed lines of the recording so far, read at each check. `allowed` is asked before anything is
    /// sent: turning the summary off, or losing what it sends with, ends it. `includeEarlier` is asked before each
    /// update: turning it off stops the earlier summary going out from the next one.
    public func begin(_ ref: SessionRef, allowed: @escaping @MainActor () -> Bool = { true },
                      includeEarlier: @escaping @MainActor () -> Bool = { false },
                      lines: @escaping @MainActor () -> [LiveLine]) {
        precondition(task == nil, "end() the previous recording first")
        generation += 1
        let current = generation, store = store, summarizer = makeSummarizer(), interval = interval
        graph = nil; updatedAt = nil; earlier = nil; state = .waiting
        task = Task { [weak self] in
            var summarized = 0
            /// Lines up to here were already judged; with nothing new, the same question is not asked again.
            var checked = 0
            var retried = false
            /// The judge said to update, but the update did not go through: retry it without asking again
            var approved = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.generation == current else { return }
                let all = lines()
                guard all.count > summarized, all.count > checked else { continue }
                let fresh = Array(all[summarized...])
                let meta = try? await store.meta(of: ref)
                let text = fresh.map { Self.format($0, meta: meta) }.joined(separator: "\n")
                // Asked right before each call: settings may change while anything above was awaited
                let mayStillSend = { () -> Bool in
                    guard !Task.isCancelled, self.generation == current else { return false }
                    if allowed() { return true }
                    self.end()
                    return false
                }
                do {
                    if let previous = self.graph {
                        let outline = IssueOutline(previous).markdown(limit: Self.requestLimit - Self.minimumCarry)
                        if text.count < Self.carriedLimit(outline: outline.count), !approved {
                            guard mayStillSend() else { return }
                            let changed = try await summarizer.changed(previous: outline, newLines: text)
                            try Task.checkCancellation()
                            checked = all.count
                            // Only failures in a row stop the summary, and this call went through
                            retried = false
                            // and an earlier interruption is over
                            self.state = .waiting
                            guard changed >= Self.threshold else { continue }
                            approved = true
                        }
                    } else if fresh.count < Self.firstLines {
                        continue
                    }
                    // Looked up fresh each time: a recording trashed meanwhile, or a switch turned on later, must not go stale
                    var sending = includeEarlier() ? try? await store.earlierSummary(of: ref) : nil
                    guard mayStillSend() else { return }
                    if !includeEarlier() { sending = nil }
                    self.state = .updating
                    let result = try await summarizer.update(previous: self.graph, newLines: text, earlier: sending)
                    // A result arriving after the recording stopped must not write into a folder being finalized
                    try Task.checkCancellation()
                    guard self.generation == current else { return }
                    try await store.saveLiveSummary(ref, markdown: IssueOutline(result).markdown)
                    try Task.checkCancellation()
                    self.graph = result; self.updatedAt = Date(); self.state = .waiting
                    if let sending { self.earlier = sending.meeting }
                    summarized = all.count
                    retried = false
                    approved = false
                } catch is CancellationError {
                    return
                } catch let error where !retried && Self.isWorthRetrying(error) {
                    guard !Task.isCancelled, self.generation == current else { return }
                    retried = true
                    // Offer the same lines again at the next check, without waiting for new ones
                    checked = summarized
                    self.state = .waiting
                } catch LiveSummaryError.unreachable(let reason) {
                    guard !Task.isCancelled, self.generation == current else { return }
                    // Offer the same lines again at the next check; `approved` keeps a judged rewrite from being asked again
                    checked = summarized
                    self.state = .interrupted(reason)
                } catch {
                    if !Task.isCancelled, self.generation == current { self.state = .failed(error.localizedDescription) }
                    return
                }
            }
        }
    }

    /// Returns at once; a call still running is cancelled and its result dropped. The summary is cleared: a later
    /// recording without a live summary does not call `begin`. It stays in the recording's `live-summary.md`.
    public func end() {
        task?.cancel()
        ending = task
        task = nil
        generation += 1
        graph = nil; updatedAt = nil; earlier = nil
        state = .off
    }

    /// Waits for the work of the last ended recording. For tests.
    func settle() async { await ending?.value; ending = nil }

    /// How many characters of carried lines go straight to an update, given the outline's length.
    static func carriedLimit(outline: Int) -> Int { max(minimumCarry, min(carryLimit, requestLimit - outline)) }

    /// A rate limit, or a reply the map could not read: one in a row is waited out, the next stops the summary.
    private static func isWorthRetrying(_ error: any Error) -> Bool {
        error is IssueGraphError || (error as? LiveSummaryError) == .rateLimited
    }

    static func format(_ line: LiveLine, meta: SessionMeta?) -> String {
        let seconds = meta.map { line.timelineSeconds(in: $0) } ?? line.start
        return "[\(TranscriptTimestamp.format(seconds))] \(line.track == .me ? "自分" : "相手"): \(line.text)"
    }
}
