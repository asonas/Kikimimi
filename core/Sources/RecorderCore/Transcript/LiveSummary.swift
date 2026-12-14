import Foundation
import Observation

/// Live summary port. Both calls leave the machine.
public protocol LiveSummarizer: Sendable {
    /// Probability, 0 to 1, that `newLines` change `previous` enough to write it again.
    func changed(previous: String, newLines: String) async throws -> Double
    /// `earlier` is for reference only; it is not given to `changed`.
    func summarize(previous: String?, newLines: String, earlier: EarlierSummary?) async throws -> String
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

/// Keeps the points of the conversation so far while recording, for display. Every `interval`, lines closed since the
/// last summary are offered: the first summary is written once there are `firstLines`; after that, only when the
/// summarizer judges the new lines change it (`threshold`), or when they pass `carryLimit` characters. Checks run one
/// at a time. Never reports back to the recording: a failure ends only this. An unreachable service does not end it.
@MainActor @Observable
public final class LiveSummary {
    public private(set) var state: LiveSummaryState = .off
    public private(set) var markdown: String?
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
    /// Lines carried over this long go straight to a new summary, keeping each check well inside Jev's request limit.
    static let carryLimit = 8_000

    public init(store: SessionStore, summarizer: @escaping @MainActor () -> any LiveSummarizer) {
        self.store = store; self.makeSummarizer = summarizer
    }

    /// `lines`: the closed lines of the recording so far, read at each check. `allowed` is asked before anything is
    /// sent: turning the summary off, or losing what it sends with, ends it. `includeEarlier` is asked before each
    /// summary: turning it off stops the earlier summary going out from the next one.
    public func begin(_ ref: SessionRef, allowed: @escaping @MainActor () -> Bool = { true },
                      includeEarlier: @escaping @MainActor () -> Bool = { false },
                      lines: @escaping @MainActor () -> [LiveLine]) {
        precondition(task == nil, "end() the previous recording first")
        generation += 1
        let current = generation, store = store, summarizer = makeSummarizer(), interval = interval
        markdown = nil; updatedAt = nil; earlier = nil; state = .waiting
        task = Task { [weak self] in
            var summarized = 0
            /// Lines up to here were already judged; with nothing new, the same question is not asked again.
            var checked = 0
            var retried = false
            /// Jev said to rewrite, but the rewrite did not go through: retry it without asking again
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
                    if let previous = self.markdown {
                        if text.count < Self.carryLimit, !approved {
                            guard mayStillSend() else { return }
                            let changed = try await summarizer.changed(previous: previous, newLines: text)
                            try Task.checkCancellation()
                            checked = all.count
                            // The call went through: an earlier interruption is over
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
                    let result = try await summarizer.summarize(previous: self.markdown, newLines: text, earlier: sending)
                    // A result arriving after the recording stopped must not write into a folder being finalized
                    try Task.checkCancellation()
                    guard self.generation == current else { return }
                    try await store.saveLiveSummary(ref, markdown: result)
                    try Task.checkCancellation()
                    self.markdown = result; self.updatedAt = Date(); self.state = .waiting
                    if let sending { self.earlier = sending.meeting }
                    summarized = all.count
                    retried = false
                    approved = false
                } catch is CancellationError {
                    return
                } catch LiveSummaryError.rateLimited where !retried {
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
        markdown = nil; updatedAt = nil; earlier = nil
        state = .off
    }

    /// Waits for the work of the last ended recording. For tests.
    func settle() async { await ending?.value; ending = nil }

    static func format(_ line: LiveLine, meta: SessionMeta?) -> String {
        let seconds = meta.map { line.timelineSeconds(in: $0) } ?? line.start
        return "[\(TranscriptTimestamp.format(seconds))] \(line.track == .me ? "自分" : "相手"): \(line.text)"
    }
}
