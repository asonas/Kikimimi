// Verified by compiling this file against WhisperKit v1.1.1 in Swift 6 language mode (`swift test` builds this target):
//   WhisperKit.init(_ config:) ; static download(variant:downloadBase:progressCallback:) -> URL with progressCallback: (Progress) -> Void;
//   kit.progress: Progress ; transcribe(audioPath:audioInputOptions:decodeOptions:callback:) ; AudioInputOptions(audioLoadingMode: .incremental);
//   DecodingOptions.language/detectLanguage/skipSpecialTokens/chunkingStrategy are settable; WhisperKitConfig(modelFolder:verbose:prewarm:load:download:);
//   unloadModels() async.
//   Compiles with a plain `import WhisperKit` (no @preconcurrency needed) because the non-Sendable WhisperKit object never
//   leaves the private session actor.
// Read from WhisperKit 1.1.1 source (candidate A, design time): on the `.incremental` loading path, segment times are
//   corrected to absolute file time (`updateSegmentTimings`), and no segment callback is passed, so in-track progress is coarse.
// NOT verifiable by compiling (the gated integration test must establish them): Task cancellation latency inside transcribe;
//   that segment times are file-relative across VAD windows on the incremental path; first-load Core ML specialization time.
import Foundation
import RecorderCore
import WhisperKit

public enum LiveWhisper {
    /// The model Whisper runs: the folder name in argmaxinc/whisperkit-coreml, recorded in segments.json.
    public static let turboVariant = ModelSpec.defaultVariant

    /// `base` = .../Kikimimi/Models. `slot` is the app's one `ModelSlot`, shared with every other engine.
    public static func engine(base: URL, slot: ModelSlot, variant: String) -> WhisperKitEngine {
        WhisperKitEngine(base: base, variant: variant, slot: slot)
    }

    /// large-v3, not turbo, in the same `base` as the turbo engine, with its own install marker.
    public static func largeV3Engine(base: URL, slot: ModelSlot) -> WhisperKitEngine {
        WhisperKitEngine(base: base, model: .largeV3, slot: slot)
    }
}

/// `chunking` says how the audio reached the model: "vad" for a whole file, "utterance" for what the live cutter closed.
private func whisperKitIdentity(model: String, language: String, chunking: String) -> TranscriberIdentity {
    TranscriberIdentity(engine: "whisperkit", engineVersion: "1.1.1", model: model, language: language, chunking: chunking)
}

public actor WhisperKitLiveTranscriber: LiveTranscriber {
    private let slot: ModelSlot
    private let variant: String
    private let folders: @Sendable () async throws -> (folder: URL, tokenizerFolder: URL)
    private let loader: @Sendable (URL, URL) async throws -> any UtteranceSession
    private var session: (any UtteranceSession)?
    private var holding = false

    init(slot: ModelSlot, variant: String, folders: @escaping @Sendable () async throws -> (folder: URL, tokenizerFolder: URL),
         loader: @escaping @Sendable (URL, URL) async throws -> any UtteranceSession = {
             try await WhisperKitUtteranceSession(folder: $0, tokenizerFolder: $1)
         }) {
        self.slot = slot; self.variant = variant; self.folders = folders; self.loader = loader
    }

    public nonisolated func identity(language: String) -> TranscriberIdentity {
        whisperKitIdentity(model: variant, language: language, chunking: "utterance")
    }

    public nonisolated var timesSegmentsWithinInput: Bool { true }

    /// Waits while another model is loaded (a transcription, or the previous recording's live model, still finishing).
    /// `load` and `unload` are called by one task in turn, never concurrently.
    public func load() async throws {
        guard !holding else { return }
        try await slot.acquire()
        holding = true
        do {
            try Task.checkCancellation()
            let found = try await folders()
            session = try await loader(found.folder, found.tokenizerFolder)
        } catch {
            holding = false
            await slot.release()
            throw error
        }
    }

    public func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        guard let session else { throw TranscriberError.modelNotInstalled }
        return try await session.transcribe(samples: samples, language: language)
    }

    public func unload() async {
        let loaded = session
        session = nil
        await loaded?.unload()
        if holding { holding = false; await slot.release() }
    }
}

