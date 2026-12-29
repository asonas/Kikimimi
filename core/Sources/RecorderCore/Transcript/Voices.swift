import Foundation
import Observation

public struct SpeakerTurn: Sendable, Equatable {
    public var start: Double, end: Double
    public var voice: Int
    public init(start: Double, end: Double, voice: Int) {
        self.start = start; self.end = end; self.voice = voice
    }
}

public struct VoiceSeparatorIdentity: Sendable, Equatable, Codable {
    public var engine: String
    public var engineVersion: String?
    public var model: String
    public init(engine: String, engineVersion: String?, model: String) {
        self.engine = engine; self.engineVersion = engineVersion; self.model = model
    }
}

public struct VoiceSeparation: Sendable, Equatable, Codable {
    public var separator: VoiceSeparatorIdentity
    /// The count passed to separation; nil for automatic detection.
    public var speakers: Int?
    public var failure: String?
    public init(separator: VoiceSeparatorIdentity, failure: String? = nil) {
        self.separator = separator; self.failure = failure
    }
}

public protocol SpeakerSeparator: Sendable {
    nonisolated var identity: VoiceSeparatorIdentity { get }
    nonisolated var size: ModelSize { get }
    func status() async -> ModelStatus
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws
    /// nil speakers lets the separation find out the count.
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn]
}

@MainActor @Observable public final class SpeakerSeparation {
    let separator: any SpeakerSeparator
    let enabled: @MainActor () -> Bool
    public private(set) var status: ModelStatus = .notInstalled
    public var size: ModelSize { separator.size }
    private var statusTask: Task<Void, Never>?
    private var installation: Task<Void, Never>?
    private var token: UUID?

    public init(separator: any SpeakerSeparator, enabled: @escaping @MainActor () -> Bool) {
        self.separator = separator; self.enabled = enabled
        statusTask = Task { [weak self] in
            // Off must not even probe the adapter. Install explicitly refreshes it when requested.
            guard let self, self.enabled() else { return }
            self.status = await separator.status()
        }
    }

    public func install() async {
        await statusTask?.value
        if let installation { await installation.value; return }
        guard status != .ready else { return }
        let token = UUID(), separator = separator
        self.token = token
        status = .downloading(fraction: 0)
        let task = Task { [weak self] in
            let outcome: ModelStatus
            do {
                try await separator.install { [weak self] status in
                    Task { @MainActor [weak self] in
                        guard self?.token == token else { return }
                        self?.status = status
                    }
                }
                outcome = await separator.status()
            } catch { outcome = .failed(String(describing: error)) }
            self?.token = nil
            self?.status = outcome
            self?.installation = nil
        }
        installation = task
        await task.value
    }
}

public enum VoiceAssignment {
    public static func assign(_ turns: [SpeakerTurn], to segments: [EngineSegment]) -> [Int?] {
        let valid = turns.enumerated().filter { $0.element.start.isFinite && $0.element.end.isFinite && $0.element.end > $0.element.start }
            .sorted { $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start }
        var order: [Int] = []
        for (_, turn) in valid where !order.contains(turn.voice) { order.append(turn.voice) }
        var numbers: [Int: Int] = [:]
        return segments.map { segment in
            var overlap: [Int: Double] = [:]
            for (_, turn) in valid {
                overlap[turn.voice, default: 0] += max(0, min(segment.end, turn.end) - max(segment.start, turn.start))
            }
            var winner: Int?, longest = 0.0
            for voice in order where overlap[voice, default: 0] > longest {
                winner = voice; longest = overlap[voice, default: 0]
            }
            guard let winner else { return nil }
            if numbers[winner] == nil { numbers[winner] = numbers.count }
            return numbers[winner]
        }
    }
}

public enum VoiceLabel {
    public static func text(_ voice: Int) -> String {
        guard voice >= 0 else { return "相手" }
        var number = voice, suffix = ""
        repeat {
            suffix = String(UnicodeScalar(65 + number % 26)!) + suffix
            number = number / 26 - 1
        } while number >= 0
        return "相手" + suffix
    }
}

public struct VoiceChange: Sendable, Equatable, Codable {
    public var segmentIDs: [String]
    public var voice: Int
    public init(segmentIDs: [String], voice: Int) { self.segmentIDs = segmentIDs; self.voice = voice }
}

public struct SessionVoices: Sendable, Equatable {
    public var voices: [Int]
    public var next: Int
    public var lastChange: UUID?
    public var failure: String?
}

enum EffectiveVoices {
    static func changes(_ edits: [TranscriptEdit]) -> [TranscriptEdit] {
        var result: [TranscriptEdit] = []
        for edit in edits {
            guard edit.isValid else { continue }
            if edit.voice != nil { result.append(edit) }
            if let target = edit.revert { result.removeAll { $0.id == target } }
        }
        return result
    }

    static func values(_ segments: [TimelineSegment], edits: [TranscriptEdit]) -> [String: Int] {
        var result: [String: Int] = [:]
        let remote = Set(segments.filter { $0.speaker == .remote }.map(\.id))
        for segment in segments where remote.contains(segment.id) { result[segment.id] = segment.voice }
        for edit in changes(edits) {
            guard let change = edit.voice, change.voice >= 0 else { continue }
            for id in change.segmentIDs where remote.contains(id) { result[id] = change.voice }
        }
        return result
    }

    static func dominant(_ segments: [TimelineSegment], values: [String: Int]) -> Int? {
        var totals: [Int: Double] = [:], order: [Int] = []
        for segment in segments {
            guard let voice = values[segment.id] else { continue }
            if totals[voice] == nil { order.append(voice) }
            totals[voice, default: 0] += max(0, segment.end - segment.start)
        }
        return order.reduce(nil as Int?) { best, voice in
            guard let best else { return voice }
            return totals[voice, default: 0] > totals[best, default: 0] ? voice : best
        }
    }
}
