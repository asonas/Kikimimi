import Foundation
import RecorderCore
import SpeakerKit
import WhisperKit

extension LiveWhisper {
    public static func voiceSeparator(base: URL, slot: ModelSlot) -> SpeakerKitSeparator {
        SpeakerKitSeparator(base: base, slot: slot)
    }
}

protocol SpeakerSession: Sendable {
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn]
    func unload() async
}

enum SpeakerModelSpec {
    static let revision = "556fc52a13327837688f02289457cded017802e9"
    static let repository = "argmaxinc/speakerkit-coreml"
    static let folders = ["speaker_segmenter/pyannote-v3/W8A16", "speaker_embedder/pyannote-v3/W8A16",
                          "speaker_clusterer/pyannote-v4/W32A32"]
    static let weights = [folders[0] + "/SpeakerSegmenter.mlmodelc/weights/weight.bin",
                          folders[1] + "/SpeakerEmbedder.mlmodelc/weights/weight.bin",
                          folders[1] + "/SpeakerEmbedderPreprocessor.mlmodelc/weights/weight.bin",
                          folders[2] + "/PldaProjector.mlmodelc/weights/weight.bin"]
    static let marker = "installed-speakerkit.json"
    static func root(_ base: URL) -> URL { base.appendingPathComponent("models/" + repository) }
}

public actor SpeakerKitSeparator: SpeakerSeparator {
    private struct Marker: Codable {
        var revision: String
        var folders: [String]
    }
    public nonisolated let identity = VoiceSeparatorIdentity(engine: "speakerkit", engineVersion: "1.1.1",
                                                            model: SpeakerModelSpec.repository + "@" + SpeakerModelSpec.revision)
    public nonisolated let size = ModelSize(downloadBytes: 11_243_231, diskBytes: 11_243_231)
    private let base: URL
    private let slot: ModelSlot
    private let download: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL
    private let loader: @Sendable (URL) async throws -> any SpeakerSession
    private var installation: Task<Void, any Error>?
    private var running = false

    init(base: URL, slot: ModelSlot,
         download: @escaping @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL = { base, progress in
             let config = ModelDownloadConfig(downloadBase: base.path, modelRepo: SpeakerModelSpec.repository,
                                              revision: SpeakerModelSpec.revision)
             return try await ModelDownloader(config: config).resolveRepo(
                 patterns: SpeakerModelSpec.folders.map { $0 + "/*" }, downloadBase: base,
                 progressCallback: { progress($0.fractionCompleted) })
         }, loader: @escaping @Sendable (URL) async throws -> any SpeakerSession = { try await LocalSpeakerSession.load($0) }) {
        self.base = base; self.slot = slot; self.download = download; self.loader = loader
    }

    public func status() async -> ModelStatus {
        guard let data = try? Data(contentsOf: base.appendingPathComponent(SpeakerModelSpec.marker)),
              let marker = try? JSONDecoder().decode(Marker.self, from: data),
              marker.revision == SpeakerModelSpec.revision, marker.folders == SpeakerModelSpec.folders,
              SpeakerModelSpec.weights.allSatisfy({ FileManager.default.fileExists(atPath: SpeakerModelSpec.root(base).appendingPathComponent($0).path) })
        else { return .notInstalled }
        return .ready
    }

    public func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        if let installation { try await installation.value; return }
        guard await status() != .ready else { return }
        guard !running else { throw TranscriberError.modelInUse }
        let task = Task { try await self.performInstall(progress: progress) }
        installation = task
        do { try await task.value; installation = nil }
        catch { installation = nil; throw error }
    }

    private func performInstall(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        let marker = base.appendingPathComponent(SpeakerModelSpec.marker)
        if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        progress(.downloading(fraction: 0))
        let folder = try await download(base) { progress(.downloading(fraction: $0)) }
        guard folder.resolvingSymlinksInPath().path == SpeakerModelSpec.root(base).resolvingSymlinksInPath().path else {
            throw TranscriberError.engine("SpeakerKit downloaded to an unexpected folder")
        }
        progress(.optimizing)
        try await slot.acquire()
        do {
            let session = try await loader(folder)
            await session.unload()
            await slot.release()
        } catch { await slot.release(); throw error }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(Marker(revision: SpeakerModelSpec.revision, folders: SpeakerModelSpec.folders))
        try data.write(to: marker, options: .atomic)
        progress(.ready)
    }

    public func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn] {
        try Task.checkCancellation()
        guard await status() == .ready else { throw TranscriberError.modelNotInstalled }
        guard !running, installation == nil else { throw TranscriberError.modelInUse }
        running = true
        let result = SpeakerResult()
        // The SDK starts unstructured tasks. Cancellation releases the caller immediately, but this worker owns the
        // slot until inference actually finishes and unload completes; another engine cannot load over it.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.register(continuation)
                Task {
                    do {
                        try await slot.acquire()
                        do {
                            try result.checkCancellation()
                            let session = try await loader(SpeakerModelSpec.root(base))
                            do {
                                try result.checkCancellation()
                                let turns = try await session.turns(in: audio, speakers: speakers)
                                await session.unload()
                                await slot.release()
                                running = false
                                result.finish(.success(turns))
                            } catch {
                                await session.unload()
                                throw error
                            }
                        } catch { await slot.release(); throw error }
                    } catch {
                        running = false
                        result.finish(.failure(error))
                    }
                }
            }
        } onCancel: { result.finish(.failure(CancellationError())) }
    }
}

