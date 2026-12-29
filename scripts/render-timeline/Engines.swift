import Foundation
import RecorderCore

struct FakeEngine: TranscriptionEngine {
    var size: ModelSize { .init(downloadBytes: 0, diskBytes: 0) }
    func identity(language: String) -> TranscriberIdentity { .init(engine: "fixture", engineVersion: "1", model: "fixture", language: language, chunking: "fixture") }
    func status() async -> ModelStatus { .ready }
    func hasFiles() async -> Bool { true }
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {}
    func remove(check: @Sendable () async throws -> Void) async throws {}
    func liveTranscriber() -> any LiveTranscriber { FakeLiveTranscriber() }
    func transcribe(_ request: TranscribeRequest, progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        for track in Track.allCases { progress(track, 0.32) }
        try await Task.sleep(for: .seconds(3600))
        return .init()
    }
}
struct FakeLiveTranscriber: LiveTranscriber {
    var timesSegmentsWithinInput: Bool { true }
    func identity(language: String) -> TranscriberIdentity { FakeEngine().identity(language: language) }
    func load() async throws {}
    func unload() async {}
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        [.init(start: 0, end: 2, text: (samples.max() ?? 0) > 0.3 ? "ありがとうございます。まず表紙の候補から確認しましょう。" : "よろしくお願いします。写真を共有しますね。", avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)]
    }
}
struct FakeSeparator: SpeakerSeparator {
    var identity: VoiceSeparatorIdentity { .init(engine: "fixture", engineVersion: "1", model: "fixture") }
    var size: ModelSize { .init(downloadBytes: 0, diskBytes: 0) }
    func status() async -> ModelStatus { .notInstalled }
    func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {}
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn] { [] }
}
