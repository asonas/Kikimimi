import Foundation
import Observation

/// Live transcription port: one model held for the length of a recording, fed one utterance at a time.
/// `transcribe` takes 16 kHz mono samples; segment times are relative to the first sample. One instance serves one
/// recording: its `load` and `unload` run in turn on one task, which may still be finishing when the next recording starts.
public protocol LiveTranscriber: Sendable {
    /// Provenance saved with every line this transcriber makes. Pure; no model load.
    nonisolated func identity(language: String) -> TranscriberIdentity
    func load() async throws
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO]
    func unload() async
}

/// One transcribed utterance. `start` and `end` are positions in the track's spool, like `TrackClock` places samples;
/// `SessionTimeline.offsets(of:)` puts them on the session timeline.
public struct LiveLine: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var track: Track
    public var start: Double
    public var end: Double
    public var text: String
    /// Set once the text was edited by hand: the id of the `TranscriptEdit` the edit becomes when the recording is
    /// transcribed.
    public var edit: UUID?
    public init(id: UUID = UUID(), track: Track, start: Double, end: Double, text: String, edit: UUID? = nil) {
        self.id = id; self.track = track; self.start = start; self.end = end; self.text = text; self.edit = edit
    }
}

extension LiveLine {
    /// Position on the session timeline. Before the track's first sample is recorded in meta, the track position.
    public func timelineSeconds(in meta: SessionMeta) -> Double {
        start + (SessionTimeline.offsets(of: meta.tracks)[track] ?? 0)
    }
}

struct Utterance: Sendable, Equatable {
    var track: Track
    var start: Double
    var samples: [Float]
    var duration: Double { Double(samples.count) / LiveAudioFrames.sampleRate }
}

/// Pure. Cuts one track's 16 kHz audio into utterances by frame energy: opens on a loud frame (keeping `preRoll` before
/// it), closes after `closeAfter` of quiet, cuts at `maxLength`, drops utterances with less than `minSpeech` of loud
/// frames. A jump in `trackSeconds` is a gap in the audio (or chunks dropped on the way) and closes the open utterance.
struct UtteranceCutter {
    var track: Track
    var threshold: Float = 0.006            // RMS, about -44 dBFS
    var frameLength = 480                   // 30 ms
    var closeAfter = 0.6, maxLength = 10.0, minSpeech = 0.3, preRoll = 0.2
    private var pending: [Float] = []
    private var pendingStart: Double?
    private var before: [Float] = []
    private var open: Utterance?
    private var loudFrames = 0, quietFrames = 0

    private var frameSeconds: Double { Double(frameLength) / LiveAudioFrames.sampleRate }

    /// The utterance still being spoken, once it holds `minSpeech` of loud frames.
    var current: Utterance? {
        guard let open, Double(loudFrames) * frameSeconds >= minSpeech else { return nil }
        return open
    }

    mutating func ingest(_ frames: LiveAudioFrames) -> [Utterance] {
        var out: [Utterance] = []
        if let start = pendingStart {
            let expected = start + Double(pending.count) / LiveAudioFrames.sampleRate
            if abs(frames.trackSeconds - expected) > 2 / LiveAudioFrames.sampleRate {
                out += flush()
            }
        }
        if pendingStart == nil { pendingStart = frames.trackSeconds }
        pending += frames.samples
        var used = 0
        while pending.count - used >= frameLength {
            let frame = Array(pending[used..<(used + frameLength)])
            let at = pendingStart! + Double(used) / LiveAudioFrames.sampleRate
            used += frameLength
            if let utterance = step(frame, at: at) { out.append(utterance) }
        }
        pending.removeFirst(used)
        pendingStart = pendingStart! + Double(used) / LiveAudioFrames.sampleRate
        return out
    }

    /// Ends the open utterance (stop, or a gap in the audio).
    mutating func flush() -> [Utterance] {
        let out = close()
        pending = []; pendingStart = nil; before = []
        return out.map { [$0] } ?? []
    }