private final class SpeakerResult: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[SpeakerTurn], any Error>?
    private var outcome: Result<[SpeakerTurn], any Error>?
    func checkCancellation() throws {
        lock.lock()
        let cancelled: Bool
        if case .failure(let error) = outcome { cancelled = error is CancellationError }
        else { cancelled = false }
        lock.unlock()
        if cancelled { throw CancellationError() }
    }
    func register(_ continuation: CheckedContinuation<[SpeakerTurn], any Error>) {
        lock.lock()
        if let outcome { lock.unlock(); continuation.resume(with: outcome) }
        else { self.continuation = continuation; lock.unlock() }
    }
    func finish(_ outcome: Result<[SpeakerTurn], any Error>) {
        lock.lock()
        guard self.outcome == nil else { lock.unlock(); return }
        self.outcome = outcome
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: outcome)
    }
}

private actor LocalSpeakerSession: SpeakerSession {
    private let kit: SpeakerKit
    private init(_ kit: SpeakerKit) { self.kit = kit }
    static func load(_ folder: URL) async throws -> LocalSpeakerSession {
        let config = PyannoteConfig(modelFolder: folder.path, download: false, load: false, verbose: false)
        let diarizer = SpeakerKitDiarizer.pyannote(config: config,
            segmenterModelInfo: .segmenter(version: "pyannote-v3", variant: "W8A16"),
            embedderModelInfo: .embedder(version: "pyannote-v3", variant: "W8A16"), pldaModelInfo: .plda())
        config.diarizer = diarizer
        let kit = try await SpeakerKit(config)
        do { try await kit.ensureModelsLoaded(); return LocalSpeakerSession(kit) }
        catch { await kit.unloadModels(); throw error }
    }
    func turns(in audio: URL, speakers: Int?) async throws -> [SpeakerTurn] {
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: audio.path)
        let result = try await kit.diarize(audioArray: samples, options: speakers.map { PyannoteDiarizationOptions(numberOfSpeakers: $0) })
        return result.segments.compactMap { segment in
            guard let voice = segment.speaker.speakerId else { return nil }
            return SpeakerTurn(start: Double(segment.startTime), end: Double(segment.endTime), voice: voice)
        }
    }
    func unload() async { await kit.unloadModels() }
}