public actor WhisperKitEngine: TranscriptionEngine {
    private let base: URL
    private let model: WhisperModelSpec
    private nonisolated var variant: String { model.variant }
    private let download: @Sendable (String, URL, @escaping @Sendable (Double) -> Void) async throws -> URL
    private let prewarm: @Sendable (URL, URL) async throws -> URL
    private let sessionLoader: @Sendable (URL, URL) async throws -> any WhisperSession
    private let sampleInterval: Duration
    private var installation: Task<Void, any Error>?
    /// Shared with `WhisperKitLiveTranscriber`.
    nonisolated let slot: ModelSlot
    private var transcribing = false
    private(set) var isModelLoaded = false

    init(base: URL, variant: String, slot: ModelSlot) {
        self.init(base: base, model: .turbo(variant: variant), slot: slot)
    }

    init(base: URL, model: WhisperModelSpec, slot: ModelSlot) {
        self.init(base: base, model: model, slot: slot, download: { variant, base, progress in
            try await WhisperKit.download(variant: variant, downloadBase: base) { progress($0.fractionCompleted) }
        }, prewarm: { folder, base in try await Self.prepareModel(folder: folder, base: base) })
    }

    /// No default slot: an engine built with a private one would not be held back by the others.
    init(base: URL, model: WhisperModelSpec, slot: ModelSlot,
         download: @escaping @Sendable (String, URL, @escaping @Sendable (Double) -> Void) async throws -> URL,
         prewarm: @escaping @Sendable (URL, URL) async throws -> URL,
         sampleInterval: Duration = .milliseconds(500),
         sessionLoader: @escaping @Sendable (URL, URL) async throws -> any WhisperSession = {
             try await LiveWhisperSession(folder: $0, tokenizerFolder: $1)
         }) {
        self.base = base; self.model = model; self.download = download; self.prewarm = prewarm
        self.sampleInterval = sampleInterval; self.sessionLoader = sessionLoader; self.slot = slot
    }

    /// Engine policy, owned here: remote then self, one at a time with one model instance (two large-v3-turbo instances
    /// double memory and contend for the ANE/GPU, so parallel is not faster). A SpeechAnalyzer adapter may choose differently.
    static func trackOrder(_ audio: PerTrack<URL>) -> [Track] {
        [Track.remote, .me].filter { audio[$0] != nil }
    }

    /// Uses the model this engine installed and shares its `ModelSlot`: the two never hold a model at the same time.
    public nonisolated func liveTranscriber() -> any LiveTranscriber {
        WhisperKitLiveTranscriber(slot: slot, variant: variant, folders: { try await self.installedFolders() })
    }

    public nonisolated var size: ModelSize { model.size }

    // MARK: Transcriber

    public nonisolated func identity(language: String) -> TranscriberIdentity {
        whisperKitIdentity(model: variant, language: language, chunking: "vad")
    }

    public func transcribe(_ request: TranscribeRequest,
                           progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        guard !transcribing else { throw TranscriberError.engine("Transcription already active") }
        transcribing = true
        defer { transcribing = false }
        var session: (any WhisperSession)?
        var holding = false
        do {
            try Task.checkCancellation()
            try await slot.acquire()
            holding = true
            try Task.checkCancellation()
            let loaded = try await load()
            session = loaded
            isModelLoaded = true
            try Task.checkCancellation()
            let out = try await run(loaded, request, progress: progress)
            await loaded.unload()
            isModelLoaded = false
            holding = false
            await slot.release()
            try Task.checkCancellation()
            return out
        } catch {
            if isModelLoaded, let session { await session.unload() }
            isModelLoaded = false
            if holding { await slot.release() }
            throw (error is CancellationError || Task.isCancelled) ? TranscriberError.cancelled : error
        }
    }

    private func run(_ session: any WhisperSession, _ request: TranscribeRequest,
                     progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        var out = PerTrack<[EngineSegmentDTO]>()
        for track in Self.trackOrder(request.audio) {
            try Task.checkCancellation()
            guard let url = request.audio[track] else { continue }
            progress(track, 0)
            let sampler = Task { [sampleInterval] in
                var last = 0.0
                while !Task.isCancelled {
                    do { try await Task.sleep(for: sampleInterval) } catch { return }
                    let fraction = await session.fractionCompleted()
                    guard !Task.isCancelled else { return }
                    if fraction.isFinite {
                        // WhisperKit may reset its Progress between VAD windows. Only whole-file completion emits 1.
                        last = max(last, min(1.0.nextDown, max(0, fraction)))
                        progress(track, last)
                    }
                }
            }
            do {
                out[track] = try await session.transcribe(url, language: request.language, hint: request.hint)
            } catch {
                sampler.cancel(); await sampler.value
                throw error
            }
            sampler.cancel(); await sampler.value
            try Task.checkCancellation()
            progress(track, 1)
        }
        return out
    }

    private func load() async throws -> any WhisperSession {
        guard let marker = try? installedModel() else { throw TranscriberError.modelNotInstalled }
        return try await sessionLoader(marker.folder, marker.tokenizerFolder)
    }

    // MARK: ModelProvider

    /// Installed iff this model's marker file (written by us AFTER download + prewarm succeeded) names this variant and every
    /// required entry of the model exists under its folder. We trust neither WhisperKit's folder layout nor a partial snapshot.
    public func status() async -> ModelStatus { (try? installedModel()) != nil ? .ready : .notInstalled }

    public func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        if let installation { try await installation.value; return }
        if (try? installedModel()) != nil { progress(.ready); return }
        let task = Task { try await performInstall(progress: progress) }
        installation = task
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            installation = nil
        } catch { installation = nil; throw error }
    }

    /// Deletes the marker, then the folders WhisperKit downloads this variant to, also when no marker is left. Nothing goes
    /// by what the marker names: the folder is the one `ModelSpec.folderName(of:)` gives for the variant, as an old marker
    /// can name another variant's folder. A variant with no known folder is refused. The tokenizer stays, as WhisperKit
    /// keeps one for every variant of a Whisper model. A marker that names another variant is left alone. One that names
    /// this variant goes even when its model is not whole, or it would come back as installed once the missing files do.
    /// The marker goes first: a removal cut short reads as not installed.
    public func remove(check: @Sendable () async throws -> Void) async throws {
        guard installation == nil, !transcribing else { throw TranscriberError.modelInUse }
        try await slot.acquire()
        do {
            try await check()
            // Checked again: an install or a transcription can start while this waits. Nothing below suspends.
            guard installation == nil, !transcribing else { throw TranscriberError.modelInUse }
            try removeFolders()
        } catch { await slot.release(); throw error }
        await slot.release()
    }

    public func hasFiles() -> Bool {
        guard let name = ModelSpec.folderName(of: variant) else { return false }
        return ownMarker() != nil || ModelSpec.folders(of: name).contains { ModelFolder.holdsFiles($0, in: base) }
    }

    private func removeFolders() throws {
        guard let name = ModelSpec.folderName(of: variant) else {
            throw TranscriberError.engine("The folder of \(variant) in WhisperKit's repo is not known, so nothing was deleted")
        }
        let folders = try ModelSpec.folders(of: name).compactMap { try ModelFolder.existing($0, in: base) }
        if ownMarker() != nil { try FileManager.default.removeItem(at: base.appendingPathComponent(model.marker)) }
        for folder in folders { try FileManager.default.removeItem(at: folder) }
    }

    /// The marker, when it names this variant, whether or not the model it records is whole.
    private func ownMarker() -> InstalledModel? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: base.appendingPathComponent(model.marker)),
              let marker = try? decoder.decode(InstalledModel.self, from: data), marker.variant == variant else { return nil }
        return marker
    }

    struct InstalledModel: Codable, Sendable {
        let variant: String
        let folder: String
        let tokenizerFolder: String
        let installedAt: Date
    }

    /// The installed model's folders, validated as for a transcription. Throws `modelNotInstalled` when there is none.
    func installedFolders() throws -> (folder: URL, tokenizerFolder: URL) {
        guard let marker = try? installedModel() else { throw TranscriberError.modelNotInstalled }
        return marker
    }

    private func installedModel() throws -> (folder: URL, tokenizerFolder: URL)? {
        guard let marker = ownMarker() else { return nil }
        let folder = try resolveMarkerPath(marker.folder)
        let tokenizer = try resolveMarkerPath(marker.tokenizerFolder)
        try validate(folder: folder, entries: model.requiredEntries)
        try validate(folder: tokenizer, entries: ModelSpec.tokenizerEntries)
        return (folder, tokenizer)
    }

    private func resolveMarkerPath(_ value: String) throws -> URL {
        var relative = value
        let url = URL(string: value)
        if value.hasPrefix("/") || url?.scheme != nil {
            let absolute: URL
            if value.hasPrefix("/") { absolute = URL(fileURLWithPath: value) }
            else {
                guard let url, url.isFileURL else { throw TranscriberError.modelNotInstalled }
                absolute = url
            }
            let root = base.standardizedFileURL.path + "/"
            if absolute.path.hasPrefix(root) {
                relative = String(absolute.path.dropFirst(root.count))
            } else if let legacy = absolute.path.range(of: "/InterviewRecorder/Models/") {
                relative = String(absolute.path[legacy.upperBound...])
            } else { throw TranscriberError.modelNotInstalled }
        }
        return base.appendingPathComponent(relative)
    }

    private func relativePath(_ folder: URL) -> String {
        let root = base.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return String(folder.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(root.count))
    }

    private func validate(folder: URL, entries: [String]) throws {
        let root = base.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard folder.isFileURL, folder.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) else { throw TranscriberError.modelNotInstalled }
        for entry in entries {
            let url = folder.appendingPathComponent(entry)
            guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) else { throw TranscriberError.modelNotInstalled }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if entry.hasSuffix(".mlmodelc") {
                guard values.isDirectory == true else { throw TranscriberError.modelNotInstalled }
            } else {
                guard values.isDirectory == false, (values.fileSize ?? 0) > 0 else { throw TranscriberError.modelNotInstalled }
            }
        }
    }

    private func performInstall(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        progress(.downloading(fraction: 0))
        let folder = try await download(variant, base) { value in
            if value.isFinite { progress(.downloading(fraction: min(1, max(0, value)))) }
        }
        try Task.checkCancellation()
        try validate(folder: folder, entries: model.requiredEntries)
        progress(.optimizing)
        try Task.checkCancellation()
        try await slot.acquire()
        let tokenizer: URL
        do { tokenizer = try await prewarm(folder, base) } catch { await slot.release(); throw error }
        await slot.release()
        try Task.checkCancellation()
        try validate(folder: folder, entries: model.requiredEntries)
        try validate(folder: tokenizer, entries: ModelSpec.tokenizerEntries)
        let marker = InstalledModel(variant: variant, folder: relativePath(folder),
                                    tokenizerFolder: relativePath(tokenizer), installedAt: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(marker)
        try Task.checkCancellation()
        try data.write(to: base.appendingPathComponent(model.marker), options: .atomic)
        progress(.ready)
    }

    private static func prepareModel(folder: URL, base: URL) async throws -> URL {
        let kit = try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, tokenizerFolder: base,
                                                      verbose: false, prewarm: false, load: false, download: false))
        do {
            try await kit.prewarmModels()
            try Task.checkCancellation()
            // This install-only load resolves the tokenizer into our base as well.
            try await kit.loadModels()
            try Task.checkCancellation()
            let cache = HubApiWrapper(downloadBase: base).localRepoLocation(.init(id: "openai/whisper-\(kit.modelVariant.description)"))
            let tokenizer = FileManager.default.fileExists(atPath: cache.appendingPathComponent("tokenizer.json").path) ? cache : folder
            _ = try await LocalWhisperTokenizer.load(from: tokenizer)
            await kit.unloadModels()
            return tokenizer
        } catch { await kit.unloadModels(); throw error }
    }
}