    private mutating func step(_ frame: [Float], at: Double) -> Utterance? {
        let loud = rms(frame) >= threshold
        guard var current = open else {
            if loud {
                open = Utterance(track: track, start: at - Double(before.count) / LiveAudioFrames.sampleRate, samples: before + frame)
                before = []; loudFrames = 1; quietFrames = 0
            } else {
                before += frame
                let keep = Int(preRoll * LiveAudioFrames.sampleRate)
                if before.count > keep { before.removeFirst(before.count - keep) }
            }
            return nil
        }
        current.samples += frame
        open = current
        if loud { loudFrames += 1; quietFrames = 0 } else { quietFrames += 1 }
        if Double(quietFrames) * frameSeconds >= closeAfter || current.duration >= maxLength { return close() }
        return nil
    }

    private mutating func close() -> Utterance? {
        defer { open = nil; loudFrames = 0; quietFrames = 0 }
        guard let current = open, Double(loudFrames) * frameSeconds >= minSpeech else { return nil }
        return current
    }

    private func rms(_ frame: [Float]) -> Float {
        var sum: Float = 0
        for sample in frame where sample.isFinite { sum += sample * sample }
        return (sum / Float(max(1, frame.count))).squareRoot()
    }
}

/// Pure. Utterances waiting for the model. The other side goes first; within a track, oldest first. Above
/// `limitSeconds` of audio the oldest own utterance is dropped, then the oldest of the other side.
struct LiveQueue {
    var limitSeconds = 60.0
    private(set) var items: [Utterance] = []
    private(set) var dropped = 0

    mutating func push(_ utterance: Utterance) {
        items.append(utterance)
        while items.reduce(0, { $0 + $1.duration }) > limitSeconds, !items.isEmpty {
            items.remove(at: items.firstIndex { $0.track == .me } ?? 0)
            dropped += 1
        }
    }

    mutating func pop() -> Utterance? {
        guard let index = items.firstIndex(where: { $0.track == .remote }) ?? items.indices.first else { return nil }
        return items.remove(at: index)
    }
}

enum LiveWork: Sendable, Equatable {
    /// A closed utterance: its text is kept.
    case final(Utterance)
    /// The utterance still being spoken, so far: its text is shown until the utterance closes.
    case interim(Utterance)
}

/// Cuts both tracks and hands work to one consumer: closed utterances first; with none waiting, an utterance still
/// being spoken once it has grown by `interimStep` since it was last handed, taking turns between the tracks.
actor LivePipeline {
    private var cutters: [Track: UtteranceCutter] = [:]
    private var lastAudio: [Track: ContinuousClock.Instant] = [:]
    private var queue = LiveQueue()
    private var waiter: CheckedContinuation<LiveWork?, Never>?
    private var closed = false
    private let interimStep: Double
    private var handedInterim: [Track: (start: Double, samples: Int)] = [:]
    private var lastInterimTrack: Track?

    init(interimStep: Double = 1.0) { self.interimStep = interimStep }

    var dropped: Int { queue.dropped }

    func ingest(_ frames: LiveAudioFrames) {
        guard !closed else { return }
        lastAudio[frames.track] = .now
        var cutter = cutters[frames.track] ?? UtteranceCutter(track: frames.track)
        let utterances = cutter.ingest(frames)
        cutters[frames.track] = cutter
        hand(utterances)
    }

    /// A source may stop delivering while nobody speaks, which would hold the last utterance until the next one.
    func closeIdle(after quiet: Duration) {
        guard !closed else { return }
        let now = ContinuousClock.now
        for (track, last) in lastAudio where now - last >= quiet {
            lastAudio[track] = nil
            hand(cutters[track]?.flush() ?? [])
        }
    }

    /// Also wakes the consumer when nothing closed: an utterance being spoken may have grown enough.
    private func hand(_ utterances: [Utterance]) {
        for utterance in utterances { queue.push(utterance) }
        guard let waiter, let work = take() else { return }
        self.waiter = nil
        waiter.resume(returning: work)
    }

    func take() -> LiveWork? {
        if let utterance = queue.pop() { return .final(utterance) }
        let grown = [Track.remote, .me].compactMap { track -> Utterance? in
            guard let current = cutters[track]?.current else { return nil }
            let since = handedInterim[track].flatMap { $0.start == current.start ? $0.samples : nil } ?? 0
            return Double(current.samples.count - since) / LiveAudioFrames.sampleRate >= interimStep ? current : nil
        }
        guard let first = grown.first else { return nil }
        let pick = grown.count > 1 && lastInterimTrack == first.track ? grown[1] : first
        handedInterim[pick.track] = (pick.start, pick.samples.count)
        lastInterimTrack = pick.track
        return .interim(pick)
    }

    /// nil once closed.
    func next() async -> LiveWork? {
        if closed { return nil }
        if let work = take() { return work }
        return await withCheckedContinuation { waiter = $0 }
    }

    func close() {
        closed = true
        waiter?.resume(returning: nil); waiter = nil
    }
}

public struct LiveEditDraft: Sendable, Equatable {
    public let line: UUID
    /// The text when the editor opened.
    public let original: String
    public var text: String
    public init(line: LiveLine) { self.line = line.id; original = line.text; text = line.text }
}

public enum LiveEditError: Error, Equatable {
    /// The recording ended, or the line is not a closed line of it.
    case notEditable
}

public enum LiveState: Sendable, Equatable {
    case off, loading, running
    case failed(String)
}

/// Transcribes while recording, for display. Never reports back to the recording: any failure ends only this.
/// `end()` returns at once; the model is released by the work it started. Each recording gets its own transcriber, and
/// implementations make a later model wait for that release.
@MainActor @Observable
public final class LiveTranscription {
    public private(set) var state: LiveState = .off
    public private(set) var lines: [LiveLine] = []
    /// What is being said, transcribed so far. Not saved; replaced by its line (same id) when the utterance closes.
    public private(set) var provisional: [Track: LiveLine] = [:]
    /// The recording `lines` belong to. Lines stay after `end()`, and a later recording without live transcription
    /// does not call `begin`.
    public private(set) var session: SessionRef?
    /// Utterances skipped because the model fell behind.
    public private(set) var dropped = 0
    /// Lines can be edited by hand from `begin` until `end()`.
    public var canEdit: Bool { state != .off }
    /// The editor open on a line. One for the recording, not per window: every window shows the same draft, so two
    /// windows cannot save different texts over each other.
    public var editing: LiveEditDraft?
    /// The recording's transcriber, saved with its lines.
    @ObservationIgnored private var identity: TranscriberIdentity?
    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let language: @MainActor () -> String
    @ObservationIgnored private var input: AsyncStream<LiveAudioFrames>.Continuation?
    @ObservationIgnored private var pipeline: LivePipeline?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var ending: [Task<Void, Never>] = []
    /// Work left over from an earlier recording must not touch this one's state.
    @ObservationIgnored private var generation = 0
    /// Chunks waiting between the capture side and the cutter. Older ones are dropped beyond this.
    static let bufferedChunks = 2_000
    static let idleClose = Duration.milliseconds(800)

    public init(store: SessionStore, language: @escaping @MainActor () -> String) {
        self.store = store; self.language = language
    }

    /// Starts loading the model and returns where capture hands audio. Audio is cut into utterances while the model loads.
    public func begin(_ ref: SessionRef, transcriber: any LiveTranscriber) -> LiveAudioSink {
        precondition(input == nil, "end() the previous recording first")
        let (stream, continuation) = AsyncStream.makeStream(of: LiveAudioFrames.self,
            bufferingPolicy: .bufferingNewest(Self.bufferedChunks))
        let pipeline = LivePipeline()
        generation += 1
        let current = generation
        self.input = continuation; self.pipeline = pipeline
        let language = language(), store = store, identity = transcriber.identity(language: language)
        lines = []; provisional = [:]; dropped = 0; editing = nil
        state = .loading; session = ref; self.identity = identity
        tasks = [
            Task.detached { for await frames in stream { await pipeline.ingest(frames) } },
            Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    await pipeline.closeIdle(after: Self.idleClose)
                }
            },
            Task { [weak self] in
                do {
                    try await transcriber.load()
                    self?.update(current) { $0.state = .running }
                    while let work = await pipeline.next() {
                        let utterance = switch work { case .final(let u), .interim(let u): u }
                        let segments = try await transcriber.transcribe(utterance.samples, language: language)
                        try Task.checkCancellation()
                        let dropped = await pipeline.dropped
                        self?.update(current) { $0.dropped = dropped }
                        let shown = self?.provisional[utterance.track].flatMap { $0.start == utterance.start ? $0 : nil }
                        let line = Self.line(utterance, segments, id: shown?.id ?? UUID())
                        switch work {
                        case .interim:
                            guard let line else { continue }
                            self?.update(current) { $0.provisional[utterance.track] = line }
                        case .final:
                            if let line { try await store.appendLiveLine(ref, line, transcriber: identity) }
                            self?.update(current) { live in
                                // Also an earlier utterance's text whose closing was dropped
                                if let text = live.provisional[utterance.track], text.start <= utterance.start {
                                    live.provisional[utterance.track] = nil
                                }
                                if let line { live.lines.append(line) }
                            }
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        self?.update(current) { live in
                            live.state = .failed(String(describing: error))
                            live.provisional = [:]
                            live.input?.finish()
                        }
                    }
                }
                await pipeline.close()
                await transcriber.unload()
            },
        ]
        return LiveAudioSink { continuation.yield($0) }
    }

    /// Stops taking audio and drops what is waiting. Lines stay until the next `begin`; a failure does not outlive its
    /// recording.
    public func end() async {
        input?.finish(); input = nil
        await pipeline?.close(); pipeline = nil
        for task in tasks { task.cancel() }
        ending = tasks
        tasks = []
        provisional = [:]; editing = nil
        state = .off
    }

    /// Waits for the work of the last ended recording, model release included. For tests.
    func settle() async {
        let waiting = ending
        ending = []
        for task in waiting { await task.value }
    }

    private func update(_ generation: Int, _ change: (LiveTranscription) -> Void) {
        guard generation == self.generation, input != nil || pipeline != nil else { return }
        change(self)
    }

    /// Replaces a closed line's text. Line breaks become spaces; empty text hides the line, as an edit after the
    /// recording does.
    public func edit(_ id: UUID, text: String) async throws {
        guard canEdit, let ref = session, let identity, let index = lines.firstIndex(where: { $0.id == id }) else {
            throw LiveEditError.notEditable
        }
        let before = lines[index]
        var line = before
        line.text = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        line.edit = UUID()
        lines[index] = line
        let generation = generation
        do { try await store.appendLiveLine(ref, line, transcriber: identity) } catch {
            if generation == self.generation, let index = lines.firstIndex(where: { $0.id == id }), lines[index] == line {
                lines[index] = before
            }
            throw error
        }
    }

    static func line(_ utterance: Utterance, _ segments: [EngineSegmentDTO], id: UUID = UUID()) -> LiveLine? {
        let kept = EngineOutput.normalize(segments, audioDuration: utterance.duration).filter {
            !ReadingPolicy.standard.excludes(TimelineSegment(id: "", start: $0.start, end: $0.end, speaker: utterance.track,
                text: $0.text, avgLogprob: $0.avgLogprob, noSpeechProb: $0.noSpeechProb, compressionRatio: $0.compressionRatio))
        }
        guard !kept.isEmpty else { return nil }
        return LiveLine(id: id, track: utterance.track, start: utterance.start, end: utterance.start + utterance.duration,
                        text: kept.map(\.text).joined(separator: " "))
    }
}
